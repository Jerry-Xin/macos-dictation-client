import DictationContracts
import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

/// Offline live-streaming provider backed by `ZipformerBackend` using pause-frozen prefix commits
/// and bounded tail-window incremental decoding so CPU stays controlled during long utterances.
public struct ZipformerRealtimeProvider: RealtimeSpeechProvider {
    private let backend: any ZipformerBackend
    private let decodeStepSamples: Int
    private let maxTailWindowSamples: Int

    public init(
        backend: any ZipformerBackend = SystemZipformerBackend(),
        decodeStepSeconds: TimeInterval = 0.6,
        maxTailWindowSeconds: TimeInterval = 12.0
    ) {
        self.backend = backend
        self.decodeStepSamples = max(1_600, Int((decodeStepSeconds * Double(SpeechAudio.sampleRate)).rounded()))
        self.maxTailWindowSamples = max(4_800, Int((maxTailWindowSeconds * Double(SpeechAudio.sampleRate)).rounded()))
    }

    public func supports(_ request: RealtimeRequest) -> Bool {
        let mode = request.request.mode
        return (mode == .dictate || mode == .verbatim) && backend.isModelInstalled()
    }

    public func open(_ request: RealtimeRequest, credential: String = ZipformerSpeechProvider.sentinelCredential) async throws -> any RealtimeSpeechSession {
        _ = credential
        let mode = request.request.mode
        guard mode == .dictate || mode == .verbatim else {
            throw RealtimeFailure.fatal(.offlineUnsupportedMode)
        }
        guard backend.isModelInstalled() else {
            throw RealtimeFailure.fatal(.offlineModelNotInstalled)
        }
        return ZipformerLiveSession(
            request: request,
            backend: backend,
            decodeStepSamples: decodeStepSamples,
            maxTailWindowSamples: maxTailWindowSamples
        )
    }
}

/// Incremental offline Zipformer session:
/// - Freezes completed clauses into `committed` when `PauseDetector` observes a >= 650 ms pause
///   (or when the active tail window exceeds `maxTailWindowSamples`).
/// - Runs at most one background tail decode at a time (never queues overlapping ONNX passes).
/// - Decodes the remaining active tail on `finish()` and applies `ZipformerPolish`.
public actor ZipformerLiveSession: RealtimeSpeechSession {
    public nonisolated let updates: AsyncStream<StreamingTranscript>
    private let continuation: AsyncStream<StreamingTranscript>.Continuation
    private let realtimeRequest: RealtimeRequest
    private let backend: any ZipformerBackend
    private let decodeStepSamples: Int
    private let maxTailWindowSamples: Int

    private var pauses = PauseDetector(pause: 0.65, thresholdDB: -45)
    private var activeSamples: [Int16] = []
    private var samplesSinceLastDecode = 0
    private var pendingFreezeAtSamples: Int?
    private var committedPrefix = ""
    private var latestTail = ""
    private var decodeTask: Task<Void, Never>?
    private var isDecoding = false
    private var isFinished = false
    private var isCancelled = false

    public init(
        request: RealtimeRequest,
        backend: any ZipformerBackend = SystemZipformerBackend(),
        decodeStepSamples: Int = 9_600,
        maxTailWindowSamples: Int = 192_000
    ) {
        self.realtimeRequest = request
        self.backend = backend
        self.decodeStepSamples = max(1_600, decodeStepSamples)
        self.maxTailWindowSamples = max(self.decodeStepSamples * 2, maxTailWindowSamples)
        var cont: AsyncStream<StreamingTranscript>.Continuation!
        self.updates = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont = $0 }
        self.continuation = cont
    }

    public func send(_ pcm16k: Data) async throws {
        if isCancelled { throw CancellationError() }
        guard !isFinished, pcm16k.count >= 2 else { return }
        let samples = RealtimeAudio.samples(pcm16k)
        guard !samples.isEmpty else { return }
        activeSamples.append(contentsOf: samples)
        samplesSinceLastDecode += samples.count

        if pauses.isPause(after: samples) || activeSamples.count >= maxTailWindowSamples {
            pendingFreezeAtSamples = activeSamples.count
        }

        if !isDecoding, (pendingFreezeAtSamples != nil || samplesSinceLastDecode >= decodeStepSamples) {
            scheduleIncrementalDecode()
        }
    }

    private func scheduleIncrementalDecode() {
        guard !isDecoding, !isFinished, !isCancelled, !activeSamples.isEmpty else { return }
        isDecoding = true
        samplesSinceLastDecode = 0
        let freezeCount = pendingFreezeAtSamples
        pendingFreezeAtSamples = nil
        let snapshotCount = freezeCount ?? activeSamples.count
        let snapshot = Array(activeSamples.prefix(snapshotCount))
        let vocabulary = realtimeRequest.request.vocabulary

        decodeTask = Task { [backend] in
            let wav = SpeechAudio.wav(pcm: snapshot)
            let decoded = (try? await backend.transcribe(wav: wav, vocabulary: vocabulary))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.completeIncrementalDecode(
                decoded: decoded,
                consumedSamples: freezeCount != nil ? snapshotCount : nil
            )
        }
    }

    private func completeIncrementalDecode(decoded: String, consumedSamples: Int?) {
        isDecoding = false
        guard !isFinished, !isCancelled else { return }

        if let consumedSamples {
            let dropCount = min(consumedSamples, activeSamples.count)
            activeSamples.removeFirst(dropCount)
            if !decoded.isEmpty {
                committedPrefix = Self.join(committedPrefix, decoded)
            }
            latestTail = ""
            emitCurrent()
        } else if decoded != latestTail {
            latestTail = decoded
            emitCurrent()
        }

        if pendingFreezeAtSamples != nil || samplesSinceLastDecode >= decodeStepSamples {
            // Adjust any pending freeze index if samples were just removed.
            if let consumedSamples, let pending = pendingFreezeAtSamples {
                let adjusted = pending - consumedSamples
                pendingFreezeAtSamples = adjusted > 0 ? min(adjusted, activeSamples.count) : nil
            }
            scheduleIncrementalDecode()
        }
    }

    private func emitCurrent() {
        let current = StreamingTranscript(committed: committedPrefix, tail: latestTail)
        if !current.isEmpty {
            continuation.yield(current)
        }
    }

    public func finish() async throws -> RealtimeResult {
        if isCancelled { throw CancellationError() }
        isFinished = true
        if let running = decodeTask {
            _ = await running.value
        }
        defer { continuation.finish() }
        if isCancelled { throw CancellationError() }

        let req = realtimeRequest.request
        var finalRaw = committedPrefix
        if !activeSamples.isEmpty {
            let wav = SpeechAudio.wav(pcm: activeSamples)
            let tailText = try await backend.transcribe(wav: wav, vocabulary: req.vocabulary)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            activeSamples.removeAll()
            if !tailText.isEmpty {
                finalRaw = Self.join(finalRaw, tailText)
            }
        } else if !latestTail.isEmpty {
            finalRaw = Self.join(finalRaw, latestTail)
        }

        let cleanRaw = finalRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRaw.isEmpty else {
            throw DictationError.noTranscript
        }

        req.trace.record(ZipformerSpeechProvider.modelID)
        var models = [ZipformerSpeechProvider.modelID]
        let polishMode: DictationMode = (req.mode == .dictate && realtimeRequest.polish) ? .dictate : .verbatim
        let polished = ZipformerPolish.apply(
            cleanRaw,
            mode: polishMode,
            vocabulary: req.vocabulary,
            writingVariant: req.writingVariant
        )
        if polished.changed {
            req.trace.record(ZipformerSpeechProvider.polishModelID, transcript: cleanRaw)
            models.append(ZipformerSpeechProvider.polishModelID)
        }
        return RealtimeResult(rawTranscript: cleanRaw, finalText: polished.text, models: models)
    }

    public func cancel() async {
        guard !isCancelled else { return }
        isCancelled = true
        decodeTask?.cancel()
        decodeTask = nil
        activeSamples.removeAll()
        continuation.finish()
    }

    private static func join(_ a: String, _ b: String) -> String {
        guard !a.isEmpty else { return b }
        guard !b.isEmpty else { return a }
        if let last = a.unicodeScalars.last,
           let first = b.unicodeScalars.first,
           last.isASCII && CharacterSet.alphanumerics.contains(last),
           first.isASCII && CharacterSet.alphanumerics.contains(first) {
            return a + " " + b
        }
        return a + b
    }
}
