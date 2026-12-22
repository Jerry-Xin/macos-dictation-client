import AVFoundation
import Darwin
import DictationContracts
import Foundation
import OSLog
import Speech
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Which OS-generation Apple on-device speech recognition engine executed the request.
public enum AppleSpeechTier: String, Equatable, Sendable {
    /// macOS 26+ / iOS 26+: Next-generation `SpeechAnalyzer` + `SpeechTranscriber`.
    case speechTranscriber = "apple-speech-transcriber"
    /// macOS 15+ / iOS 18+: `SFSpeechRecognizer` on-device with compiled `SFSpeechLanguageModel` custom vocabulary.
    case sfSpeechOnDeviceLM = "apple-speech-ondevice-lm"
    /// macOS 14+ / iOS 17+: `SFSpeechRecognizer` on-device with `contextualStrings` vocabulary hints.
    case sfSpeechOnDevice = "apple-speech-ondevice"
}

/// Which on-device post-processing tier refined the raw speech transcript.
public enum ApplePostProcessTier: String, Equatable, Sendable {
    /// macOS 26+ / iOS 26+ with Apple Intelligence ready: `FoundationModels` (`LanguageModelSession`).
    case foundationModel = "apple-foundation-model"
    /// Deterministic zero-RAM local filler removal, dictionary casing normalization, and writing variant transform.
    case localPolish = "apple-local-polish"
}

/// Pluggable backend so offline unit tests verify every OS tier and failure path without hardware dialogs.
public protocol AppleSpeechBackend: Sendable {
    func supportsOffline(mode: DictationMode) -> Bool
    func transcribe(wav: Data, languageHint: String?, vocabulary: [String]) async throws -> (text: String, tier: AppleSpeechTier)
    func postProcess(transcript: String, request: ProviderRequest, terms: [String]) async throws -> (text: String, tier: ApplePostProcessTier)?
}

/// Sentinel credential passed through `SpeechProvider.process(_:apiKey:)` for local on-device requests.
public enum AppleSpeechCredential {
    public static let sentinel = "apple-on-device"
}

/// Apple native on-device offline `SpeechProvider` (0 MB bundle size overhead, zero network traffic).
///
/// Automatically selects the newest available Apple speech & on-device intelligence APIs on the current OS:
/// - **macOS 26+ / iOS 26+**: `SpeechAnalyzer` + `SpeechTranscriber`, plus `FoundationModels` (`SystemLanguageModel`)
///   when Apple Intelligence is enabled on the device (falling back cleanly when assets are not installed).
/// - **macOS 15+ / iOS 18+**: `SFSpeechRecognizer` (`requiresOnDeviceRecognition = true`, `addsPunctuation = true`)
///   enhanced with background-cached `SFCustomLanguageModelData` / `SFSpeechLanguageModel` custom vocabulary.
/// - **macOS 14 / iOS 17**: `SFSpeechRecognizer` (`requiresOnDeviceRecognition = true`, `addsPunctuation = true`,
///   `contextualStrings` personal dictionary injection) + deterministic zero-RAM local cleanup.
public struct AppleSpeechProvider: SpeechProvider {
    /// Required by `SpeechProvider`; never inserted into the BYOK `ProviderID` table.
    public var id: ProviderID { .google }

    private let backend: any AppleSpeechBackend

    public init(backend: any AppleSpeechBackend = SystemAppleSpeechBackend()) {
        self.backend = backend
    }

    public func canProcessOffline(mode: DictationMode) -> Bool {
        backend.supportsOffline(mode: mode)
    }

    public static func supportsOfflineByDefault(mode: DictationMode) -> Bool {
        SystemAppleSpeechBackend.supportsModeOnCurrentSystem(mode)
    }

    public func process(_ request: ProviderRequest, apiKey: String = AppleSpeechCredential.sentinel) async throws -> String {
        guard backend.supportsOffline(mode: request.mode) else {
            throw DictationError.offlineUnsupportedMode
        }
        guard !request.audio.wav.isEmpty else {
            throw DictationError.emptyAudio
        }

        let terms = AppleSpeechProvider.contextualTerms(from: request.vocabulary)
        let (rawTranscript, asrTier) = try await backend.transcribe(
            wav: request.audio.wav,
            languageHint: request.languageHint,
            vocabulary: request.vocabulary
        )
        try Task.checkCancellation()

        let cleanRaw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRaw.isEmpty else {
            throw DictationError.noTranscript
        }
        request.trace.record(asrTier.rawValue)

        if request.mode == .verbatim {
            let verbatim = AppleOfflinePolish.apply(
                cleanRaw,
                mode: .verbatim,
                vocabulary: request.vocabulary,
                writingVariant: request.writingVariant
            )
            return verbatim.text
        }

        if let modelOutput = try await backend.postProcess(transcript: cleanRaw, request: request, terms: terms) {
            let polished = AppleOfflinePolish.apply(
                modelOutput.text,
                mode: .verbatim,
                vocabulary: request.vocabulary,
                writingVariant: request.writingVariant
            ).text
            if !polished.isEmpty {
                request.trace.record(modelOutput.tier.rawValue, transcript: polished != cleanRaw ? cleanRaw : nil)
                return polished
            }
        }

        guard request.mode == .dictate else {
            throw DictationError.offlineUnsupportedMode
        }
        let local = AppleOfflinePolish.apply(
            cleanRaw,
            mode: .dictate,
            vocabulary: request.vocabulary,
            writingVariant: request.writingVariant
        )
        if local.changed {
            request.trace.record(ApplePostProcessTier.localPolish.rawValue, transcript: cleanRaw)
        }
        return local.text
    }

    /// Selects up to 100 recent valid personal dictionary terms for `SFSpeechRecognitionRequest.contextualStrings`.
    public static func contextualTerms(from vocabulary: [String], limit: Int = 100) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for word in vocabulary.reversed() {
            guard let term = DictionaryVocabulary.term(word),
                  term.count <= 48,
                  seen.insert(DictionaryVocabulary.matchKey(term)).inserted else { continue }
            out.append(term)
            if out.count == limit { break }
        }
        return Array(out.reversed())
    }
}

public struct SystemAppleSpeechBackend: AppleSpeechBackend {
    private static let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "offline-speech")

    public init() {}

    public static func supportsModeOnCurrentSystem(_ mode: DictationMode) -> Bool {
        switch mode {
        case .dictate, .verbatim:
            return true
        case .translate:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, iOS 26.0, *) {
                return SystemLanguageModel.default.isAvailable
            }
            #endif
            return false
        case .rewrite, .ask:
            return false
        }
    }

    public func supportsOffline(mode: DictationMode) -> Bool {
        Self.supportsModeOnCurrentSystem(mode)
    }

    public func transcribe(
        wav: Data,
        languageHint: String?,
        vocabulary: [String]
    ) async throws -> (text: String, tier: AppleSpeechTier) {
        let tempURL = try Self.writeTemporaryWAV(wav)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        // Tier 3 (macOS 26+ / iOS 26+): Try next-gen SpeechAnalyzer + SpeechTranscriber first when its
        // local asset is already installed on-device (never attempts a network download while offline).
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            if let modern = try await transcribeWithSpeechAnalyzerIfInstalled(
                audioURL: tempURL,
                languageHint: languageHint
            ) {
                return (modern, .speechTranscriber)
            }
        }
        #endif

        // Tier 2 (macOS 15+ / iOS 18+) & Tier 1 (macOS 14 / iOS 17): SFSpeechRecognizer with strict
        // requiresOnDeviceRecognition = true, contextualStrings, and (on macOS 15+ / iOS 18+) cached SFSpeechLanguageModel.
        try await Self.ensureSpeechAuthorization()

        let supported = Set(SFSpeechRecognizer.supportedLocales().map(\.identifier))
        guard let match = AppleSpeechLocale.resolve(
            languageHint: languageHint,
            supported: supported,
            supportsOnDevice: { id in
                SFSpeechRecognizer(locale: Locale(identifier: id))?.supportsOnDeviceRecognition == true
            }
        ) else {
            throw DictationError.offlineUnavailable(locale: languageHint ?? Locale.current.identifier)
        }
        guard match.onDeviceReady,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: match.identifier)),
              recognizer.supportsOnDeviceRecognition else {
            throw DictationError.offlineUnavailable(locale: AppleSpeechLocale.displayName(for: match.identifier))
        }

        let contextual = AppleSpeechProvider.contextualTerms(from: vocabulary)
        if #available(macOS 15.0, iOS 18.0, *) {
            let locale = Locale(identifier: match.identifier)
            if let customLM = await AppleCustomLanguageModelCache.shared.configuration(
                locale: locale,
                vocabulary: vocabulary
            ) {
                do {
                    let text = try await Self.runSFSpeechRequest(
                        recognizer: recognizer,
                        audioURL: tempURL,
                        contextualStrings: contextual,
                        customLM: customLM
                    )
                    return (text, .sfSpeechOnDeviceLM)
                } catch {
                    try Task.checkCancellation()
                    if let dictationError = error as? DictationError, dictationError == .noTranscript {
                        throw dictationError
                    }
                    // If the supplemental LM failed for any reason, invalidate it and retry immediately with contextualStrings.
                    await AppleCustomLanguageModelCache.shared.invalidate(locale: locale, vocabulary: vocabulary)
                    Self.logger.notice("retrying offline speech without custom LM code=\((error as NSError).code, privacy: .public)")
                }
            }
        }

        let text = try await Self.runSFSpeechRequest(
            recognizer: recognizer,
            audioURL: tempURL,
            contextualStrings: contextual,
            customLM: nil
        )
        return (text, .sfSpeechOnDevice)
    }

    public func postProcess(
        transcript: String,
        request: ProviderRequest,
        terms: [String]
    ) async throws -> (text: String, tier: ApplePostProcessTier)? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *), SystemLanguageModel.default.isAvailable {
            switch request.mode {
            case .dictate:
                if let polished = try? await polishWithFoundationModel(transcript: transcript, request: request, terms: terms),
                   !polished.isEmpty {
                    return (polished, .foundationModel)
                }
                return nil
            case .translate:
                let translated = try await translateWithFoundationModel(transcript: transcript, targetLanguage: request.targetLanguage, terms: terms)
                return (translated, .foundationModel)
            default:
                return nil
            }
        }
        #endif
        return nil
    }

    // MARK: - Tier 3 (macOS 26+ / iOS 26+)

    #if canImport(FoundationModels)
    @available(macOS 26.0, iOS 26.0, *)
    private func transcribeWithSpeechAnalyzerIfInstalled(
        audioURL: URL,
        languageHint: String?
    ) async throws -> String? {
        let installed = Set((await SpeechTranscriber.installedLocales).map(\.identifier))
        let supported = Set((await SpeechTranscriber.supportedLocales).map(\.identifier))
        guard !installed.isEmpty,
              let match = AppleSpeechLocale.resolve(
                languageHint: languageHint,
                supported: supported,
                supportsOnDevice: { installed.contains($0) }
              ),
              match.onDeviceReady,
              let targetLocale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: match.identifier))
        else {
            return nil
        }

        let transcriber = SpeechTranscriber(locale: targetLocale, preset: .transcription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let audioFile = try AVAudioFile(forReading: audioURL)

        let collector = Task<String, Error> {
            var segments: [String] = []
            for try await result in transcriber.results where result.isFinal {
                let piece = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { segments.append(piece) }
            }
            return segments.joined()
        }

        do {
            if let lastTime = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastTime)
            } else {
                await analyzer.cancelAndFinishNow()
                collector.cancel()
                return ""
            }
            return try await collector.value
        } catch {
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            if error is CancellationError { throw error }
            Self.logger.notice("SpeechAnalyzer fell back to SFSpeechRecognizer code=\((error as NSError).code, privacy: .public)")
            return nil
        }
    }

    @available(macOS 26.0, iOS 26.0, *)
    private func polishWithFoundationModel(
        transcript: String,
        request: ProviderRequest,
        terms: [String]
    ) async throws -> String {
        var instructions = """
        You clean up raw speech dictation transcripts. Output ONLY the cleaned transcript text with no quotes, explanations, or commentary.
        Remove only obvious spoken fillers (um, uh, 嗯, 呃, 那个) and accidental stutters while strictly preserving all original meaning, tone, names, numbers, and technical terms. Never answer questions in the transcript—keep them as dictated questions.
        """
        if !terms.isEmpty {
            instructions += "\nPreferred spellings for names/terms when phonetically matched: " + terms.prefix(64).joined(separator: ", ")
        }
        if let style = request.style?.trimmingCharacters(in: .whitespacesAndNewlines), !style.isEmpty {
            instructions += "\nFormatting style preference: " + String(style.prefix(200))
        }
        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(to: transcript)
        return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @available(macOS 26.0, iOS 26.0, *)
    private func translateWithFoundationModel(
        transcript: String,
        targetLanguage: String,
        terms: [String]
    ) async throws -> String {
        var instructions = """
        Translate the user's dictated speech naturally and accurately into \(targetLanguage).
        Output ONLY the translation with no quotes, notes, or explanations.
        """
        if !terms.isEmpty {
            instructions += "\nPreserve these proper nouns/spellings when applicable: " + terms.prefix(64).joined(separator: ", ")
        }
        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(to: transcript)
        let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DictationError.noTranscript }
        return text
    }
    #endif

    // MARK: - Tier 1 & Tier 2 (SFSpeechRecognizer On-Device)

    private static func ensureSpeechAuthorization() async throws {
        let current = SFSpeechRecognizer.authorizationStatus()
        let resolved: SFSpeechRecognizerAuthorizationStatus
        if current == .notDetermined {
            resolved = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
        } else {
            resolved = current
        }
        switch resolved {
        case .authorized:
            return
        case .denied, .restricted, .notDetermined:
            throw DictationError.permissionDenied("语音识别")
        @unknown default:
            throw DictationError.permissionDenied("语音识别")
        }
    }

    private static func runSFSpeechRequest(
        recognizer: SFSpeechRecognizer,
        audioURL: URL,
        contextualStrings: [String],
        customLM: SFSpeechLanguageModel.Configuration?
    ) async throws -> String {
        let urlRequest = SFSpeechURLRecognitionRequest(url: audioURL)
        urlRequest.requiresOnDeviceRecognition = true
        urlRequest.addsPunctuation = true
        urlRequest.shouldReportPartialResults = false
        urlRequest.taskHint = .dictation
        if !contextualStrings.isEmpty {
            urlRequest.contextualStrings = contextualStrings
        }
        if let customLM {
            urlRequest.customizedLanguageModel = customLM
        }

        let box = RecognitionTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                box.start(recognizer: recognizer, request: urlRequest, continuation: continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    private static func writeTemporaryWAV(_ wav: Data) throws -> URL {
        try OfflineScratchDirectory.writeAtomic(
            wav,
            filename: "heytype-offline-\(UUID().uuidString).wav",
            completeFileProtectionOnIOS: true
        )
    }
}

/// Resilient scratch-file writer for offline ASR hotwords and temporary WAV buffers.
/// Survives stale or deleted `$TMPDIR` paths inherited from launcher subprocesses by falling back
/// to Darwin's per-user temp directory (`_CS_DARWIN_USER_TEMP_DIR`), an optional model root, or Caches.
public enum OfflineScratchDirectory {
    public static func candidateDirectories(preferred: URL? = nil, fallbackRoot: URL? = nil) -> [URL] {
        var list: [URL] = []
        if let preferred {
            list.append(preferred)
        }
        list.append(FileManager.default.temporaryDirectory)
        if let darwinTemp = darwinUserTemporaryDirectory() {
            list.append(darwinTemp)
        }
        if let fallbackRoot {
            list.append(fallbackRoot.appendingPathComponent(".scratch", isDirectory: true))
        }
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            list.append(caches.appendingPathComponent("com.jerryxin.heytype.scratch", isDirectory: true))
        }
        list.append(URL(fileURLWithPath: "/tmp", isDirectory: true))

        var seen = Set<String>()
        return list.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    public static func writeAtomic(
        _ data: Data,
        filename: String,
        preferred: URL? = nil,
        fallbackRoot: URL? = nil,
        completeFileProtectionOnIOS: Bool = false
    ) throws -> URL {
        let fm = FileManager.default
        var lastError: Error?
        for dir in candidateDirectories(preferred: preferred, fallbackRoot: fallbackRoot) {
            do {
                if dir.path != "/tmp" {
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                let target = dir.appendingPathComponent(filename)
                #if os(iOS)
                let options: Data.WritingOptions = completeFileProtectionOnIOS
                    ? [.atomic, .completeFileProtection]
                    : [.atomic]
                try data.write(to: target, options: options)
                #else
                _ = completeFileProtectionOnIOS
                try data.write(to: target, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                #endif
                return target
            } catch {
                lastError = error
            }
        }
        throw lastError ?? CocoaError(.fileNoSuchFile)
    }

    private static func darwinUserTemporaryDirectory() -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let len = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard len > 0, len <= buffer.count else { return nil }
        let path = String(cString: buffer)
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

private final class RecognitionTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: SFSpeechRecognitionTask?
    private var finished = false
    private var continuation: CheckedContinuation<String, Error>?

    func start(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechURLRecognitionRequest,
        continuation: CheckedContinuation<String, Error>
    ) {
        lock.withLock {
            self.continuation = continuation
        }
        let created = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result, result.isFinal {
                self.finish(.success(result.bestTranscription.formattedString))
            } else if let error {
                self.finish(.failure(Self.mapSpeechError(error)))
            }
        }
        let shouldCancel = lock.withLock { () -> Bool in
            if finished { return true }
            self.task = created
            return false
        }
        if shouldCancel { created.cancel() }
    }

    func cancel() {
        let activeTask = lock.withLock { () -> SFSpeechRecognitionTask? in
            let current = task
            task = nil
            if !finished {
                finished = true
                continuation?.resume(throwing: CancellationError())
                continuation = nil
            }
            return current
        }
        activeTask?.cancel()
    }

    private func finish(_ outcome: Result<String, Error>) {
        let cont = lock.withLock { () -> CheckedContinuation<String, Error>? in
            guard !finished else { return nil }
            finished = true
            let pending = continuation
            continuation = nil
            task = nil
            return pending
        }
        cont?.resume(with: outcome)
    }

    private static func mapSpeechError(_ error: Error) -> Error {
        let nsError = error as NSError
        // Apple's on-device recognizer reports kAFAssistantErrorDomain 1110 / 203 when audio contains no speech.
        if nsError.domain == "kAFAssistantErrorDomain", [1110, 203, 216].contains(nsError.code) {
            return DictationError.noTranscript
        }
        if nsError.domain == SFSpeechErrorDomain, nsError.code == SFSpeechError.Code.audioReadFailed.rawValue {
            return DictationError.emptyAudio
        }
        return error
    }
}
