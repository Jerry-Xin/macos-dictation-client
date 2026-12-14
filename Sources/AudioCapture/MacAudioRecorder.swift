import AppKit
import AVFoundation
import DictationContracts
import Foundation

/// Captures one bounded recording in memory and exports mono, 16 kHz PCM WAV.
@MainActor
public final class MacAudioRecorder: AudioRecorder {
    public static let maximumDuration = SpeechAudio.maximumDuration
    public var processesOffMain: Bool { true }

    /// Called on the main actor with captured frames still available to detach.
    public var onInterruption: (() -> Void)?
    private var engineObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?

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
        // An engine can post from its private queue. Detach on a subsequent
        // main-actor turn, never inside the audio engine's notification.
        let interrupt: @Sendable (Notification) -> Void = { [weak self, weak newCapture] _ in
            Task { @MainActor [weak self, weak newCapture] in
                guard let self, let newCapture, self.capture === newCapture, self.engineObserver != nil else { return }
                self.removeObservers()
                if let onInterruption = self.onInterruption {
                    onInterruption()
                } else {
                    self.cancel()
                }
            }
        }
        engineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: newEngine, queue: nil, using: interrupt
        )
        // An unplug can leave the new default device at the same sample rate
        // and channel count, without an engine format-change notification.
        if let uid = MicrophoneHardware.inputUID(of: input.audioUnit) ?? preferredInputDeviceID {
            disconnectObserver = NotificationCenter.default.addObserver(
                forName: .AVCaptureDeviceWasDisconnected, object: nil, queue: nil
            ) { note in
                guard (note.object as? AVCaptureDevice)?.uniqueID == uid else { return }
                interrupt(note)
            }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil, using: interrupt
        )
    }

    private func removeObservers() {
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
        disconnectObserver = nil
        engineObserver = nil
        sleepObserver = nil
    }

    public func stop() throws -> AudioRecording {
        try detachRecording()()
    }

    public func detachRecording() throws -> @Sendable () throws -> AudioRecording {
        guard let capture else {
            throw DictationError.emptyAudio
        }
        cancel()

        return {
            let pcm = try capture.withFinishedSamples { samples in
                try WAVEncoder.resample(samples, from: capture.sampleRate)
            }
            guard !pcm.isEmpty else { throw DictationError.emptyAudio }
            return try SpeechAudio.inspect(SpeechAudio.wav(pcm: pcm))
        }
    }

    public func cancel() {
        removeObservers()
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

enum WAVEncoder {
    static let sampleRate = Double(SpeechAudio.sampleRate)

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
        let limit = min(SpeechAudio.maximumSamples, Int(ceil(Double(source.count) * sampleRate / sourceRate)))
        pcm.reserveCapacity(limit)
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

            let convertedFrames = min(Int(output.frameLength), limit - pcm.count)
            pcm.append(contentsOf: UnsafeBufferPointer(start: outputChannel, count: convertedFrames))
            if status == .endOfStream || pcm.count == limit {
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
}
