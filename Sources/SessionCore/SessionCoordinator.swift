import DictationContracts
import Foundation
import OSLog

/// The HeyType Cloud side of service resolution (Mac design 4.3). The BYOK side keeps using the
/// `providers` table and `keyForProvider`, exactly as before. `CloudSpeechProvider` is never part of
/// `providers` (that table is keyed by `ProviderID`).
public struct CloudSessionService: Sendable {
    public let provider: any SpeechProvider
    /// Whether an account session exists (checked synchronously before recording starts).
    public let isSignedIn: @MainActor @Sendable () -> Bool
    /// A valid access token, refreshed when needed. Prefetched while recording.
    public let token: @Sendable () async throws -> String
    /// The provider the server actually used for an entry, if it is a known `ProviderID`.
    public let providerForEntry: @MainActor @Sendable (UUID) -> ProviderID?

    public init(provider: any SpeechProvider, isSignedIn: @escaping @MainActor @Sendable () -> Bool,
                token: @escaping @Sendable () async throws -> String,
                providerForEntry: @escaping @MainActor @Sendable (UUID) -> ProviderID? = { _ in nil }) {
        self.provider = provider
        self.isSignedIn = isSignedIn
        self.token = token
        self.providerForEntry = providerForEntry
    }

    public var serviceTitle: String { "HeyType" }
}

/// The on-device offline speech side of service resolution (`Apple` native vs. `Zipformer` bilingual pack)
/// and automatic network fallback.
public struct OfflineSessionService: Sendable {
    public static let credential = "apple-on-device"

    public let provider: any SpeechProvider
    public let zipformerProvider: (any SpeechProvider)?
    public let isZipformerInstalled: @Sendable () -> Bool
    public let isOnline: @Sendable () -> Bool
    public let canProcessOffline: @Sendable (DictationMode) -> Bool
    public let canProcessZipformerOffline: @Sendable (DictationMode) -> Bool
    public let isFallbackEligible: @Sendable (Error) -> Bool

    public init(
        provider: any SpeechProvider,
        zipformerProvider: (any SpeechProvider)? = nil,
        isZipformerInstalled: @escaping @Sendable () -> Bool = { false },
        isOnline: @escaping @Sendable () -> Bool = { true },
        canProcessOffline: @escaping @Sendable (DictationMode) -> Bool = { $0 == .dictate || $0 == .verbatim },
        canProcessZipformerOffline: @escaping @Sendable (DictationMode) -> Bool = { $0 == .dictate || $0 == .verbatim },
        isFallbackEligible: @escaping @Sendable (Error) -> Bool = {
            guard let err = $0 as? DictationError else { return false }
            return err == .networkUnavailable || err == .requestTimedOut
        }
    ) {
        self.provider = provider
        self.zipformerProvider = zipformerProvider
        self.isZipformerInstalled = isZipformerInstalled
        self.isOnline = isOnline
        self.canProcessOffline = canProcessOffline
        self.canProcessZipformerOffline = canProcessZipformerOffline
        self.isFallbackEligible = isFallbackEligible
    }

    /// Resolves which offline engine runs `settings`:
    /// - Explicit `.offline` + `.zipformer`: requires a compatible mode and an installed Zipformer pack.
    /// - Automatic fallback + `.zipformer`: uses Zipformer when installed and mode-compatible, else seamlessly
    ///   degrades to Apple's built-in on-device recognizer so emergency offline dictation never breaks.
    public func resolveProvider(
        for settings: DictationSettings,
        isFallback: Bool
    ) throws -> (provider: any SpeechProvider, engine: OfflineEngine) {
        if settings.offlineEngine == .zipformer {
            if isFallback {
                if isZipformerInstalled(),
                   let zf = zipformerProvider,
                   canProcessZipformerOffline(settings.mode) {
                    return (zf, .zipformer)
                }
                guard canProcessOffline(settings.mode) else {
                    throw DictationError.offlineUnsupportedMode
                }
                return (provider, .apple)
            } else {
                guard canProcessZipformerOffline(settings.mode) else {
                    throw DictationError.offlineUnsupportedMode
                }
                guard isZipformerInstalled(), let zf = zipformerProvider else {
                    throw DictationError.offlineModelNotInstalled
                }
                return (zf, .zipformer)
            }
        }
        guard canProcessOffline(settings.mode) else {
            throw DictationError.offlineUnsupportedMode
        }
        return (provider, .apple)
    }

    public func canFallback(for settings: DictationSettings) -> Bool {
        (try? resolveProvider(for: settings, isFallback: true)) != nil
    }
}

/// One request's provider and credential (own key or HeyType access token).
public struct SessionCredential: Sendable {
    public let provider: any SpeechProvider
    public let credential: String
    public let route: ServiceRoute
    public let historyProvider: ProviderID

    public init(provider: any SpeechProvider, credential: String, route: ServiceRoute, historyProvider: ProviderID) {
        self.provider = provider
        self.credential = credential
        self.route = route
        self.historyProvider = historyProvider
    }
}

/// Resolves the service for history retries (same rules as live sessions).
public typealias ServiceResolver = @MainActor (DictationSettings) async throws -> SessionCredential

public enum ServiceResolution {
    /// BYOK: `providers[settings.provider]` + the saved key; cloud: the cloud provider + access token;
    /// offline (explicit or automatic reachability fallback): Apple on-device speech without network or API key.
    @MainActor public static func resolver(
        providers: [any SpeechProvider], keyForProvider: @escaping (ProviderID) throws -> String?,
        cloud: CloudSessionService?, offline: OfflineSessionService? = nil
    ) -> ServiceResolver {
        let table = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0) })
        return { settings in
            if settings.serviceRoute == .offline || (settings.offlineFallback && offline?.isOnline() == false) {
                guard let offline else { throw DictationError.unsupportedMode }
                let isFallback = settings.serviceRoute != .offline
                let resolved = try offline.resolveProvider(for: settings, isFallback: isFallback)
                return SessionCredential(provider: resolved.provider, credential: OfflineSessionService.credential,
                                         route: .offline, historyProvider: settings.provider)
            }
            if settings.serviceRoute == .cloud {
                guard let cloud, cloud.isSignedIn() else { throw DictationError.signInRequired }
                return SessionCredential(provider: cloud.provider, credential: try await cloud.token(),
                                         route: .cloud, historyProvider: settings.provider)
            }
            guard let provider = table[settings.provider] else { throw DictationError.unsupportedMode }
            guard let key = try keyForProvider(settings.provider), !key.isEmpty else { throw DictationError.invalidCredential }
            return SessionCredential(provider: provider, credential: key, route: .byok, historyProvider: settings.provider)
        }
    }
}

@MainActor public final class SessionCoordinator {
    private struct Session {
        let id = UUID()
        let startedAt = Date()
        var entryID: UUID { anchor?.id ?? id }
        var selectedText: String? {
            guard settings.mode == .rewrite || (settings.mode == .ask && settings.useSelectionForAsk)
            else { return nil }
            return anchor?.selectedText
        }
        let settings: DictationSettings
        let anchor: FocusAnchor?
        var authorizedKey: String?
        /// HeyType Cloud: the access token fetched while recording (never blocks the start).
        var cloudToken: Task<String, Error>?
        var usesOffline = false
        var audio: AudioRecording?
    }

    private let recorder: any AudioRecorder
    private let target: any TextTargeting
    private let providers: [ProviderID: any SpeechProvider]
    private let keyForProvider: (ProviderID) throws -> String?
    private let cloud: CloudSessionService?
    private let offline: OfflineSessionService?
    private let maximumDuration: TimeInterval
    private let accessibilityAllowed: () -> Bool
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "session")
    private var session: Session?
    private var starting = false
    private var recordingStart: TimeInterval?
    public var countdown: Int? {
        guard snapshot.phase == .recording, let recordingStart else { return nil }
        let elapsed = ProcessInfo.processInfo.systemUptime - recordingStart
        return Self.countdown(elapsed: elapsed, limit: maximumDuration)
    }

    public static func countdown(elapsed: TimeInterval, limit: TimeInterval = SpeechAudio.maximumDuration) -> Int? {
        let left = limit - elapsed
        return left > 0 && left <= 30 ? Int(ceil(left)) : nil
    }
    private var task: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    public private(set) var snapshot = SessionSnapshot() {
        didSet { onChange?(snapshot) }
    }
    public var onChange: ((SessionSnapshot) -> Void)?
    public var onArchive: ((HistoryEvent) -> Void)?
    public var onResult: ((HistoryEntry) -> Void)?
    /// Every request failure (cloud errors such as consent or upgrade prompts are handled by the app).
    public var onFailure: ((Error) -> Void)?
    private var language: InterfaceLanguage = .chinese

    public init(
        recorder: any AudioRecorder,
        target: any TextTargeting,
        providers: [any SpeechProvider],
        maximumDuration: TimeInterval = SpeechAudio.maximumDuration,
        accessibilityAllowed: @escaping () -> Bool = { true },
        cloud: CloudSessionService? = nil,
        offline: OfflineSessionService? = nil,
        keyForProvider: @escaping (ProviderID) throws -> String?
    ) {
        self.cloud = cloud
        self.offline = offline
        self.recorder = recorder
        self.target = target
        self.providers = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0) })
        self.maximumDuration = min(maximumDuration, SpeechAudio.maximumDuration)
        self.accessibilityAllowed = accessibilityAllowed
        self.keyForProvider = keyForProvider
    }

    public func toggle(settings: DictationSettings) {
        switch snapshot.phase {
        case .recording: stop()
        case .processing, .delivering: return
        case .idle, .preview, .failed: start(settings: settings)
        }
    }

    public func cancel() {
        if snapshot.phase == .delivering { return }
        if let id = session?.id { logger.notice("cancel session=\(id.uuidString, privacy: .public)") }
        if snapshot.phase == .processing, let session {
            archive(.abandon(session.entryID), session)
        }
        clearSession()
        snapshot = SessionSnapshot()
    }

    /// A history retry may take over a failed HUD session, never an active upload.
    public func prepareHistoryRetry(for id: UUID) -> Bool {
        guard session?.entryID == id else { return true }
        if snapshot.phase == .failed { cancel(); return true }
        return snapshot.phase != .processing && snapshot.phase != .delivering
    }

    public func retry() {
        guard snapshot.phase == .failed, snapshot.canRetry,
              let session, let audio = session.audio else { return }
        logger.notice("retry session=\(session.id.uuidString, privacy: .public)")
        process(session, audio: audio)
    }

    public func confirmReplacement() {
        guard snapshot.phase == .preview, snapshot.canReplace, let session,
              let anchor = session.anchor, let result = snapshot.result else { return }
        snapshot = SessionSnapshot(phase: .delivering, message: language.text("正在校验选区…", "Checking selection…"), result: result)
        task = Task { [weak self] in
            guard let self else { return }
            let delivery = await target.deliver(result, to: anchor, replaceSelection: true)
            guard self.session?.id == session.id else { return }
            finishDelivery(delivery, text: result, replacing: true)
        }
    }

    public func invalidatePreparedCredential(for provider: ProviderID) {
        if session?.settings.provider == provider { session?.authorizedKey = nil }
    }

    private func start(settings: DictationSettings) {
        guard !starting else { return }
        starting = true
        defer { starting = false }
        clearSession()
        language = settings.interfaceLanguage
        if settings.mode == .rewrite, !accessibilityAllowed() {
            logger.notice("start blocked: rewrite requires Accessibility")
            snapshot = SessionSnapshot(
                phase: .failed,
                message: language.text("改写选区需要辅助功能权限。", "Selection rewriting requires Accessibility access."),
                needsAccessibility: true
            )
            return
        }

        // Preserve the editor at the moment of activation, before credential lookup.
        let includesSelection = settings.mode == .rewrite || (settings.mode == .ask && settings.useSelectionForAsk)
        let anchor = target.capture(includeSelection: includesSelection)
        let pending = Session(settings: settings, anchor: anchor)
        session = pending
        let id = pending.id.uuidString
        let anchorID = anchor?.id.uuidString ?? "-"
        logger.notice("start session=\(id, privacy: .public) focus=\(anchorID, privacy: .public) provider=\(settings.provider.rawValue, privacy: .public) mode=\(settings.mode.rawValue, privacy: .public) editable=\(anchor?.isEditable == true, privacy: .public) protected=\(anchor?.isProtected == true, privacy: .public)")

        if anchor?.isProtected == true {
            releaseAnchor()
            snapshot = SessionSnapshot(phase: .failed, message: language.text("当前输入框处于受保护状态。", "The current field is protected."))
            return
        }
        if settings.mode == .rewrite, anchor?.selectedText?.isEmpty != false {
            logger.notice("start blocked: no readable selection session=\(id, privacy: .public)")
            releaseAnchor()
            snapshot = SessionSnapshot(phase: .failed, message: language.text("请先选中一段可以读取的文字（最多 4,000 字符）。", "Select up to 4,000 readable characters first."))
            return
        }

        do {
            let wantsOffline = settings.serviceRoute == .offline
                || (settings.offlineFallback && offline?.isOnline() == false)
            var activeOfflineEngine: OfflineEngine?
            if wantsOffline {
                guard let offline else {
                    releaseAnchor()
                    snapshot = SessionSnapshot(phase: .failed, message: DictationError.unsupportedMode.description(in: language))
                    return
                }
                do {
                    let resolved = try offline.resolveProvider(for: settings, isFallback: settings.serviceRoute != .offline)
                    activeOfflineEngine = resolved.engine
                } catch let err as DictationError {
                    logger.notice("start blocked: offline preflight failed session=\(id, privacy: .public) mode=\(settings.mode.rawValue, privacy: .public)")
                    releaseAnchor()
                    snapshot = SessionSnapshot(phase: .failed, message: err.description(in: language), isOffline: true)
                    return
                }
                session?.usesOffline = true
            } else if settings.serviceRoute == .cloud {
                guard let cloud, cloud.isSignedIn() else {
                    logger.notice("start blocked: cloud route without session session=\(id, privacy: .public)")
                    releaseAnchor()
                    snapshot = SessionSnapshot(phase: .failed, message: DictationError.signInRequired.description(in: language))
                    return
                }
                // Fetch (or refresh) the access token while recording; never delay the start.
                let fetch = cloud.token
                session?.cloudToken = Task { try await fetch() }
            } else {
                let started = ProcessInfo.processInfo.systemUptime
                let key = try keyForProvider(settings.provider)
                guard session?.id == pending.id else { return }
                let delay = Int((ProcessInfo.processInfo.systemUptime - started) * 1_000)
                logger.notice("credential resolved session=\(id, privacy: .public) present=\(key?.isEmpty == false, privacy: .public) duration_ms=\(delay, privacy: .public)")
                guard let key, !key.isEmpty else {
                    releaseAnchor()
                    snapshot = SessionSnapshot(phase: .failed, message: language.text("请先在设置中保存 \(settings.provider.title) API Key。", "Save your \(settings.provider.title) API key in Settings first."))
                    return
                }
                session?.authorizedKey = key
            }
            try recorder.start()
            recordingStart = ProcessInfo.processInfo.systemUptime
            logger.notice("recording session=\(id, privacy: .public) offline=\(wantsOffline, privacy: .public)")
            snapshot = SessionSnapshot(
                phase: .recording,
                message: "\(settings.mode.title(in: language)) · \(serviceTitle(settings, offline: wantsOffline, engine: activeOfflineEngine))",
                isOffline: wantsOffline
            )
            startTimer(for: maximumDuration) { coordinator in
                guard coordinator.session?.id == pending.id else { return }
                coordinator.stop(reason: "limit")
            }
        } catch {
            guard session?.id == pending.id else { return }
            let prepared = self.session?.authorizedKey != nil || self.session?.cloudToken != nil || self.session?.usesOffline == true
            if let snapshotSession = self.session, prepared { beginHistory(snapshotSession, audio: nil, failure: error as? DictationError) }
            logger.error("start failed session=\(id, privacy: .public) credential_prepared=\(prepared, privacy: .public) code=\((error as NSError).code, privacy: .public)")
            clearSession()
            snapshot = SessionSnapshot(phase: .failed, message: (error as? DictationError)?.description(in: language) ?? error.localizedDescription)
        }
    }

    private func archive(_ event: HistoryEvent, _ session: Session) {
        if session.settings.historyRetention != .disabled { onArchive?(event) }
    }

    private func beginHistory(_ session: Session, audio: AudioRecording?, failure: DictationError? = nil) {
        let settings = session.settings
        let entry = HistoryEntry(id: session.entryID, date: session.startedAt, mode: settings.mode,
            provider: settings.provider, appName: session.anchor?.appName, text: "",
            audioDuration: audio?.duration ?? 0, status: .processing, hasAudio: audio != nil,
            requiresSelection: settings.mode == .rewrite || (settings.mode == .ask && session.selectedText != nil))
        archive(.begin(entry, audio?.wav), session)
        if audio == nil || audio?.hasSpeech == false {
            var attempt = HistoryAttempt(provider: settings.provider, mode: settings.mode,
                language: settings.languageHint, target: settings.targetLanguage,
                error: audio == nil ? (failure ?? .recordingFailed).description(in: language) : nil,
                status: audio == nil ? .failed : .silent)
            if session.usesOffline || settings.serviceRoute == .offline { attempt.route = .offline }
            else if settings.serviceRoute == .cloud { attempt.route = .cloud }
            archive(.complete(entry.id, attempt), session)
        }
    }

    public func interruptRecording() {
        stop(reason: "interrupted")
    }

    private func stop(reason: String = "manual") {
        guard snapshot.phase == .recording, let current = session else { return }
        timer?.cancel()
        recordingStart = nil
        do {
            let convert = try recorder.detachRecording()
            if recorder.processesOffMain {
                snapshot = SessionSnapshot(phase: .processing, message: language.text("正在检查录音…", "Checking recording…"))
                task = Task { [weak self] in
                    let result = await Task.detached(priority: .userInitiated) { Result { try convert() } }.value
                    guard !Task.isCancelled else { return }
                    self?.finishCapture(result, sessionID: current.id, reason: reason)
                }
            } else {
                finishCapture(Result { try convert() }, sessionID: current.id, reason: reason)
            }
        } catch {
            finishCapture(.failure(error), sessionID: current.id, reason: reason)
        }
    }

    private func finishCapture(_ result: Result<AudioRecording, Error>, sessionID: UUID, reason: String) {
        guard var session, session.id == sessionID else { return }
        do {
            let audio = try result.get()
            logger.notice("recording stopped session=\(session.id.uuidString, privacy: .public) reason=\(reason, privacy: .public) duration_seconds=\(audio.duration, privacy: .public) has_speech=\(audio.hasSpeech, privacy: .public)")
            guard !audio.wav.isEmpty else { throw DictationError.emptyAudio }
            beginHistory(session, audio: audio)
            guard audio.hasSpeech else {
                clearSession()
                snapshot = SessionSnapshot()
                return
            }
            session.audio = audio
            self.session = session
            if reason == "interrupted" {
                let message = language.text("录音已中断。可重试识别已录部分。", "Recording interrupted. Retry to process the captured audio.")
                var attempt = HistoryAttempt(provider: session.settings.provider,
                    mode: session.settings.mode, language: session.settings.languageHint, target: session.settings.targetLanguage,
                    error: message, status: .failed)
                if session.usesOffline || session.settings.serviceRoute == .offline { attempt.route = .offline }
                else if session.settings.serviceRoute == .cloud { attempt.route = .cloud }
                archive(.complete(session.entryID, attempt), session)
                snapshot = SessionSnapshot(phase: .failed, message: message, canRetry: true)
                startTimer(for: 120) {
                    $0.releaseAnchor()
                    $0.snapshot.canRetry = false
                }
                return
            }
            process(session, audio: audio)
        } catch {
            let failure = (error as? DictationError) == .audioUnavailable ? DictationError.audioUnavailable : .recordingFailed
            beginHistory(session, audio: nil, failure: failure)
            logger.error("stop failed session=\(session.id.uuidString, privacy: .public) code=\((error as NSError).code, privacy: .public)")
            clearSession()
            snapshot = SessionSnapshot(phase: .failed, message: failure.description(in: language))
        }
    }

    private func process(_ session: Session, audio: AudioRecording) {
        timer?.cancel()
        let settings = session.settings
        let sessionID = session.id
        let id = sessionID.uuidString
        let usesOffline = session.usesOffline || settings.serviceRoute == .offline
            || (settings.offlineFallback && offline?.isOnline() == false && offline?.canFallback(for: settings) == true)
        let usesCloud = !usesOffline && settings.serviceRoute == .cloud
        var resolvedOfflineEngine: OfflineEngine?
        let resolved: (any SpeechProvider)?
        if usesOffline {
            if let offline {
                do {
                    let pair = try offline.resolveProvider(for: settings, isFallback: settings.serviceRoute != .offline)
                    resolved = pair.provider
                    resolvedOfflineEngine = pair.engine
                } catch let failure as DictationError {
                    var attempt = HistoryAttempt(provider: settings.provider, mode: settings.mode,
                        error: failure.description(in: language), status: .failed)
                    attempt.route = .offline
                    archive(.complete(session.entryID, attempt), session)
                    recoverableFailure(failure)
                    return
                } catch {
                    resolved = nil
                }
            } else {
                resolved = nil
            }
        } else {
            resolved = usesCloud ? cloud?.provider : providers[settings.provider]
        }
        guard let provider = resolved else {
            let failure: DictationError = usesCloud ? .signInRequired : .unsupportedMode
            var attempt = HistoryAttempt(provider: settings.provider, mode: settings.mode,
                error: failure.description(in: language), status: .failed)
            if usesOffline { attempt.route = .offline }
            else if usesCloud { attempt.route = .cloud }
            archive(.complete(session.entryID, attempt), session)
            recoverableFailure(failure)
            return
        }
        let initialRoute: ServiceRoute? = usesOffline ? .offline : (usesCloud ? .cloud : nil)
        let style = settings.style.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = ProviderRequest(
            audio: audio, mode: settings.mode, vocabulary: settings.vocabulary,
            targetLanguage: settings.targetLanguage, selectedText: session.selectedText,
            style: style.isEmpty ? nil : style,
            languageHint: settings.languageHint, writingVariant: settings.writingVariant,
            googleModel: settings.googleModel, googleAskModel: settings.googleAskModel,
            googleTranslationModel: settings.googleTranslationModel, googleRewriteModel: settings.googleRewriteModel,
            googlePolishModel: settings.googlePolishModel,
            qwenModel: settings.qwenModel, qwenAskModel: settings.qwenAskModel,
            qwenTranslationModel: settings.qwenTranslationModel, qwenRewriteModel: settings.qwenRewriteModel,
            qwenEndpoint: settings.qwenEndpoint,
            entryID: session.entryID
        )
        let title = serviceTitle(settings, offline: usesOffline, engine: resolvedOfflineEngine)
        snapshot = SessionSnapshot(
            phase: .processing,
            message: language.text("\(title) 正在处理…", "\(title) is processing…"),
            isOffline: usesOffline
        )
        task = Task { [weak self] in
            guard let self, !Task.isCancelled, let current = self.session, current.id == sessionID else { return }
            var effectiveRoute = initialRoute
            do {
                // Take the prepared key at dispatch time so a queued request
                // still honors a credential change. A retry reads it fresh.
                self.session?.authorizedKey = nil
                let text: String
                do {
                    let key: String
                    if usesOffline {
                        key = OfflineSessionService.credential
                    } else if usesCloud {
                        // A retry finds no prefetched token and asks for a fresh one.
                        let pending = current.cloudToken
                        self.session?.cloudToken = nil
                        guard let cloud else { throw DictationError.signInRequired }
                        if let pending { key = try await pending.value } else { key = try await cloud.token() }
                    } else {
                        guard let saved = try current.authorizedKey ?? keyForProvider(settings.provider), !saved.isEmpty else {
                            throw DictationError.invalidCredential
                        }
                        key = saved
                    }
                    guard !Task.isCancelled, self.session?.id == sessionID else { return }
                    let started = ProcessInfo.processInfo.systemUptime
                    let logProvider = usesOffline
                        ? (resolvedOfflineEngine == .zipformer ? "zipformer-offline" : "apple-offline")
                        : settings.provider.rawValue
                    logger.notice("request started session=\(id, privacy: .public) provider=\(logProvider, privacy: .public) vocabulary_count=\(request.vocabulary.count, privacy: .public)")
                    text = try await provider.process(request, apiKey: key)
                    let duration = Int((ProcessInfo.processInfo.systemUptime - started) * 1_000)
                    logger.notice("request completed session=\(id, privacy: .public) duration_ms=\(duration, privacy: .public)")
                } catch {
                    if !usesOffline,
                       !Task.isCancelled,
                       self.session?.id == sessionID,
                       settings.offlineFallback,
                       let offline = self.offline,
                       offline.isFallbackEligible(error),
                       let fallbackPair = try? offline.resolveProvider(for: settings, isFallback: true) {
                        effectiveRoute = .offline
                        self.session?.usesOffline = true
                        let fallbackTitle = self.serviceTitle(settings, offline: true, engine: fallbackPair.engine)
                        logger.notice("network unreachable; falling back to \(fallbackPair.engine.rawValue, privacy: .public) offline speech session=\(id, privacy: .public)")
                        self.snapshot = SessionSnapshot(
                            phase: .processing,
                            message: language.text("网络不可用，改用 \(fallbackTitle)…", "Offline — switching to \(fallbackTitle)…"),
                            isOffline: true
                        )
                        let fallbackStart = ProcessInfo.processInfo.systemUptime
                        text = try await fallbackPair.provider.process(request, apiKey: OfflineSessionService.credential)
                        let duration = Int((ProcessInfo.processInfo.systemUptime - fallbackStart) * 1_000)
                        logger.notice("offline fallback completed session=\(id, privacy: .public) duration_ms=\(duration, privacy: .public)")
                    } else {
                        throw error
                    }
                }
                guard !Task.isCancelled, self.session?.id == sessionID else { return }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw DictationError.noTranscript }
                let historyProvider = effectiveRoute == .cloud ? (cloud?.providerForEntry(current.entryID) ?? settings.provider) : settings.provider
                let attempt = HistoryPipeline.attempt(request, provider: historyProvider, text: trimmed, language: language, route: effectiveRoute)
                logger.notice("result model=\(attempt.models.first ?? "-", privacy: .public) terms=\(attempt.vocabularySent ?? 0)/\(request.vocabulary.count) filter=\(attempt.vocabularyNote ?? "-", privacy: .public)")
                self.session?.audio = nil
                archive(.complete(current.entryID, attempt), current)
                onResult?(HistoryEntry(
                    id: sessionID, mode: settings.mode, provider: settings.provider,
                    appName: current.anchor?.appName, text: trimmed, audioDuration: audio.duration
                ))
                await deliver(trimmed, from: current)
            } catch {
                guard !Task.isCancelled, self.session?.id == sessionID else { return }
                archive(.complete(current.entryID, HistoryPipeline.attempt(request, provider: settings.provider,
                    error: error, language: language, route: effectiveRoute)), current)
                recoverableFailure(error)
            }
        }
    }

    private func deliver(_ text: String, from session: Session) async {
        let settings = session.settings
        if settings.mode == .rewrite {
            logger.notice("preview session=\(session.id.uuidString, privacy: .public) reason=selection_review")
            snapshot = SessionSnapshot(
                phase: .preview, message: language.text("校对后替换原选区", "Review before replacing the selection"),
                result: text, sourceText: session.anchor?.selectedText,
                canReplace: session.anchor?.isEditable == true
            )
            return
        }
        guard settings.autoPaste, settings.mode != .ask else {
            logger.notice("preview session=\(session.id.uuidString, privacy: .public) reason=auto_writeback_disabled")
            releaseAnchor()
            snapshot = SessionSnapshot(phase: .preview, message: language.text("成稿已就绪", "Result ready"), result: text)
            return
        }
        guard let anchor = session.anchor, anchor.isEditable else {
            archive(.delivery(session.entryID, "previewRequired"), session)
            logger.notice("preview session=\(session.id.uuidString, privacy: .public) reason=no_editable_field")
            releaseAnchor()
            let needsAccessibility = !accessibilityAllowed()
            let message = needsAccessibility
                ? language.text("已生成文字。开启辅助功能后，下次可自动写入。", "Result ready. Grant Accessibility access to insert future results.")
                : language.text("未能确认原输入框的位置。转写已保留，可以复制。", "The original input location could not be verified. The transcript is ready to copy.")
            snapshot = SessionSnapshot(
                phase: .preview, message: message, result: text, needsAccessibility: needsAccessibility
            )
            return
        }
        snapshot = SessionSnapshot(phase: .delivering, message: language.text("正在校验输入位置…", "Checking the input location…"), result: text)
        let result = await target.deliver(text, to: anchor, replaceSelection: false)
        guard self.session?.id == session.id else { return }
        finishDelivery(result, text: text, replacing: false)
    }

    private func finishDelivery(_ delivery: DeliveryResult, text: String, replacing: Bool) {
        if let id = session?.id {
            logger.notice("writeback session=\(id.uuidString, privacy: .public) result=\(String(describing: delivery), privacy: .public) replacing=\(replacing, privacy: .public)")
        }
        if let session { archive(.delivery(session.entryID, String(describing: delivery)), session) }
        releaseAnchor()
        switch delivery {
        case .inserted:
            snapshot = SessionSnapshot(message: replacing ? language.text("已替换原选区", "Selection replaced") : language.text("已粘贴", "Pasted"), result: text)
        case .pasteRequested:
            var receipt = SessionSnapshot(message: language.text("已发出粘贴指令", "Paste requested"), result: text)
            receipt.needsResultRecovery = true
            snapshot = receipt
        case .previewRequired:
            let needsAccessibility = !accessibilityAllowed()
            let message = needsAccessibility
                ? language.text("辅助功能权限已关闭，请复制成稿。", "Accessibility access is off. Copy the result to insert it.")
                : language.text("目标已变化或无法安全写入，请手动复制。", "The target changed or could not be safely edited. Copy the result to insert it.")
            snapshot = SessionSnapshot(
                phase: .preview, message: message, result: text, needsAccessibility: needsAccessibility
            )
        case .unknown:
            snapshot = SessionSnapshot(phase: .preview, message: language.text("粘贴结果未确认，请先检查目标字段。", "Paste could not be confirmed. Check the target field."), result: text)
        }
    }

    private func serviceTitle(_ settings: DictationSettings, offline: Bool = false, engine: OfflineEngine? = nil) -> String {
        if offline || settings.serviceRoute == .offline {
            let chosen = engine ?? settings.offlineEngine
            return chosen == .zipformer
                ? language.text("Zipformer 本机离线", "Zipformer Offline")
                : language.text("Apple 本机离线", "Apple On-Device")
        }
        return settings.serviceRoute == .cloud ? language.text("HeyType 云端", "HeyType Cloud") : settings.provider.title
    }

    private func recoverableFailure(_ error: Error) {
        onFailure?(error)
        let id = session?.id.uuidString ?? "-"
        if let error = error as? DictationError, error == .emptyAudio || error == .noTranscript {
            logger.notice("request ended without transcript session=\(id, privacy: .public)")
            clearSession()
            snapshot = SessionSnapshot()
            return
        }
        let errorCode = (error as NSError).code
        if case .providerUnavailable(let status) = error as? DictationError {
            logger.error("request failed session=\(id, privacy: .public) http_status=\(status, privacy: .public)")
        } else {
            logger.error("request failed session=\(id, privacy: .public) code=\(errorCode, privacy: .public) retryable=\(self.session?.audio != nil, privacy: .public)")
        }
        snapshot = SessionSnapshot(phase: .failed, message: (error as? DictationError)?.description(in: language) ?? error.localizedDescription, canRetry: session?.audio != nil)
        startTimer(for: 120) {
            $0.releaseAnchor()
            $0.snapshot.canRetry = false
        }
    }

    private func startTimer(for seconds: TimeInterval, operation: @escaping @MainActor (SessionCoordinator) -> Void) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            if let self, !Task.isCancelled { operation(self) }
        }
    }

    private func releaseAnchor() {
        if let anchor = session?.anchor { target.discard(anchor) }
        session = nil
    }

    private func clearSession() {
        session?.cloudToken?.cancel()
        task?.cancel()
        timer?.cancel()
        task = nil
        timer = nil
        recordingStart = nil
        recorder.cancel()
        releaseAnchor()
    }
}
