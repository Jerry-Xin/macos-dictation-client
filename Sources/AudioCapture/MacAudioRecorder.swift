import AppKit
import AVFoundation
import DictationContracts
import Foundation

/// Captures one bounded recording in memory (for history & batch fallback) while concurrently running
/// stateful 16 kHz resampling, causal `StreamingWhisperGain`, and 100 ms (`3,200 B`) PCM16LE framing
/// on a dedicated serial queue off the real-time audio tap thread.
@MainActor
public final class MacAudioRecorder: AudioRecorder {
    public static let maximumDuration = SpeechAudio.maximumDuration
    public var processesOffMain: Bool { true }

    /// Called on the main actor with captured frames still available to detach.
    public var onInterruption: (() -> Void)?
    /// Receives 100 ms (`3,200 B`) 16 kHz mono PCM16LE chunks on the streaming serial queue.
    public var onStreamingChunk: (@Sendable (Data) -> Void)?

    private var engineObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?

    /// A Core Audio device UID, or nil to follow the system input for each recording.
    public var preferredInputDeviceID: String?

    private var engine: AVAudioEngine?
    private var capture: CaptureBuffer?
    private var streamProcessor: LiveStreamProcessor?
    private var lastDetectedWhisper = false

    public init() {}

    public static func availableInputDevices() -> [MicrophoneDevice] {
        MicrophoneHardware.availableDevices()
    }

    public var isWhispering: Bool {
        streamProcessor?.isWhispering ?? false
    }

    public var hasDetectedWhisper: Bool {
        streamProcessor?.hasDetectedWhisper ?? lastDetectedWhisper
    }

    /// The most recent level, scaled from approximately -60 dBFS to 0 dBFS, with sqrt visual boost during whisper.
    public var inputLevel: Double {
        guard let power = capture?.latestPower(), power > 0 else { return 0 }
        let linear = min(max((10 * log10(power) + 60) / 60, 0), 1)
        return StreamingWhisperGain.visualLevel(linear, isWhispering: isWhispering)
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
        let chunkHandler = onStreamingChunk
        let newProcessor = try LiveStreamProcessor(sourceRate: tapFormat.sampleRate, onChunk: chunkHandler)
        lastDetectedWhisper = false

        input.installTap(onBus: 0, bufferSize: 1_024, format: nil) { @Sendable buffer, _ in
            guard let slice = newCapture.appendAndCopySlice(buffer) else { return }
            newProcessor.enqueue(slice)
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
        streamProcessor = newProcessor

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

    public func flushStreamingChunk() -> Data? {
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        return streamProcessor?.flushRemaining()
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
        let processor = streamProcessor
        if let processor {
            lastDetectedWhisper = processor.hasDetectedWhisper
        }
        cancel()

        return {
            _ = processor?.flushRemaining()
            var pcm = try capture.withFinishedSamples { samples in
                try WAVEncoder.resample(samples, from: capture.sampleRate)
            }
            guard !pcm.isEmpty else { throw DictationError.emptyAudio }
            // Apply adaptive whisper gain normalization to the speech recognition copy (`P0-3`).
            _ = WhisperGainNormalizer.normalize(&pcm)
            return try SpeechAudio.inspect(SpeechAudio.wav(pcm: pcm))
        }
    }

    public func cancel() {
        removeObservers()
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        streamProcessor?.stop()
        streamProcessor = nil
        engine = nil
        capture = nil
    }
}

/// Reusable stateful `AVAudioConverter` + `StreamingWhisperGain` + `PCMFramer` running on a dedicated serial queue.
public final class LiveStreamProcessor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.jerryxin.voicedraft.audio-stream", qos: .userInitiated)
    private let stateLock = NSLock()
    private let monoInput: AVAudioFormat
    private let monoOutput: AVAudioFormat
    private let converter: AVAudioConverter
    private let onChunk: (@Sendable (Data) -> Void)?

    private var whisperGain = StreamingWhisperGain(sampleRate: SpeechAudio.sampleRate)
    private var framer = PCMFramer()
    private var _isWhispering = false
    private var _hasDetectedWhisper = false
    private var stopped = false

    public init(sourceRate: Double, onChunk: (@Sendable (Data) -> Void)?) throws {
        guard let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 1, interleaved: false),
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(SpeechAudio.sampleRate), channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            throw DictationError.recordingFailed
        }
        self.monoInput = inFmt
        self.monoOutput = outFmt
        self.converter = conv
        self.onChunk = onChunk
    }

    public var isWhispering: Bool { stateLock.withLock { _isWhispering } }
    public var hasDetectedWhisper: Bool { stateLock.withLock { _hasDetectedWhisper } }

    public func enqueue(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in
            self?.processSliceOnQueue(samples)
        }
    }

    /// Synchronously drains queued slices and flushes any trailing `< 100 ms` PCM16LE tail frame.
    public func flushRemaining() -> Data? {
        var tailData: Data?
        queue.sync {
            guard !stopped else { return }
            stopped = true
            let drained = convertOnQueue(samples: nil, endOfStream: true)
            if !drained.isEmpty {
                let gained = whisperGain.process(drained)
                updateWhisperFlags()
                for frame in framer.append(gained.samples) {
                    let bytes = RealtimeAudio.data(frame)
                    onChunk?(bytes)
                }
            }
            if let tail = framer.flush(), !tail.isEmpty {
                tailData = RealtimeAudio.data(tail)
            }
        }
        return tailData
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopped = true
        }
    }

    private func processSliceOnQueue(_ samples: [Float]) {
        guard !stopped else { return }
        let converted = convertOnQueue(samples: samples, endOfStream: false)
        guard !converted.isEmpty else { return }
        let gained = whisperGain.process(converted)
        updateWhisperFlags()
        let frames = framer.append(gained.samples)
        if let onChunk {
            for frame in frames {
                onChunk(RealtimeAudio.data(frame))
            }
        }
    }

    private func updateWhisperFlags() {
        let current = whisperGain.isWhispering
        let ever = whisperGain.hasDetectedWhisper
        stateLock.withLock {
            _isWhispering = current
            if ever { _hasDetectedWhisper = true }
        }
    }

    private func convertOnQueue(samples: [Float]?, endOfStream: Bool) -> [Int16] {
        let ratio = monoOutput.sampleRate / monoInput.sampleRate
        let approxOut = Int(ceil(Double(samples?.count ?? 512) * ratio)) + 128
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: monoOutput, frameCapacity: AVAudioFrameCount(max(512, approxOut))),
              let outChannel = outBuf.int16ChannelData?[0] else {
            return []
        }

        var offset = 0
        var produced: [Int16] = []
        while true {
            outBuf.frameLength = 0
            var convError: NSError?
            let status = converter.convert(to: outBuf, error: &convError) { requested, inputStatus in
                if let samples {
                    let remaining = samples.count - offset
                    guard remaining > 0 else {
                        inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                        return nil
                    }
                    let count = min(remaining, max(1, Int(requested)))
                    guard let inBuf = AVAudioPCMBuffer(pcmFormat: self.monoInput, frameCapacity: AVAudioFrameCount(count)),
                          let inChannel = inBuf.floatChannelData?[0] else {
                        inputStatus.pointee = .noDataNow
                        return nil
                    }
                    samples.withUnsafeBufferPointer { ptr in
                        if let base = ptr.baseAddress {
                            inChannel.update(from: base.advanced(by: offset), count: count)
                        }
                    }
                    inBuf.frameLength = AVAudioFrameCount(count)
                    offset += count
                    inputStatus.pointee = .haveData
                    return inBuf
                } else {
                    inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                    return nil
                }
            }
            if status == .error { break }
            let n = Int(outBuf.frameLength)
            if n > 0 {
                produced.append(contentsOf: UnsafeBufferPointer(start: outChannel, count: n))
            }
            if status == .endOfStream || status == .inputRanDry || n == 0 {
                if let samples, offset < samples.count, status != .error {
                    continue
                }
                break
            }
        }
        return produced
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

    func appendAndCopySlice(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        guard buffer.format.sampleRate == sampleRate, let source = buffer.floatChannelData?[0] else {
            return nil
        }

        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }

        let frames = min(Int(buffer.frameLength), capacity - count)
        guard frames > 0 else { return nil }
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

        return Array(UnsafeBufferPointer(start: destination, count: frames))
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
