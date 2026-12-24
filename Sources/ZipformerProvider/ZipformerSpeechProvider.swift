import AppleProvider
import AVFoundation
import DictationContracts
import Foundation
import OSLog
#if canImport(UIKit)
import UIKit
#endif
#if canImport(SherpaOnnxC)
import SherpaOnnxC
#endif

/// Pluggable backend for Zipformer offline speech recognition so unit tests cover lazy loading,
/// idle auto-unload, memory-warning eviction, hotword updates, and fallback rules deterministically.
public protocol ZipformerBackend: Sendable {
    func isModelInstalled() -> Bool
    func transcribe(wav: Data, vocabulary: [String]) async throws -> String
}

/// Decodes 16-bit PCM or 32-bit IEEE float WAV data directly in memory into mono `Float` samples in `[-1, 1]`
/// (falling back to `AVAudioFile` for non-standard compressed/extensible WAV containers).
public enum ZipformerWAVDecoder {
    public static func decodeMonoSamples(from wavData: Data) throws -> (sampleRate: Int, samples: [Float]) {
        if let fast = parseStandardPCMWAV(wavData) {
            return fast
        }
        let tempURL = try OfflineScratchDirectory.writeAtomic(
            wavData,
            filename: "heytype-zf-\(UUID().uuidString).wav"
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let file = try AVAudioFile(forReading: tempURL)
        let sr = Int(file.processingFormat.sampleRate.rounded())
        let frameCount = AVAudioFrameCount(file.length)
        guard sr > 0, frameCount > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sr), channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw DictationError.emptyAudio
        }
        try file.read(into: buffer)
        let length = Int(buffer.frameLength)
        guard length > 0, let channel = buffer.floatChannelData?[0] else {
            throw DictationError.emptyAudio
        }
        return (sr, Array(UnsafeBufferPointer(start: channel, count: length)))
    }

    private static func parseStandardPCMWAV(_ data: Data) -> (sampleRate: Int, samples: [Float])? {
        guard data.count >= 44,
              String(data: data.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: data.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
            return nil
        }
        var audioFormat: UInt16 = 0
        var channels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0
        var pcmRange: Range<Int>?

        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = Int(readLE32(data, at: offset + 4))
            let bodyStart = offset + 8
            guard chunkSize >= 0, bodyStart <= data.count else { return nil }
            let clampedEnd = min(data.count, bodyStart + chunkSize)

            if chunkID == "fmt ", clampedEnd - bodyStart >= 16 {
                audioFormat = readLE16(data, at: bodyStart)
                channels = readLE16(data, at: bodyStart + 2)
                sampleRate = readLE32(data, at: bodyStart + 4)
                bitsPerSample = readLE16(data, at: bodyStart + 14)
            } else if chunkID == "data" {
                pcmRange = bodyStart..<clampedEnd
                break
            }
            offset = bodyStart + chunkSize + (chunkSize % 2)
        }

        guard let range = pcmRange, channels >= 1, sampleRate > 0 else { return nil }
        let ch = Int(channels)
        if audioFormat == 1 && bitsPerSample == 16 {
            let bytesPerFrame = 2 * ch
            let frames = range.count / bytesPerFrame
            guard frames > 0 else { return (Int(sampleRate), []) }
            var out = [Float]()
            out.reserveCapacity(frames)
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                let start = base.advanced(by: range.lowerBound)
                if ch == 1 {
                    let ptr = start.assumingMemoryBound(to: Int16.self)
                    for i in 0..<frames {
                        out.append(Float(Int16(littleEndian: ptr[i])) / 32768.0)
                    }
                } else {
                    let ptr = start.assumingMemoryBound(to: Int16.self)
                    let scale = 1.0 / (32768.0 * Float(ch))
                    for f in 0..<frames {
                        var sum: Float = 0
                        let baseIdx = f * ch
                        for c in 0..<ch {
                            sum += Float(Int16(littleEndian: ptr[baseIdx + c]))
                        }
                        out.append(sum * scale)
                    }
                }
            }
            return (Int(sampleRate), out)
        }
        if audioFormat == 3 && bitsPerSample == 32 {
            let bytesPerFrame = 4 * ch
            let frames = range.count / bytesPerFrame
            guard frames > 0 else { return (Int(sampleRate), []) }
            var out = [Float]()
            out.reserveCapacity(frames)
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                let ptr = base.advanced(by: range.lowerBound).assumingMemoryBound(to: UInt32.self)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<ch {
                        sum += Float(bitPattern: UInt32(littleEndian: ptr[f * ch + c]))
                    }
                    out.append(sum / Float(ch))
                }
            }
            return (Int(sampleRate), out)
        }
        return nil
    }

    private static func readLE16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

/// Lifecycle-managed `sherpa-onnx` offline Zipformer runtime:
/// - **0 MB RAM while online**: recognizer is never allocated until an offline Zipformer request runs.
/// - **Hotword dynamic updates**: reuses the loaded ONNX recognizer across consecutive dictations and updates
///   `hotwords_file` via `SherpaOnnxOfflineRecognizerSetConfig` when personal dictionary terms change.
/// - **Idle & memory-pressure eviction**: automatically destroys the recognizer after `idleTimeoutSeconds`
///   (default `180s` / 3 minutes) or immediately upon iOS `didReceiveMemoryWarningNotification`.
public actor ZipformerRuntime {
    public protocol EngineHandle: AnyObject, Sendable {
        func updateHotwords(filePath: String, score: Float)
        func decode(samples: [Float], sampleRate: Int) throws -> String
    }

    public typealias EngineFactory = @Sendable (
        _ modelDirectory: URL,
        _ descriptor: ZipformerModelDescriptor,
        _ hotwordsFilePath: String,
        _ hotwordsScore: Float
    ) throws -> any EngineHandle

    public static let shared = ZipformerRuntime()
    public static let defaultIdleTimeoutSeconds: TimeInterval = 180

    private let descriptor: ZipformerModelDescriptor
    private let rootDirectory: URL?
    private let idleTimeoutSeconds: TimeInterval
    private let engineFactory: EngineFactory
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "zipformer-runtime")

    private var loadedEngine: (any EngineHandle)?
    private var hotwordCompiler: ZipformerHotwordCompiler?
    private var activeHotwordsContent: String?
    private var hotwordsFileURL: URL?
    private var idleUnloadTask: Task<Void, Never>?
    private var activeDecodes = 0
    private var unloadWhenIdle = false
    private var memoryObserverInstalled = false

    public init(
        descriptor: ZipformerModelDescriptor = .bilingualZhEnPunctInt8,
        rootDirectory: URL? = ZipformerModelStore.defaultRootDirectory(),
        idleTimeoutSeconds: TimeInterval = ZipformerRuntime.defaultIdleTimeoutSeconds,
        engineFactory: EngineFactory? = nil
    ) {
        self.descriptor = descriptor
        self.rootDirectory = rootDirectory
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.engineFactory = engineFactory ?? Self.makeNativeSherpaEngine
    }

    public var isLoaded: Bool {
        loadedEngine != nil
    }

    public func transcribe(wav: Data, vocabulary: [String]) async throws -> String {
        installMemoryWarningObserverIfNeeded()
        guard ZipformerModelStore.isInstalled(descriptor: descriptor, in: rootDirectory),
              let modelDir = ZipformerModelStore.modelDirectory(for: descriptor, in: rootDirectory) else {
            throw DictationError.offlineModelNotInstalled
        }

        let (sampleRate, samples) = try ZipformerWAVDecoder.decodeMonoSamples(from: wav)
        guard !samples.isEmpty else {
            throw DictationError.emptyAudio
        }

        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        activeDecodes += 1
        defer {
            activeDecodes -= 1
            if activeDecodes == 0 {
                if unloadWhenIdle {
                    unloadWhenIdle = false
                    performImmediateUnload(reason: "deferred_memory_pressure")
                } else {
                    scheduleIdleUnload()
                }
            }
        }

        let compiler: ZipformerHotwordCompiler
        if let existing = hotwordCompiler {
            compiler = existing
        } else {
            let loaded = try ZipformerHotwordCompiler(
                tokensFileURL: modelDir.appendingPathComponent(descriptor.tokensFilename)
            )
            hotwordCompiler = loaded
            compiler = loaded
        }

        let (hotwordsContent, compiledCount) = compiler.compileHotwordsFileContent(vocabulary: vocabulary)
        let hwPath = try prepareHotwordsFile(content: hotwordsContent)

        let engine: any EngineHandle
        if let existing = loadedEngine {
            if activeHotwordsContent != hotwordsContent {
                existing.updateHotwords(filePath: hwPath, score: ZipformerHotwordCompiler.defaultBoostScore)
                activeHotwordsContent = hotwordsContent
            }
            engine = existing
        } else {
            let created = try engineFactory(
                modelDir,
                descriptor,
                hwPath,
                ZipformerHotwordCompiler.defaultBoostScore
            )
            loadedEngine = created
            activeHotwordsContent = hotwordsContent
            logger.notice("loaded Zipformer recognizer id=\(self.descriptor.id, privacy: .public) hotwords=\(compiledCount, privacy: .public)")
            engine = created
        }

        try Task.checkCancellation()
        return try engine.decode(samples: samples, sampleRate: sampleRate)
    }

    /// Immediately frees the ONNX recognizer and any temporary hotwords file (or defers until an in-flight decode returns).
    public func unloadNow(reason: String = "manual") async {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        if activeDecodes > 0 {
            unloadWhenIdle = true
            return
        }
        performImmediateUnload(reason: reason)
    }

    private func performImmediateUnload(reason: String) {
        let wasLoaded = loadedEngine != nil
        loadedEngine = nil
        hotwordCompiler = nil
        activeHotwordsContent = nil
        if let url = hotwordsFileURL {
            try? FileManager.default.removeItem(at: url)
            hotwordsFileURL = nil
        }
        if wasLoaded {
            logger.notice("unloaded Zipformer recognizer reason=\(reason, privacy: .public)")
        }
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        let timeout = idleTimeoutSeconds
        guard timeout > 0 else {
            performImmediateUnload(reason: "idle_zero")
            return
        }
        let nanos = UInt64(max(0.01, timeout) * 1_000_000_000)
        idleUnloadTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanos)
            } catch {
                return
            }
            await self?.unloadIfIdleAfterTimeout()
        }
    }

    private func unloadIfIdleAfterTimeout() {
        guard activeDecodes == 0 else { return }
        performImmediateUnload(reason: "idle_timeout")
    }

    private func prepareHotwordsFile(content: String) throws -> String {
        guard !content.isEmpty else { return "" }
        let fm = FileManager.default
        if let existing = hotwordsFileURL {
            if activeHotwordsContent == content && fm.fileExists(atPath: existing.path) {
                return existing.path
            }
            if (try? fm.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil,
               (try? Data(content.utf8).write(to: existing, options: .atomic)) != nil {
                #if !os(iOS)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: existing.path)
                #endif
                return existing.path
            }
            try? fm.removeItem(at: existing)
            hotwordsFileURL = nil
        }
        let created = try OfflineScratchDirectory.writeAtomic(
            Data(content.utf8),
            filename: "heytype-zf-hw-\(UUID().uuidString).txt",
            fallbackRoot: rootDirectory
        )
        hotwordsFileURL = created
        return created.path
    }

    private func installMemoryWarningObserverIfNeeded() {
        guard !memoryObserverInstalled else { return }
        memoryObserverInstalled = true
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.unloadNow(reason: "ios_memory_warning") }
        }
        #endif
    }

    // MARK: - Native SherpaOnnxC Engine Handle

    private static let makeNativeSherpaEngine: EngineFactory = { modelDir, descriptor, hotwordsPath, hotwordsScore in
        #if canImport(SherpaOnnxC)
        return try NativeSherpaEngine(
            modelDirectory: modelDir,
            descriptor: descriptor,
            hotwordsFilePath: hotwordsPath,
            hotwordsScore: hotwordsScore
        )
        #else
        throw ZipformerModelError.runtimeUnavailable
        #endif
    }
}

/// Splits long waveforms into bounded chunks at quiet 40 ms energy valleys so non-streaming
/// Zipformer ONNX encoders never exceed their exported positional-embedding sequence limit (~30 s).
public enum ZipformerAudioChunker {
    public static let defaultMaxChunkSeconds: Double = 24.0
    public static let defaultMinChunkSeconds: Double = 16.0

    public static func split(
        samples: [Float],
        sampleRate: Int,
        maxChunkSeconds: Double = defaultMaxChunkSeconds,
        minChunkSeconds: Double = defaultMinChunkSeconds
    ) -> [[Float]] {
        guard !samples.isEmpty, sampleRate > 0 else { return [] }
        let maxLen = max(1, Int((maxChunkSeconds * Double(sampleRate)).rounded()))
        if samples.count <= maxLen {
            return [samples]
        }
        let minLen = max(1, min(maxLen, Int((minChunkSeconds * Double(sampleRate)).rounded())))
        let windowLen = max(1, sampleRate / 25) // 40 ms RMS window
        let stepLen = max(1, windowLen / 2)     // 20 ms hop

        var chunks: [[Float]] = []
        var cursor = 0
        while cursor < samples.count {
            let remaining = samples.count - cursor
            if remaining <= maxLen {
                chunks.append(Array(samples[cursor..<samples.count]))
                break
            }
            let searchStart = cursor + minLen
            let searchEnd = cursor + maxLen - windowLen
            var bestCut = cursor + maxLen
            if searchStart <= searchEnd {
                var minEnergy = Float.greatestFiniteMagnitude
                var pos = searchStart
                while pos <= searchEnd {
                    var energy: Float = 0
                    let end = pos + windowLen
                    for i in pos..<end {
                        let s = samples[i]
                        energy += s * s
                    }
                    if energy <= minEnergy {
                        minEnergy = energy
                        bestCut = pos + windowLen / 2
                    }
                    pos += stepLen
                }
            }
            if bestCut <= cursor {
                bestCut = cursor + maxLen
            }
            chunks.append(Array(samples[cursor..<bestCut]))
            cursor = bestCut
        }
        return chunks
    }
}

#if canImport(SherpaOnnxC)
private final class NativeSherpaEngine: ZipformerRuntime.EngineHandle, @unchecked Sendable {
    private let lock = NSLock()
    private let recognizer: OpaquePointer
    private let encoderPath: String
    private let decoderPath: String
    private let joinerPath: String
    private let tokensPath: String
    private let threadCount: Int32

    init(
        modelDirectory: URL,
        descriptor: ZipformerModelDescriptor,
        hotwordsFilePath: String,
        hotwordsScore: Float
    ) throws {
        self.encoderPath = modelDirectory.appendingPathComponent(descriptor.encoderFilename).path
        self.decoderPath = modelDirectory.appendingPathComponent(descriptor.decoderFilename).path
        self.joinerPath = modelDirectory.appendingPathComponent(descriptor.joinerFilename).path
        self.tokensPath = modelDirectory.appendingPathComponent(descriptor.tokensFilename).path
        #if os(iOS)
        // Limit mobile inference to 2 CPU threads to control peak RAM, battery drain, and thermal throttling.
        self.threadCount = 2
        #else
        let cores = ProcessInfo.processInfo.activeProcessorCount
        self.threadCount = Int32(min(4, max(2, cores / 2)))
        #endif

        var created: OpaquePointer?
        Self.withRecognizerConfig(
            encoderPath: encoderPath,
            decoderPath: decoderPath,
            joinerPath: joinerPath,
            tokensPath: tokensPath,
            numThreads: threadCount,
            hotwordsFilePath: hotwordsFilePath,
            hotwordsScore: hotwordsScore
        ) { cfgPtr in
            created = SherpaOnnxCreateOfflineRecognizer(cfgPtr)
        }
        guard let ptr = created else {
            throw ZipformerModelError.extractionFailed("无法初始化 Zipformer 离线推理引擎")
        }
        self.recognizer = ptr
    }

    deinit {
        SherpaOnnxDestroyOfflineRecognizer(recognizer)
    }

    func updateHotwords(filePath: String, score: Float) {
        lock.withLock {
            Self.withRecognizerConfig(
                encoderPath: encoderPath,
                decoderPath: decoderPath,
                joinerPath: joinerPath,
                tokensPath: tokensPath,
                numThreads: threadCount,
                hotwordsFilePath: filePath,
                hotwordsScore: score
            ) { cfgPtr in
                SherpaOnnxOfflineRecognizerSetConfig(recognizer, cfgPtr)
            }
        }
    }

    func decode(samples: [Float], sampleRate: Int) throws -> String {
        let chunks = ZipformerAudioChunker.split(samples: samples, sampleRate: sampleRate)
        guard !chunks.isEmpty else { return "" }
        var segments: [String] = []
        segments.reserveCapacity(chunks.count)
        for chunk in chunks {
            try Task.checkCancellation()
            let piece = try lock.withLock {
                try decodeSingleChunk(chunk, sampleRate: sampleRate)
            }.trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty {
                segments.append(piece)
            }
        }
        return Self.joinSegments(segments)
    }

    private func decodeSingleChunk(_ chunk: [Float], sampleRate: Int) throws -> String {
        guard let stream = SherpaOnnxCreateOfflineStream(recognizer) else {
            throw DictationError.invalidResponse
        }
        defer { SherpaOnnxDestroyOfflineStream(stream) }

        chunk.withUnsafeBufferPointer { buf in
            SherpaOnnxAcceptWaveformOffline(stream, Int32(sampleRate), buf.baseAddress, Int32(buf.count))
        }
        SherpaOnnxDecodeOfflineStream(recognizer, stream)

        guard let resultPtr = SherpaOnnxGetOfflineStreamResult(stream) else {
            return ""
        }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(resultPtr) }
        guard let cStr = resultPtr.pointee.text else { return "" }
        return String(cString: cStr)
    }

    private static func joinSegments(_ segments: [String]) -> String {
        guard var out = segments.first else { return "" }
        for next in segments.dropFirst() {
            if let last = out.unicodeScalars.last,
               let first = next.unicodeScalars.first,
               last.isASCII && CharacterSet.alphanumerics.contains(last),
               first.isASCII && CharacterSet.alphanumerics.contains(first) {
                out.append(" ")
            }
            out.append(next)
        }
        return out
    }

    private static func withRecognizerConfig(
        encoderPath: String,
        decoderPath: String,
        joinerPath: String,
        tokensPath: String,
        numThreads: Int32,
        hotwordsFilePath: String,
        hotwordsScore: Float,
        body: (UnsafePointer<SherpaOnnxOfflineRecognizerConfig>) -> Void
    ) {
        let encC = Array(encoderPath.utf8CString)
        let decC = Array(decoderPath.utf8CString)
        let joinC = Array(joinerPath.utf8CString)
        let tokC = Array(tokensPath.utf8CString)
        let provC = Array("cpu".utf8CString)
        let methodC = Array("modified_beam_search".utf8CString)
        let hwC = Array(hotwordsFilePath.utf8CString)

        encC.withUnsafeBufferPointer { encBuf in
            decC.withUnsafeBufferPointer { decBuf in
                joinC.withUnsafeBufferPointer { joinBuf in
                    tokC.withUnsafeBufferPointer { tokBuf in
                        provC.withUnsafeBufferPointer { provBuf in
                            methodC.withUnsafeBufferPointer { methodBuf in
                                hwC.withUnsafeBufferPointer { hwBuf in
                                    var cfg = SherpaOnnxOfflineRecognizerConfig()
                                    cfg.feat_config.sample_rate = 16_000
                                    cfg.feat_config.feature_dim = 80
                                    cfg.model_config.transducer.encoder = encBuf.baseAddress
                                    cfg.model_config.transducer.decoder = decBuf.baseAddress
                                    cfg.model_config.transducer.joiner = joinBuf.baseAddress
                                    cfg.model_config.tokens = tokBuf.baseAddress
                                    cfg.model_config.num_threads = numThreads
                                    cfg.model_config.provider = provBuf.baseAddress
                                    cfg.decoding_method = methodBuf.baseAddress
                                    cfg.max_active_paths = 8
                                    if !hotwordsFilePath.isEmpty {
                                        cfg.hotwords_file = hwBuf.baseAddress
                                        cfg.hotwords_score = hotwordsScore
                                    }
                                    withUnsafePointer(to: &cfg, body)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
#endif

public struct SystemZipformerBackend: ZipformerBackend {
    private let descriptor: ZipformerModelDescriptor
    private let rootDirectory: URL?
    private let runtime: ZipformerRuntime

    public init(
        descriptor: ZipformerModelDescriptor = .bilingualZhEnPunctInt8,
        rootDirectory: URL? = ZipformerModelStore.defaultRootDirectory(),
        runtime: ZipformerRuntime = .shared
    ) {
        self.descriptor = descriptor
        self.rootDirectory = rootDirectory
        self.runtime = runtime
    }

    public func isModelInstalled() -> Bool {
        ZipformerModelStore.isInstalled(descriptor: descriptor, in: rootDirectory)
    }

    public func transcribe(wav: Data, vocabulary: [String]) async throws -> String {
        try await runtime.transcribe(wav: wav, vocabulary: vocabulary)
    }
}

/// Bilingual Chinese-English `sherpa-onnx` int8 Zipformer offline `SpeechProvider`
/// with SentencePiece BPE hotword biasing and Pinyin homophone personal dictionary matching.
public struct ZipformerSpeechProvider: SpeechProvider {
    public static let modelID = "zipformer-zh-en-int8"
    public static let polishModelID = "zipformer-dict-polish"
    public static let sentinelCredential = "zipformer-on-device"

    /// Required by `SpeechProvider`; never inserted into the BYOK `ProviderID` table.
    public var id: ProviderID { .qwen }

    private let backend: any ZipformerBackend

    public init(backend: any ZipformerBackend = SystemZipformerBackend()) {
        self.backend = backend
    }

    public var isModelInstalled: Bool {
        backend.isModelInstalled()
    }

    public func canProcessOffline(mode: DictationMode) -> Bool {
        mode == .dictate || mode == .verbatim
    }

    public func process(_ request: ProviderRequest, apiKey: String = ZipformerSpeechProvider.sentinelCredential) async throws -> String {
        guard canProcessOffline(mode: request.mode) else {
            throw DictationError.offlineUnsupportedMode
        }
        guard !request.audio.wav.isEmpty else {
            throw DictationError.emptyAudio
        }
        guard backend.isModelInstalled() else {
            throw DictationError.offlineModelNotInstalled
        }

        let rawTranscript = try await backend.transcribe(
            wav: request.audio.wav,
            vocabulary: request.vocabulary
        )
        try Task.checkCancellation()

        let cleanRaw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRaw.isEmpty else {
            throw DictationError.noTranscript
        }
        request.trace.record(Self.modelID)

        let polished = ZipformerPolish.apply(
            cleanRaw,
            mode: request.mode,
            vocabulary: request.vocabulary,
            writingVariant: request.writingVariant
        )
        if polished.changed {
            request.trace.record(Self.polishModelID, transcript: cleanRaw)
        }
        return polished.text
    }
}
