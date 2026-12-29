import DictationContracts
import Foundation
import OSLog

/// The HeyType Cloud side of service resolution (Mac design 4.3). The BYOK side keeps using the
/// `providers` table and `keyForProvider`, exactly as before. `CloudSpeechProvider` is never part of
/// `providers` (that table is keyed by `ProviderID`).
public struct CloudSessionService: Sendable {
    public let provider: any SpeechProvider
    public let realtimeProvider: (any RealtimeSpeechProvider)?
    /// Whether an account session exists (checked synchronously before recording starts).
    public let isSignedIn: @MainActor @Sendable () -> Bool
    /// A valid access token, refreshed when needed. Prefetched while recording.
    public let token: @Sendable () async throws -> String
    /// The provider the server actually used for an entry, if it is a known `ProviderID`.
    public let providerForEntry: @MainActor @Sendable (UUID) -> ProviderID?

    public init(
        provider: any SpeechProvider,
        realtimeProvider: (any RealtimeSpeechProvider)? = nil,
        isSignedIn: @escaping @MainActor @Sendable () -> Bool,
        token: @escaping @Sendable () async throws -> String,
        providerForEntry: @escaping @MainActor @Sendable (UUID) -> ProviderID? = { _ in nil }
    ) {
        self.provider = provider
        self.realtimeProvider = realtimeProvider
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
    public let realtimeProvider: (any RealtimeSpeechProvider)?
    public let zipformerRealtimeProvider: (any RealtimeSpeechProvider)?
    public let isZipformerInstalled: @Sendable () -> Bool
    public let isOnline: @Sendable () -> Bool
    public let canProcessOffline: @Sendable (DictationMode) -> Bool
    public let canProcessZipformerOffline: @Sendable (DictationMode) -> Bool
    public let isFallbackEligible: @Sendable (Error) -> Bool

    public init(
        provider: any SpeechProvider,
        zipformerProvider: (any SpeechProvider)? = nil,
        realtimeProvider: (any RealtimeSpeechProvider)? = nil,
        zipformerRealtimeProvider: (any RealtimeSpeechProvider)? = nil,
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
        self.realtimeProvider = realtimeProvider
        self.zipformerRealtimeProvider = zipformerRealtimeProvider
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

    public func resolveRealtimeProvider(for engine: OfflineEngine) -> (any RealtimeSpeechProvider)? {
        engine == .zipformer ? zipformerRealtimeProvider : realtimeProvider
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
    /// offline (explicit, pureOfflineMode lock, or automatic reachability fallback): on-device speech without network or API key.
    @MainActor public static func resolver(
        providers: [any SpeechProvider], keyForProvider: @escaping (ProviderID) throws -> String?,
        cloud: CloudSessionService?, offline: OfflineSessionService? = nil
    ) -> ServiceResolver {
        let table = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0) })
        return { rawSettings in
            let isPureOffline = rawSettings.pureOfflineMode
            let settings = rawSettings.resolvedForSession()
            if isPureOffline, settings.mode != .dictate, settings.mode != .verbatim {
                throw DictationError.offlineUnsupportedMode
            }
            if settings.serviceRoute == .offline || (settings.offlineFallback && offline?.isOnline() == false) {
                guard let offline else { throw DictationError.unsupportedMode }
                let isFallback = !isPureOffline && rawSettings.serviceRoute != .offline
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

/// Buffers 100 ms PCM frames while the realtime WebSocket/session opens in the background so recording
/// starts with zero latency and zero lost early syllables.
private actor LiveRealtimeBridge {
    private var backlog: [Data] = []
    private var backlogBytes = 0
    private var session: (any RealtimeSpeechSession)?
    private var openFailure: Error?
    private var cancelled = false

    func enqueue(_ chunk: Data) async {
        guard !cancelled, openFailure == nil, !chunk.isEmpty else { return }
        if let session {
            do {
                try await session.send(chunk)
            } catch {
                openFailure = error
            }
            return
        }
        while !backlog.isEmpty && backlogBytes + chunk.count > RealtimeAudio.maximumBacklogBytes {
            let dropped = backlog.removeFirst()
            backlogBytes -= dropped.count
        }
        if chunk.count <= RealtimeAudio.maximumBacklogBytes {
            backlog.append(chunk)
            backlogBytes += chunk.count
        }
    }

    func attach(_ opened: any RealtimeSpeechSession) async {
        if cancelled {
            await opened.cancel()
            return
        }
        session = opened
        let queued = backlog
        backlog.removeAll()
        backlogBytes = 0
        for chunk in queued {
            do {
                try await opened.send(chunk)
            } catch {
                openFailure = error
                break
            }
        }
    }

    func failOpen(_ error: Error) {
        openFailure = error
        backlog.removeAll()
        backlogBytes = 0
    }

    func finish() async throws -> RealtimeResult {
        if let openFailure { throw openFailure }
        guard let session else { throw RealtimeFailure.batch("session_unavailable") }
        return try await session.finish()
    }

    func cancel() async {
        cancelled = true
        backlog.removeAll()
        backlogBytes = 0
        if let session {
            await session.cancel()
        }
    }
}

@MainActor public final class SessionCoordinator {
    private enum RewriteTargetKind: Sendable {
        case explicitSelection
        case implicitSpan
        case lastUtterancePreview
    }

    private final class ActiveRealtimeState {
        let bridge = LiveRealtimeBridge()
        let request: RealtimeRequest
        let route: ServiceRoute?
        let offlineEngine: OfflineEngine?
        let pcmContinuation: AsyncStream<Data>.Continuation
        var pcmFeedTask: Task<Void, Never>?
        var openTask: Task<Void, Never>?
        var updatesTask: Task<Void, Never>?
        var directFieldStreaming: Bool

        init(
            request: RealtimeRequest,
            route: ServiceRoute?,
            offlineEngine: OfflineEngine?,
            directFieldStreaming: Bool
        ) {
            self.request = request
            self.route = route
            self.offlineEngine = offlineEngine
            self.directFieldStreaming = directFieldStreaming
            let (stream, continuation) = AsyncStream<Data>.makeStream()
            self.pcmContinuation = continuation
            let bridge = self.bridge
            self.pcmFeedTask = Task {
                for await chunk in stream {
                    await bridge.enqueue(chunk)
                }
            }
        }
    }

    private struct Session {
        let id = UUID()
        let startedAt = Date()
        var entryID: UUID { anchor?.id ?? id }
        var selectedText: String? {
            if let implicitSourceText { return implicitSourceText }
            guard settings.mode == .rewrite || (settings.mode == .ask && settings.useSelectionForAsk)
            else { return nil }
            return anchor?.selectedText
        }
        let settings: DictationSettings
        let pureOfflineLocked: Bool
        let anchor: FocusAnchor?
        let context: DictationContext
        var rewriteTargetKind: RewriteTargetKind = .explicitSelection
        var implicitSourceText: String?
        var authorizedKey: String?
        /// HeyType Cloud: the access token fetched while recording (never blocks the start).
        var cloudToken: Task<String, Error>?
        var usesOffline = false
        var detectedWhisper = false
        var audio: AudioRecording?
        var realtime: ActiveRealtimeState?
    }

    private let recorder: any AudioRecorder
    private let target: any TextTargeting
    private let providers: [ProviderID: any SpeechProvider]
    private let realtimeProviders: [ProviderID: any RealtimeSpeechProvider]
    private let keyForProvider: (ProviderID) throws -> String?
    private let cloud: CloudSessionService?
    private let offline: OfflineSessionService?
    private let maximumDuration: TimeInterval
    private let accessibilityAllowed: () -> Bool
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "session")
    private var session: Session?
    private var starting = false
    private var recordingStart: TimeInterval?
    private var recentUtterances = RecentUtteranceCache()
    private var lastUtteranceForRewrite: (text: String, at: Date, bundleID: String?)?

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
        realtimeProviders: [ProviderID: any RealtimeSpeechProvider] = [:],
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
        self.realtimeProviders = realtimeProviders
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

    public func startHold(mode: DictationMode? = nil, settings: DictationSettings) {
        switch snapshot.phase {
        case .idle, .preview, .failed:
            var next = settings
            if let mode { next.mode = mode }
            start(settings: next)
        case .recording, .processing, .delivering:
            return
        }
    }

    public func stopHold() {
        guard snapshot.phase == .recording else { return }
        stop(reason: "hold")
    }

    /// Updates the live whisper state indicator while recording.
    public func syncLiveRecorderState() {
        guard snapshot.phase == .recording else { return }
        if recorder.hasDetectedWhisper {
            session?.detectedWhisper = true
        }
        let whispering = recorder.isWhispering
        if snapshot.isWhispering != whispering {
            snapshot.isWhispering = whispering
        }
    }

    public func cancel() {
        if snapshot.phase == .delivering { return }
        if let id = session?.id { logger.notice("cancel session=\(id.uuidString, privacy: .public)") }
        if snapshot.phase == .processing, let session {
            archive(.abandon(session.entryID), session)
        }
        clearSession(removingStreamedDraft: true)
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
        snapshot = SessionSnapshot(
            phase: .delivering,
            message: language.text("正在校验选区…", "Checking selection…"),
            result: result,
            isOffline: session.usesOffline,
            isPureOfflineLocked: session.pureOfflineLocked
        )
        let isImplicit = session.rewriteTargetKind == .implicitSpan
        task = Task { [weak self] in
            guard let self else { return }
            let delivery = isImplicit
                ? await target.deliverImplicitRewrite(result, to: anchor)
                : await target.deliver(result, to: anchor, replaceSelection: true)
            guard self.session?.id == session.id else { return }
            finishDelivery(delivery, text: result, replacing: true)
        }
    }

    public func invalidatePreparedCredential(for provider: ProviderID) {
        if session?.settings.provider == provider { session?.authorizedKey = nil }
    }

    private func buildContext(for anchor: FocusAnchor?, now: Date = Date()) -> DictationContext {
        let category = HostAppCategory.classify(bundleID: anchor?.bundleIdentifier)
        let recent = recentUtterances.text(for: anchor?.bundleIdentifier, at: now)
        return ContextPolicy.context(preceding: anchor?.precedingText, recent: recent, category: category)
    }

    private func recordCompletedUtterance(_ text: String, from session: Session, now: Date = Date()) {
        guard !text.isEmpty else { return }
        recentUtterances.store(text, for: session.anchor?.bundleIdentifier, at: now)
        if session.settings.mode == .dictate || session.settings.mode == .verbatim {
            lastUtteranceForRewrite = (text: text, at: now, bundleID: session.anchor?.bundleIdentifier)
        }
    }

    private func makeProviderRequest(
        for session: Session,
        audio: AudioRecording,
        idempotencyKey: String? = nil
    ) -> ProviderRequest {
        let settings = session.settings
        let style = settings.style.trimmingCharacters(in: .whitespacesAndNewlines)
        let whisper = session.detectedWhisper || recorder.hasDetectedWhisper
        let options = settings.requestOptions(
            context: session.context,
            whisper: whisper,
            idempotencyKey: idempotencyKey
        )
        return ProviderRequest(
            audio: audio,
            mode: settings.mode,
            vocabulary: settings.vocabulary,
            targetLanguage: settings.targetLanguage,
            selectedText: session.selectedText,
            style: style.isEmpty ? nil : style,
            languageHint: settings.languageHint,
            writingVariant: settings.writingVariant,
            googleModel: settings.googleModel,
            googleAskModel: settings.googleAskModel,
            googleTranslationModel: settings.googleTranslationModel,
            googleRewriteModel: settings.googleRewriteModel,
            googlePolishModel: settings.googlePolishModel,
            qwenModel: settings.qwenModel,
            qwenAskModel: settings.qwenAskModel,
            qwenTranslationModel: settings.qwenTranslationModel,
            qwenRewriteModel: settings.qwenRewriteModel,
            qwenEndpoint: settings.qwenEndpoint,
            entryID: session.entryID,
            options: options
        )
    }

    private func start(settings rawSettings: DictationSettings) {
        guard !starting else { return }
        starting = true
        defer { starting = false }
        clearSession(removingStreamedDraft: false)
        let pureOfflineLocked = rawSettings.pureOfflineMode
        let settings = rawSettings.resolvedForSession()
        language = settings.interfaceLanguage

        if pureOfflineLocked, settings.mode != .dictate, settings.mode != .verbatim {
            logger.notice("start blocked: pureOfflineMode disables mode=\(settings.mode.rawValue, privacy: .public)")
            snapshot = SessionSnapshot(
                phase: .failed,
                message: DictationError.offlineUnsupportedMode.description(in: language),
                isOffline: true,
                isPureOfflineLocked: true
            )
            return
        }

        if settings.mode == .rewrite, !accessibilityAllowed() {
            logger.notice("start blocked: rewrite requires Accessibility")
            snapshot = SessionSnapshot(
                phase: .failed,
                message: language.text("改写选区需要辅助功能权限。", "Selection rewriting requires Accessibility access."),
                needsAccessibility: true,
                isOffline: pureOfflineLocked,
                isPureOfflineLocked: pureOfflineLocked
            )
            return
        }

        // Preserve the editor at the moment of activation, before credential lookup.
        let includesSelection = settings.mode == .rewrite || (settings.mode == .ask && settings.useSelectionForAsk)
        var anchor = target.capture(includeSelection: includesSelection)
        var rewriteTargetKind: RewriteTargetKind = .explicitSelection
        var implicitSourceText: String?

        if settings.mode == .rewrite, anchor?.selectedText?.isEmpty != false, anchor?.isProtected != true {
            // P1-2: 60s (or 45s) no-selection follow-up voice rewrite.
            if let implicit = target.captureImplicitRewriteSelection() {
                if let previous = anchor { target.discard(previous) }
                anchor = implicit.anchor
                rewriteTargetKind = .implicitSpan
                implicitSourceText = implicit.text
            } else if let last = lastUtteranceForRewrite,
                      Date().timeIntervalSince(last.at) <= TimeInterval(settings.observationSeconds),
                      !last.text.isEmpty,
                      (anchor?.bundleIdentifier == nil || last.bundleID == nil || anchor?.bundleIdentifier == last.bundleID) {
                rewriteTargetKind = .lastUtterancePreview
                implicitSourceText = last.text
            }
        }

        let context = buildContext(for: anchor)
        var pending = Session(
            settings: settings,
            pureOfflineLocked: pureOfflineLocked,
            anchor: anchor,
            context: context,
            rewriteTargetKind: rewriteTargetKind,
            implicitSourceText: implicitSourceText
        )
        session = pending
        let id = pending.id.uuidString
        let anchorID = anchor?.id.uuidString ?? "-"
        logger.notice("start session=\(id, privacy: .public) focus=\(anchorID, privacy: .public) provider=\(settings.provider.rawValue, privacy: .public) mode=\(settings.mode.rawValue, privacy: .public) editable=\(anchor?.isEditable == true, privacy: .public) protected=\(anchor?.isProtected == true, privacy: .public) pure_offline=\(pureOfflineLocked, privacy: .public)")

        if anchor?.isProtected == true {
            releaseAnchor()
            snapshot = SessionSnapshot(
                phase: .failed,
                message: language.text("当前输入框处于受保护状态。", "The current field is protected."),
                isOffline: pureOfflineLocked,
                isPureOfflineLocked: pureOfflineLocked
            )
            return
        }
        if settings.mode == .rewrite, pending.selectedText?.isEmpty != false {
            logger.notice("start blocked: no readable selection session=\(id, privacy: .public)")
            releaseAnchor()
            snapshot = SessionSnapshot(
                phase: .failed,
                message: language.text("请先选中一段可以读取的文字（最多 4,000 字符）。", "Select up to 4,000 readable characters first."),
                isOffline: pureOfflineLocked,
                isPureOfflineLocked: pureOfflineLocked
            )
            return
        }

        do {
            let wantsOffline = settings.serviceRoute == .offline
                || (!pureOfflineLocked && settings.offlineFallback && offline?.isOnline() == false)
            var activeOfflineEngine: OfflineEngine?
            if wantsOffline {
                guard let offline else {
                    releaseAnchor()
                    snapshot = SessionSnapshot(
                        phase: .failed,
                        message: DictationError.unsupportedMode.description(in: language),
                        isOffline: true,
                        isPureOfflineLocked: pureOfflineLocked
                    )
                    return
                }
                do {
                    let isFallback = !pureOfflineLocked && rawSettings.serviceRoute != .offline
                    let resolved = try offline.resolveProvider(for: settings, isFallback: isFallback)
                    activeOfflineEngine = resolved.engine
                } catch let err as DictationError {
                    logger.notice("start blocked: offline preflight failed session=\(id, privacy: .public) mode=\(settings.mode.rawValue, privacy: .public)")
                    releaseAnchor()
                    snapshot = SessionSnapshot(
                        phase: .failed,
                        message: err.description(in: language),
                        isOffline: true,
                        isPureOfflineLocked: pureOfflineLocked
                    )
                    return
                }
                pending.usesOffline = true
                session = pending
            } else if settings.serviceRoute == .cloud {
                guard let cloud, cloud.isSignedIn() else {
                    logger.notice("start blocked: cloud route without session session=\(id, privacy: .public)")
                    releaseAnchor()
                    snapshot = SessionSnapshot(phase: .failed, message: DictationError.signInRequired.description(in: language))
                    return
                }
                // Fetch (or refresh) the access token while recording; never delay the start.
                let fetch = cloud.token
                pending.cloudToken = Task { try await fetch() }
                session = pending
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
                pending.authorizedKey = key
                session = pending
            }

            prepareRealtimeStreamingIfSupported(
                for: &pending,
                wantsOffline: wantsOffline,
                offlineEngine: activeOfflineEngine
            )
            session = pending

            try recorder.start()
            recordingStart = ProcessInfo.processInfo.systemUptime
            logger.notice("recording session=\(id, privacy: .public) offline=\(wantsOffline, privacy: .public) realtime=\(pending.realtime != nil, privacy: .public)")
            snapshot = SessionSnapshot(
                phase: .recording,
                message: "\(settings.mode.title(in: language)) · \(serviceTitle(settings, offline: wantsOffline, engine: activeOfflineEngine))",
                isOffline: wantsOffline,
                isPureOfflineLocked: pureOfflineLocked,
                isWhispering: recorder.isWhispering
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
            clearSession(removingStreamedDraft: true)
            snapshot = SessionSnapshot(
                phase: .failed,
                message: (error as? DictationError)?.description(in: language) ?? error.localizedDescription,
                isOffline: pureOfflineLocked,
                isPureOfflineLocked: pureOfflineLocked
            )
        }
    }

    private func prepareRealtimeStreamingIfSupported(
        for pending: inout Session,
        wantsOffline: Bool,
        offlineEngine: OfflineEngine?
    ) {
        let settings = pending.settings
        guard settings.realtimeStreamingEnabled else { return }

        let rtProvider: (any RealtimeSpeechProvider)?
        let route: ServiceRoute?
        if wantsOffline {
            let engine = offlineEngine ?? settings.offlineEngine
            rtProvider = offline?.resolveRealtimeProvider(for: engine)
            route = .offline
        } else if settings.serviceRoute == .cloud {
            rtProvider = cloud?.realtimeProvider
            route = .cloud
        } else {
            rtProvider = realtimeProviders[settings.provider]
            route = nil
        }
        guard let rtProvider else { return }

        let emptyAudio = AudioRecording(wav: Data(), duration: 0, hasSpeech: true)
        let providerReq = makeProviderRequest(for: pending, audio: emptyAudio)
        let rtRequest = RealtimeRequest(providerReq, polish: settings.realtimePolishEnabled)
        guard rtProvider.supports(rtRequest) else { return }

        let canDirectStream = settings.autoPaste
            && settings.mode != .rewrite
            && pending.anchor != nil
            && (target as? any StreamingTextTargeting)?.beginStreaming(at: pending.anchor!) == true

        let rtState = ActiveRealtimeState(
            request: rtRequest,
            route: route,
            offlineEngine: offlineEngine,
            directFieldStreaming: canDirectStream
        )
        let bridge = rtState.bridge
        let pcmContinuation = rtState.pcmContinuation
        recorder.onStreamingChunk = { chunk in
            if !chunk.isEmpty {
                pcmContinuation.yield(chunk)
            }
        }

        let sessionID = pending.id
        let cloudTokenTask = pending.cloudToken
        let preparedKey = pending.authorizedKey
        let cloudService = self.cloud
        let keyLoader = self.keyForProvider
        let selectedProvider = settings.provider

        rtState.openTask = Task { [weak self] in
            do {
                let credential: String
                if wantsOffline {
                    credential = OfflineSessionService.credential
                } else if settings.serviceRoute == .cloud {
                    guard let cloudService else { throw RealtimeFailure.fatal(.signInRequired) }
                    if let cloudTokenTask {
                        credential = try await cloudTokenTask.value
                    } else {
                        credential = try await cloudService.token()
                    }
                } else {
                    guard let key = try preparedKey ?? keyLoader(selectedProvider), !key.isEmpty else {
                        throw RealtimeFailure.fatal(.invalidCredential)
                    }
                    credential = key
                }
                try Task.checkCancellation()
                let opened = try await rtProvider.open(rtRequest, credential: credential)
                await bridge.attach(opened)
                let updates = opened.updates
                let reader = Task { [weak self] in
                    for await transcript in updates {
                        guard !Task.isCancelled else { break }
                        await MainActor.run {
                            self?.handleStreamingUpdate(transcript, sessionID: sessionID)
                        }
                    }
                }
                await MainActor.run {
                    guard let self, self.session?.id == sessionID else {
                        reader.cancel()
                        return
                    }
                    self.session?.realtime?.updatesTask = reader
                }
            } catch {
                await bridge.failOpen(error)
            }
        }
        pending.realtime = rtState
    }

    private func handleStreamingUpdate(_ transcript: StreamingTranscript, sessionID: UUID) {
        guard let current = session, current.id == sessionID,
              snapshot.phase == .recording || snapshot.phase == .processing else { return }
        if recorder.hasDetectedWhisper {
            session?.detectedWhisper = true
        }
        if current.realtime?.directFieldStreaming == true,
           transcript.belongsInField(for: current.settings.mode),
           let streamingTarget = target as? any StreamingTextTargeting {
            streamingTarget.updateStreaming(transcript)
            if snapshot.streamingCaption != nil {
                snapshot.streamingCaption = nil
            }
        } else {
            let caption = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextCaption = caption.isEmpty ? nil : caption
            if snapshot.streamingCaption != nextCaption {
                snapshot.streamingCaption = nextCaption
            }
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
        guard snapshot.phase == .recording, var current = session else { return }
        timer?.cancel()
        recordingStart = nil
        if let rt = current.realtime {
            if let tailChunk = recorder.flushStreamingChunk(), !tailChunk.isEmpty {
                rt.pcmContinuation.yield(tailChunk)
            }
            rt.pcmContinuation.finish()
        }
        recorder.onStreamingChunk = nil
        if recorder.hasDetectedWhisper {
            current.detectedWhisper = true
            session = current
        }
        do {
            let convert = try recorder.detachRecording()
            if recorder.processesOffMain {
                snapshot = SessionSnapshot(
                    phase: .processing,
                    message: language.text("正在检查录音…", "Checking recording…"),
                    isOffline: current.usesOffline,
                    isPureOfflineLocked: current.pureOfflineLocked,
                    streamingCaption: snapshot.streamingCaption
                )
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
                clearSession(removingStreamedDraft: true)
                snapshot = SessionSnapshot()
                return
            }
            session.audio = audio
            self.session = session
            if reason == "interrupted" {
                teardownActiveRealtime(removingStreamedDraft: false)
                let message = language.text("录音已中断。可重试识别已录部分。", "Recording interrupted. Retry to process the captured audio.")
                var attempt = HistoryAttempt(provider: session.settings.provider,
                    mode: session.settings.mode, language: session.settings.languageHint, target: session.settings.targetLanguage,
                    error: message, status: .failed)
                if session.usesOffline || session.settings.serviceRoute == .offline { attempt.route = .offline }
                else if session.settings.serviceRoute == .cloud { attempt.route = .cloud }
                archive(.complete(session.entryID, attempt), session)
                snapshot = SessionSnapshot(
                    phase: .failed,
                    message: message,
                    canRetry: true,
                    isOffline: session.usesOffline,
                    isPureOfflineLocked: session.pureOfflineLocked
                )
                startTimer(for: 120) {
                    $0.releaseAnchor()
                    $0.snapshot.canRetry = false
                }
                return
            }
            if session.realtime != nil {
                completeRealtimeOrFallback(session, audio: audio)
            } else {
                process(session, audio: audio)
            }
        } catch {
            let failure = (error as? DictationError) == .audioUnavailable ? DictationError.audioUnavailable : .recordingFailed
            beginHistory(session, audio: nil, failure: failure)
            logger.error("stop failed session=\(session.id.uuidString, privacy: .public) code=\((error as NSError).code, privacy: .public)")
            clearSession(removingStreamedDraft: true)
            snapshot = SessionSnapshot(
                phase: .failed,
                message: failure.description(in: language),
                isOffline: session.usesOffline,
                isPureOfflineLocked: session.pureOfflineLocked
            )
        }
    }

    private func completeRealtimeOrFallback(_ session: Session, audio: AudioRecording) {
        guard let rt = session.realtime else {
            process(session, audio: audio)
            return
        }
        timer?.cancel()
        let settings = session.settings
        let sessionID = session.id
        let title = serviceTitle(settings, offline: session.usesOffline, engine: rt.offlineEngine)
        snapshot = SessionSnapshot(
            phase: .processing,
            message: language.text("\(title) 正在收尾…", "\(title) is finishing…"),
            isOffline: session.usesOffline,
            isPureOfflineLocked: session.pureOfflineLocked,
            streamingCaption: snapshot.streamingCaption
        )

        task = Task { [weak self] in
            guard let self, !Task.isCancelled, let current = self.session, current.id == sessionID else { return }
            do {
                _ = await rt.openTask?.value
                await rt.pcmFeedTask?.value
                guard !Task.isCancelled, self.session?.id == sessionID else { return }
                let rtResult = try await rt.bridge.finish()
                _ = await rt.updatesTask?.value
                guard !Task.isCancelled, self.session?.id == sessionID else { return }

                let trimmed = rtResult.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    if rt.directFieldStreaming, let streamingTarget = target as? any StreamingTextTargeting {
                        _ = await streamingTarget.finishStreaming("")
                    }
                    throw DictationError.noTranscript
                }
                if rt.request.request.trace.models.isEmpty {
                    for model in rtResult.models {
                        rt.request.request.trace.record(model, transcript: rtResult.rawTranscript.isEmpty ? nil : rtResult.rawTranscript)
                    }
                }
                let historyProvider = rt.route == .cloud
                    ? (cloud?.providerForEntry(current.entryID) ?? settings.provider)
                    : settings.provider
                let attempt = HistoryPipeline.attempt(
                    rt.request.request,
                    provider: historyProvider,
                    text: trimmed,
                    language: language,
                    route: rt.route
                )
                self.session?.audio = nil
                self.session?.realtime = nil
                archive(.complete(current.entryID, attempt), current)
                onResult?(HistoryEntry(
                    id: sessionID,
                    mode: settings.mode,
                    provider: settings.provider,
                    appName: current.anchor?.appName,
                    text: trimmed,
                    audioDuration: audio.duration
                ))
                recordCompletedUtterance(trimmed, from: current)

                if rt.directFieldStreaming, let streamingTarget = target as? any StreamingTextTargeting {
                    let delivery = await streamingTarget.finishStreaming(trimmed)
                    guard self.session?.id == sessionID else { return }
                    finishDelivery(delivery, text: trimmed, replacing: false)
                } else if let refreshed = self.session {
                    await deliver(trimmed, from: refreshed)
                }
            } catch RealtimeFailure.batch(let reason) {
                guard !Task.isCancelled, self.session?.id == sessionID else { return }
                logger.notice("realtime session falling back to batch session=\(sessionID.uuidString, privacy: .public) reason=\(reason, privacy: .public)")
                await rt.bridge.cancel()
                rt.updatesTask?.cancel()
                if rt.directFieldStreaming, let streamingTarget = target as? any StreamingTextTargeting {
                    _ = await streamingTarget.retractStreamingForBatchFallback()
                }
                self.session?.realtime = nil
                guard let fallbackSession = self.session else { return }
                // Seamless batch fallback reuses the exact same HistoryEntry & entryID (Idempotency-Key).
                process(
                    fallbackSession,
                    audio: audio,
                    idempotencyKey: fallbackSession.entryID.uuidString.lowercased()
                )
            } catch RealtimeFailure.fatal(let dictationError) {
                guard !Task.isCancelled, self.session?.id == sessionID else { return }
                await rt.bridge.cancel()
                rt.updatesTask?.cancel()
                if rt.directFieldStreaming, let streamingTarget = target as? any StreamingTextTargeting {
                    await streamingTarget.abortStreaming(
                        removingText: dictationError == .noTranscript || dictationError == .emptyAudio
                    )
                }
                self.session?.realtime = nil
                archive(.complete(current.entryID, HistoryPipeline.attempt(
                    rt.request.request,
                    provider: settings.provider,
                    error: dictationError,
                    language: language,
                    route: rt.route
                )), current)
                recoverableFailure(dictationError)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.session?.id == sessionID else { return }
                await rt.bridge.cancel()
                rt.updatesTask?.cancel()
                if let dictationError = error as? DictationError,
                   dictationError == .noTranscript || dictationError == .emptyAudio {
                    if rt.directFieldStreaming, let streamingTarget = target as? any StreamingTextTargeting {
                        await streamingTarget.abortStreaming(removingText: true)
                    }
                    self.session?.realtime = nil
                    archive(.complete(current.entryID, HistoryPipeline.attempt(
                        rt.request.request,
                        provider: settings.provider,
                        error: dictationError,
                        language: language,
                        route: rt.route
                    )), current)
                    recoverableFailure(dictationError)
                    return
                }
                // Non-fatal unexpected realtime error: fall back seamlessly to batch upload with full captured audio.
                logger.notice("realtime session unexpected error; falling back to batch session=\(sessionID.uuidString, privacy: .public)")
                if rt.directFieldStreaming, let streamingTarget = target as? any StreamingTextTargeting {
                    _ = await streamingTarget.retractStreamingForBatchFallback()
                }
                self.session?.realtime = nil
                guard let fallbackSession = self.session else { return }
                process(
                    fallbackSession,
                    audio: audio,
                    idempotencyKey: fallbackSession.entryID.uuidString.lowercased()
                )
            }
        }
    }

    private func process(_ session: Session, audio: AudioRecording, idempotencyKey: String? = nil) {
        timer?.cancel()
        let settings = session.settings
        let sessionID = session.id
        let id = sessionID.uuidString
        let usesOffline = session.usesOffline || settings.serviceRoute == .offline
            || (!session.pureOfflineLocked && settings.offlineFallback && offline?.isOnline() == false && offline?.canFallback(for: settings) == true)
        let usesCloud = !usesOffline && settings.serviceRoute == .cloud
        var resolvedOfflineEngine: OfflineEngine?
        let resolved: (any SpeechProvider)?
        if usesOffline {
            if let offline {
                do {
                    let isFallback = !session.pureOfflineLocked && settings.serviceRoute != .offline
                    let pair = try offline.resolveProvider(for: settings, isFallback: isFallback)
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
        let request = makeProviderRequest(for: session, audio: audio, idempotencyKey: idempotencyKey)
        let title = serviceTitle(settings, offline: usesOffline, engine: resolvedOfflineEngine)
        snapshot = SessionSnapshot(
            phase: .processing,
            message: language.text("\(title) 正在处理…", "\(title) is processing…"),
            isOffline: usesOffline,
            isPureOfflineLocked: session.pureOfflineLocked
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
                            isOffline: true,
                            isPureOfflineLocked: current.pureOfflineLocked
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
                recordCompletedUtterance(trimmed, from: current)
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
            logger.notice("preview session=\(session.id.uuidString, privacy: .public) reason=selection_review kind=\(String(describing: session.rewriteTargetKind), privacy: .public)")
            if session.rewriteTargetKind == .lastUtterancePreview {
                releaseAnchor()
                snapshot = SessionSnapshot(
                    phase: .preview,
                    message: language.text("已按指令改写上一句定稿，可复制使用", "Rewrote your previous dictation — ready to copy"),
                    result: text,
                    sourceText: session.selectedText,
                    canReplace: false,
                    isOffline: session.usesOffline,
                    isPureOfflineLocked: session.pureOfflineLocked
                )
            } else {
                snapshot = SessionSnapshot(
                    phase: .preview,
                    message: language.text("校对后替换原选区", "Review before replacing the selection"),
                    result: text,
                    sourceText: session.selectedText,
                    canReplace: session.anchor?.isEditable == true,
                    isOffline: session.usesOffline,
                    isPureOfflineLocked: session.pureOfflineLocked
                )
            }
            return
        }
        guard settings.autoPaste else {
            logger.notice("preview session=\(session.id.uuidString, privacy: .public) reason=auto_writeback_disabled")
            releaseAnchor()
            snapshot = SessionSnapshot(
                phase: .preview,
                message: language.text("成稿已就绪", "Result ready"),
                result: text,
                isOffline: session.usesOffline,
                isPureOfflineLocked: session.pureOfflineLocked
            )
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
                phase: .preview,
                message: message,
                result: text,
                needsAccessibility: needsAccessibility,
                isOffline: session.usesOffline,
                isPureOfflineLocked: session.pureOfflineLocked
            )
            return
        }
        snapshot = SessionSnapshot(
            phase: .delivering,
            message: language.text("正在校验输入位置…", "Checking the input location…"),
            result: text,
            isOffline: session.usesOffline,
            isPureOfflineLocked: session.pureOfflineLocked
        )
        let result = await target.deliver(text, to: anchor, replaceSelection: false)
        guard self.session?.id == session.id else { return }
        finishDelivery(result, text: text, replacing: false)
    }

    private func finishDelivery(_ delivery: DeliveryResult, text: String, replacing: Bool) {
        let wasOffline = session?.usesOffline == true
        let wasPureOffline = session?.pureOfflineLocked == true
        if let id = session?.id {
            logger.notice("writeback session=\(id.uuidString, privacy: .public) result=\(String(describing: delivery), privacy: .public) replacing=\(replacing, privacy: .public)")
        }
        if let session { archive(.delivery(session.entryID, String(describing: delivery)), session) }
        releaseAnchor()
        switch delivery {
        case .inserted:
            snapshot = SessionSnapshot(
                message: replacing ? language.text("已替换原选区", "Selection replaced") : language.text("已粘贴", "Pasted"),
                result: text,
                isOffline: wasOffline,
                isPureOfflineLocked: wasPureOffline
            )
        case .pasteRequested:
            var receipt = SessionSnapshot(
                message: language.text("已发出粘贴指令", "Paste requested"),
                result: text,
                isOffline: wasOffline,
                isPureOfflineLocked: wasPureOffline
            )
            receipt.needsResultRecovery = true
            snapshot = receipt
        case .previewRequired:
            let needsAccessibility = !accessibilityAllowed()
            let message = needsAccessibility
                ? language.text("辅助功能权限已关闭，请复制成稿。", "Accessibility access is off. Copy the result to insert it.")
                : language.text("目标已变化或无法安全写入，请手动复制。", "The target changed or could not be safely edited. Copy the result to insert it.")
            snapshot = SessionSnapshot(
                phase: .preview,
                message: message,
                result: text,
                needsAccessibility: needsAccessibility,
                isOffline: wasOffline,
                isPureOfflineLocked: wasPureOffline
            )
        case .unknown:
            snapshot = SessionSnapshot(
                phase: .preview,
                message: language.text("粘贴结果未确认，请先检查目标字段。", "Paste could not be confirmed. Check the target field."),
                result: text,
                isOffline: wasOffline,
                isPureOfflineLocked: wasPureOffline
            )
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
        let wasOffline = session?.usesOffline == true
        let wasPureOffline = session?.pureOfflineLocked == true
        if let error = error as? DictationError, error == .emptyAudio || error == .noTranscript {
            logger.notice("request ended without transcript session=\(id, privacy: .public)")
            clearSession(removingStreamedDraft: true)
            snapshot = SessionSnapshot()
            return
        }
        let errorCode = (error as NSError).code
        if case .providerUnavailable(let status) = error as? DictationError {
            logger.error("request failed session=\(id, privacy: .public) http_status=\(status, privacy: .public)")
        } else {
            logger.error("request failed session=\(id, privacy: .public) code=\(errorCode, privacy: .public) retryable=\(self.session?.audio != nil, privacy: .public)")
        }
        snapshot = SessionSnapshot(
            phase: .failed,
            message: (error as? DictationError)?.description(in: language) ?? error.localizedDescription,
            canRetry: session?.audio != nil,
            isOffline: wasOffline,
            isPureOfflineLocked: wasPureOffline
        )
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

    private func teardownActiveRealtime(removingStreamedDraft: Bool) {
        recorder.onStreamingChunk = nil
        if let rt = session?.realtime {
            rt.pcmContinuation.finish()
            rt.pcmFeedTask?.cancel()
            rt.openTask?.cancel()
            rt.updatesTask?.cancel()
            let bridge = rt.bridge
            Task { await bridge.cancel() }
            if rt.directFieldStreaming, let streamingTarget = target as? any StreamingTextTargeting {
                Task { @MainActor in
                    await streamingTarget.abortStreaming(removingText: removingStreamedDraft)
                }
            }
            session?.realtime = nil
        }
    }

    private func releaseAnchor() {
        if let anchor = session?.anchor { target.discard(anchor) }
        session = nil
    }

    private func clearSession(removingStreamedDraft: Bool) {
        session?.cloudToken?.cancel()
        teardownActiveRealtime(removingStreamedDraft: removingStreamedDraft)
        task?.cancel()
        timer?.cancel()
        task = nil
        timer = nil
        recordingStart = nil
        recorder.cancel()
        releaseAnchor()
    }
}
