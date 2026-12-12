import AVFoundation
import DictationContracts
import Foundation

/// Captures one bounded recording in memory and exports mono, 16 kHz PCM WAV.
@MainActor
public final class MacAudioRecorder: AudioRecorder {
    public static let maximumDuration: TimeInterval = 120

    /// A Core Audio device UID, or nil to follow the system input for each recording.
    public var preferredInputDeviceID: String?

    private var engine: AVAudioEngine?
    private var capture: CaptureBuffer?

    public init() {}

    public static func availableInputDevices() -> [MicrophoneDevice] {
        MicrophoneHardware.availableDevices()
    }

    /// The most recent level, scaled from approximately -60 dBFS to 0 dBFS.
    public var inputLevel: Double {
        guard let power = capture?.latestPower(), power > 0 else { return 0 }
        return min(max((10 * log10(power) + 60) / 60, 0), 1)
    }

    public static var isMicrophoneAuthorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    public static var microphonePermission: PermissionStep {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return .microphone(authorized: status == .authorized, undetermined: status == .notDetermined)
    }

    public static func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    public func start() throws {
        guard Self.isMicrophoneAuthorized else {
            throw DictationError.permissionDenied("Microphone")
        }
        guard engine == nil else {
            throw DictationError.recordingFailed
        }

        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        if let preferredInputDeviceID,
           !MicrophoneHardware.selectInput(withUID: preferredInputDeviceID, audioUnit: input.audioUnit) {
            throw DictationError.audioUnavailable
        }
        let hardwareFormat = input.inputFormat(forBus: 0)
        let tapFormat = input.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0,
              tapFormat.sampleRate.isFinite, (8_000...384_000).contains(tapFormat.sampleRate),
              tapFormat.channelCount > 0, tapFormat.commonFormat == .pcmFormatFloat32 else {
            throw DictationError.audioUnavailable
        }

        let newCapture = CaptureBuffer(
            sampleRate: tapFormat.sampleRate,
            capacity: Int(Self.maximumDuration * tapFormat.sampleRate)
        )
        input.installTap(onBus: 0, bufferSize: 1_024, format: nil) { @Sendable buffer, _ in
            newCapture.append(buffer)
        }

        do {
            newEngine.prepare()
            try newEngine.start()
        } catch {
            newEngine.stop()
            input.removeTap(onBus: 0)
            throw DictationError.recordingFailed
        }

        engine = newEngine
        capture = newCapture
    }

    public func stop() throws -> AudioRecording {
        guard let capture else {
            throw DictationError.emptyAudio
        }
        cancel()

        let pcm = try capture.withFinishedSamples { samples in
            try WAVEncoder.resample(samples, from: capture.sampleRate)
        }
        guard !pcm.isEmpty else {
            throw DictationError.emptyAudio
        }
        return AudioRecording(
            wav: WAVEncoder.encode(pcm),
            duration: Double(pcm.count) / WAVEncoder.sampleRate,
            hasSpeech: WAVEncoder.hasSpeech(pcm)
        )
    }

    public func cancel() {
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        capture = nil
    }
}

/// Only this buffer crosses from the audio tap thread to the owner's actor.
private final class CaptureBuffer: @unchecked Sendable {
    let sampleRate: Double
    private let capacity: Int
    private let samples: UnsafeMutablePointer<Float>
    private let lock = NSLock()
    private var count = 0
    private var finished = false
    private var power = 0.0

    init(sampleRate: Double, capacity: Int) {
        self.sampleRate = sampleRate
        self.capacity = capacity
        samples = .allocate(capacity: capacity)
    }

    deinit {
        if count > 0 {
            samples.deinitialize(count: count)
        }
        samples.deallocate()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.format.sampleRate == sampleRate, let source = buffer.floatChannelData?[0] else {
            return
        }

        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }

        let frames = min(Int(buffer.frameLength), capacity - count)
        guard frames > 0 else { return }
        let destination = samples.advanced(by: count)
        let stride = buffer.stride
        if stride == 1 {
            destination.initialize(from: source, count: frames)
        } else {
            for frame in 0..<frames {
                destination.advanced(by: frame).initialize(to: source[frame * stride])
            }
        }
        count += frames

        // Bound the work done on the audio tap thread regardless of buffer length.
        let sampleStep = max(1, (frames + 127) / 128)
        var total = 0.0
        var sampled = 0
        for frame in Swift.stride(from: 0, to: frames, by: sampleStep) {
            let sample = Double(destination[frame])
            total += sample * sample
            sampled += 1
        }
        let meanPower = total / Double(sampled)
        power = meanPower.isFinite ? meanPower : 0
    }

    func latestPower() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return power
    }

    func withFinishedSamples<T>(_ body: (UnsafeBufferPointer<Float>) throws -> T) rethrows -> T {
        lock.lock()
        finished = true
        let length = count
        lock.unlock()

        return try body(UnsafeBufferPointer(start: samples, count: length))
    }
}

private enum WAVEncoder {
    static let sampleRate = 16_000.0

    static func resample(_ source: UnsafeBufferPointer<Float>, from sourceRate: Double) throws -> [Int16] {
        guard let sourceStart = source.baseAddress, !source.isEmpty else { return [] }
        guard let monoInput = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 1, interleaved: false
        ), let monoOutput = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: false
        ), let converter = AVAudioConverter(from: monoInput, to: monoOutput),
              let input = AVAudioPCMBuffer(pcmFormat: monoInput, frameCapacity: 8_192),
              let output = AVAudioPCMBuffer(pcmFormat: monoOutput, frameCapacity: 4_096),
              let inputChannel = input.floatChannelData?[0],
              let outputChannel = output.int16ChannelData?[0] else {
            throw DictationError.recordingFailed
        }

        var pcm: [Int16] = []
        pcm.reserveCapacity(Int(ceil(Double(source.count) * sampleRate / sourceRate)))
        var sourceOffset = 0
        while true {
            var conversionError: NSError?
            output.frameLength = 0
            let status = converter.convert(to: output, error: &conversionError) { requested, inputStatus in
                let remaining = source.count - sourceOffset
                guard remaining > 0 else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }

                let frames = min(remaining, Int(requested), Int(input.frameCapacity))
                guard frames > 0 else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                inputChannel.update(from: sourceStart.advanced(by: sourceOffset), count: frames)
                input.frameLength = AVAudioFrameCount(frames)
                sourceOffset += frames
                inputStatus.pointee = .haveData
                return input
            }
            guard status != .error else {
                throw DictationError.recordingFailed
            }

            let convertedFrames = Int(output.frameLength)
            pcm.append(contentsOf: UnsafeBufferPointer(start: outputChannel, count: convertedFrames))
            if status == .endOfStream {
                return pcm
            }
            if convertedFrames == 0 {
                guard sourceOffset == source.count else {
                    throw DictationError.recordingFailed
                }
                return pcm
            }
        }
    }

    static func encode(_ pcm: [Int16]) -> Data {
        let payloadBytes = UInt32(pcm.count * MemoryLayout<Int16>.size)
        var wav = Data(capacity: 44 + Int(payloadBytes))
        wav.append(contentsOf: "RIFF".utf8)
        appendLittleEndian(36 + payloadBytes, to: &wav)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        appendLittleEndian(UInt32(16), to: &wav)
        appendLittleEndian(UInt16(1), to: &wav) // PCM
        appendLittleEndian(UInt16(1), to: &wav) // Mono
        appendLittleEndian(UInt32(sampleRate), to: &wav)
        appendLittleEndian(UInt32(sampleRate * 2), to: &wav)
        appendLittleEndian(UInt16(2), to: &wav) // Bytes per frame
        appendLittleEndian(UInt16(16), to: &wav)
        wav.append(contentsOf: "data".utf8)
        appendLittleEndian(payloadBytes, to: &wav)
        // The arm64 host uses little endian, matching PCM WAV.
        pcm.withUnsafeBytes { wav.append(contentsOf: $0) }
        return wav
    }

    /// A short energy gate skips silent/stalled captures and isolated clicks.
    static func hasSpeech(_ samples: [Int16]) -> Bool {
        let windowFrames = 320
        var audibleWindows = 0
        var audiblePeak = false
        for start in stride(from: 0, to: samples.count, by: windowFrames) {
            let end = start + windowFrames
            guard end <= samples.count else { break }
            var sum = 0.0
            var sumSquares = 0.0
            var peak = 0.0
            for sample in samples[start..<end] {
                let value = Double(sample)
                sum += value
                sumSquares += value * value
                peak = max(peak, abs(value))
            }
            let mean = sum / Double(windowFrames)
            let variance = sumSquares / Double(windowFrames) - mean * mean
            if variance >= 80 * 80 {
                audibleWindows += 1
                audiblePeak = audiblePeak || peak >= 320
                if audibleWindows >= 6 && audiblePeak { return true }
            }
        }
        return false
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var encoded = value.littleEndian
        withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
    }
}
