import AVFoundation
import DictationContracts
import Foundation
import Speech

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

/// Pluggable live-stream recognizer handle so offline tests verify partial updates, finalization,
/// and cancellation without hardware microphone or TCC dialogs.
public protocol AppleLiveRecognizerStream: Sendable {
    func append(pcm16k: Data) async throws
    func finish() async throws -> (text: String, tier: AppleSpeechTier)
    func cancel() async
}

public protocol AppleLiveDraftBackend: Sendable {
    func supports(mode: DictationMode) -> Bool
    func openStream(
        languageHint: String?,
        vocabulary: [String],
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> any AppleLiveRecognizerStream
    func postProcess(transcript: String, request: ProviderRequest, terms: [String]) async throws -> (text: String, tier: ApplePostProcessTier)?
}

/// Realtime on-device speech provider powered by Apple `SFSpeechAudioBufferRecognitionRequest`
/// (`requiresOnDeviceRecognition = true`), used when offline or when `pureOfflineMode` is active.
public struct AppleRealtimeProvider: RealtimeSpeechProvider {
    private let backend: any AppleLiveDraftBackend

    public init(backend: any AppleLiveDraftBackend = SystemAppleLiveDraftBackend()) {
        self.backend = backend
    }

    public func supports(_ request: RealtimeRequest) -> Bool {
        backend.supports(mode: request.request.mode)
    }

    public func open(_ request: RealtimeRequest, credential: String = AppleSpeechCredential.sentinel) async throws -> any RealtimeSpeechSession {
        _ = credential
        guard supports(request) else {
            throw RealtimeFailure.fatal(.offlineUnsupportedMode)
        }
        let session = AppleLiveDraftSession(request: request, backend: backend)
        await session.start()
        return session
    }
}

/// Stateful on-device live draft session that emits partial transcripts during recording and runs local polish on `finish()`.
public actor AppleLiveDraftSession: RealtimeSpeechSession {
    public nonisolated let updates: AsyncStream<StreamingTranscript>
    private let continuation: AsyncStream<StreamingTranscript>.Continuation
    private let realtimeRequest: RealtimeRequest
    private let backend: any AppleLiveDraftBackend

    private var stream: (any AppleLiveRecognizerStream)?
    private var backlog: [Data] = []
    private var openError: Error?
    private var isOpening = false
    private var isFinished = false
    private var isCancelled = false
    private var latestPartial = ""

    public init(request: RealtimeRequest, backend: any AppleLiveDraftBackend = SystemAppleLiveDraftBackend()) {
        self.realtimeRequest = request
        self.backend = backend
        var cont: AsyncStream<StreamingTranscript>.Continuation!
        self.updates = AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont = $0 }
        self.continuation = cont
    }

    public func start() async {
        guard !isOpening, stream == nil, !isCancelled else { return }
        isOpening = true
        let req = realtimeRequest.request
        do {
            let opened = try await backend.openStream(
                languageHint: req.languageHint,
                vocabulary: req.vocabulary
            ) { [weak self] partial in
                Task { await self?.handlePartial(partial) }
            }
            if isCancelled {
                await opened.cancel()
                isOpening = false
                return
            }
            stream = opened
            for chunk in backlog {
                try await opened.append(pcm16k: chunk)
            }
            backlog.removeAll()
        } catch {
            openError = error
            backlog.removeAll()
            continuation.finish()
        }
        isOpening = false
    }

    private func handlePartial(_ text: String) {
        guard !isFinished, !isCancelled else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != latestPartial else { return }
        latestPartial = trimmed
        continuation.yield(StreamingTranscript(committed: "", tail: trimmed))
    }

    public func send(_ pcm16k: Data) async throws {
        if isCancelled { throw CancellationError() }
        if let openError { throw Self.wrapError(openError) }
        guard !isFinished, !pcm16k.isEmpty else { return }
        if let stream {
            try await stream.append(pcm16k: pcm16k)
        } else {
            backlog.append(pcm16k)
        }
    }

    public func finish() async throws -> RealtimeResult {
        if isCancelled { throw CancellationError() }
        isFinished = true
        defer { continuation.finish() }
        if let openError { throw Self.wrapError(openError) }
        guard let stream else {
            throw DictationError.noTranscript
        }

        let (rawText, asrTier) = try await stream.finish()
        let cleanRaw = (rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? latestPartial : rawText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRaw.isEmpty else {
            throw DictationError.noTranscript
        }

        let req = realtimeRequest.request
        req.trace.record(asrTier.rawValue)
        var models = [asrTier.rawValue]

        if req.mode == .verbatim || !realtimeRequest.polish {
            let verbatim = AppleOfflinePolish.apply(
                cleanRaw,
                mode: .verbatim,
                vocabulary: req.vocabulary,
                writingVariant: req.writingVariant
            ).text
            return RealtimeResult(rawTranscript: cleanRaw, finalText: verbatim, models: models)
        }

        let terms = AppleSpeechProvider.contextualTerms(from: req.vocabulary)
        if let modelOutput = try? await backend.postProcess(transcript: cleanRaw, request: req, terms: terms) {
            let polished = AppleOfflinePolish.apply(
                modelOutput.text,
                mode: .verbatim,
                vocabulary: req.vocabulary,
                writingVariant: req.writingVariant
            ).text
            if !polished.isEmpty {
                req.trace.record(modelOutput.tier.rawValue, transcript: polished != cleanRaw ? cleanRaw : nil)
                models.append(modelOutput.tier.rawValue)
                return RealtimeResult(rawTranscript: cleanRaw, finalText: polished, models: models)
            }
        }

        guard req.mode == .dictate else {
            throw RealtimeFailure.fatal(.offlineUnsupportedMode)
        }
        let local = AppleOfflinePolish.apply(
            cleanRaw,
            mode: .dictate,
            vocabulary: req.vocabulary,
            writingVariant: req.writingVariant
        )
        if local.changed {
            req.trace.record(ApplePostProcessTier.localPolish.rawValue, transcript: cleanRaw)
            models.append(ApplePostProcessTier.localPolish.rawValue)
        }
        return RealtimeResult(rawTranscript: cleanRaw, finalText: local.text, models: models)
    }

    public func cancel() async {
        guard !isCancelled else { return }
        isCancelled = true
        backlog.removeAll()
        continuation.finish()
        let active = stream
        stream = nil
        await active?.cancel()
    }

    private static func wrapError(_ error: Error) -> Error {
        if let failure = error as? RealtimeFailure { return failure }
        if let dictation = error as? DictationError { return RealtimeFailure.fatal(dictation) }
        return error
    }
}

public struct SystemAppleLiveDraftBackend: AppleLiveDraftBackend {
    private let batchBackend = SystemAppleSpeechBackend()

    public init() {}

    public func supports(mode: DictationMode) -> Bool {
        mode == .dictate || mode == .verbatim
    }

    public func openStream(
        languageHint: String?,
        vocabulary: [String],
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> any AppleLiveRecognizerStream {
        try await Self.ensureAuthorization()
        let supported = Set(SFSpeechRecognizer.supportedLocales().map(\.identifier))
        guard let match = AppleSpeechLocale.resolve(
            languageHint: languageHint,
            supported: supported,
            supportsOnDevice: { id in
                SFSpeechRecognizer(locale: Locale(identifier: id))?.supportsOnDeviceRecognition == true
            }
        ),
        match.onDeviceReady,
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: match.identifier)),
        recognizer.supportsOnDeviceRecognition else {
            let fallbackName = languageHint ?? Locale.current.identifier
            throw DictationError.offlineUnavailable(locale: AppleSpeechLocale.displayName(for: fallbackName))
        }

        let contextual = AppleSpeechProvider.contextualTerms(from: vocabulary)
        var tier: AppleSpeechTier = .sfSpeechOnDevice
        var customLM: SFSpeechLanguageModel.Configuration?
        if #available(macOS 15.0, iOS 18.0, *) {
            let locale = Locale(identifier: match.identifier)
            if let cfg = await AppleCustomLanguageModelCache.shared.configuration(locale: locale, vocabulary: vocabulary) {
                customLM = cfg
                tier = .sfSpeechOnDeviceLM
            }
        }
        return try NativeSFSpeechBufferStream(
            recognizer: recognizer,
            tier: tier,
            contextualStrings: contextual,
            customLM: customLM,
            onPartial: onPartial
        )
    }

    public func postProcess(
        transcript: String,
        request: ProviderRequest,
        terms: [String]
    ) async throws -> (text: String, tier: ApplePostProcessTier)? {
        try await batchBackend.postProcess(transcript: transcript, request: request, terms: terms)
    }

    private static func ensureAuthorization() async throws {
        let current = SFSpeechRecognizer.authorizationStatus()
        let resolved: SFSpeechRecognizerAuthorizationStatus
        if current == .notDetermined {
            resolved = await withCheckedContinuation { cont in
                SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
            }
        } else {
            resolved = current
        }
        guard resolved == .authorized else {
            throw DictationError.permissionDenied("语音识别")
        }
    }
}

private final class NativeSFSpeechBufferStream: AppleLiveRecognizerStream, @unchecked Sendable {
    private let lock = NSLock()
    private let format: AVAudioFormat
    private let request: SFSpeechAudioBufferRecognitionRequest
    private let tier: AppleSpeechTier
    private var task: SFSpeechRecognitionTask?
    private var latestText = ""
    private var terminalResult: Result<String, Error>?
    private var waiter: CheckedContinuation<String, Error>?

    init(
        recognizer: SFSpeechRecognizer,
        tier: AppleSpeechTier,
        contextualStrings: [String],
        customLM: SFSpeechLanguageModel.Configuration?,
        onPartial: @escaping @Sendable (String) -> Void
    ) throws {
        guard let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(SpeechAudio.sampleRate),
            channels: 1,
            interleaved: true
        ) else {
            throw DictationError.audioUnavailable
        }
        self.format = pcmFormat
        self.tier = tier
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        req.taskHint = .dictation
        if !contextualStrings.isEmpty {
            req.contextualStrings = contextualStrings
        }
        if let customLM {
            req.customizedLanguageModel = customLM
        }
        self.request = req
        self.task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            self?.handleCallback(result: result, error: error, onPartial: onPartial)
        }
    }

    private func handleCallback(
        result: SFSpeechRecognitionResult?,
        error: Error?,
        onPartial: @Sendable (String) -> Void
    ) {
        var partialToEmit: String?
        var contToResume: (CheckedContinuation<String, Error>, Result<String, Error>)?

        lock.withLock {
            if let result {
                let text = result.bestTranscription.formattedString
                latestText = text
                if result.isFinal {
                    let outcome: Result<String, Error> = .success(text)
                    if terminalResult == nil {
                        terminalResult = outcome
                        if let waiter {
                            contToResume = (waiter, outcome)
                            self.waiter = nil
                        }
                    }
                } else {
                    partialToEmit = text
                }
            }
            if let error, terminalResult == nil {
                let nsError = error as NSError
                let outcome: Result<String, Error>
                if !latestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    outcome = .success(latestText)
                } else if nsError.domain == "kAFAssistantErrorDomain", [1110, 203, 216].contains(nsError.code) {
                    outcome = .failure(DictationError.noTranscript)
                } else {
                    outcome = .failure(error)
                }
                terminalResult = outcome
                if let waiter {
                    contToResume = (waiter, outcome)
                    self.waiter = nil
                }
            }
        }

        if let partialToEmit {
            onPartial(partialToEmit)
        }
        if let (cont, outcome) = contToResume {
            cont.resume(with: outcome)
        }
    }

    func append(pcm16k: Data) async throws {
        let sampleCount = pcm16k.count / 2
        guard sampleCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)),
              let channel = buffer.int16ChannelData?[0] else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        pcm16k.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(channel, base, sampleCount * 2)
        }
        request.append(buffer)
    }

    func finish() async throws -> (text: String, tier: AppleSpeechTier) {
        request.endAudio()
        let text: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                let immediate = lock.withLock { () -> Result<String, Error>? in
                    if let terminalResult { return terminalResult }
                    waiter = cont
                    return nil
                }
                if let immediate {
                    cont.resume(with: immediate)
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
        return (text, tier)
    }

    func cancel() async {
        request.endAudio()
        let (activeTask, waiting) = lock.withLock { () -> (SFSpeechRecognitionTask?, CheckedContinuation<String, Error>?) in
            let t = task
            task = nil
            let w = waiter
            waiter = nil
            if terminalResult == nil {
                terminalResult = .failure(CancellationError())
            }
            return (t, w)
        }
        activeTask?.cancel()
        waiting?.resume(throwing: CancellationError())
    }
}
