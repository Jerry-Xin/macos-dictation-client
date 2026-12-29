import AppKit
import DictationContracts
import Foundation
import HeyTypeCloud
import LocalData
import MacIntegration
import OSLog
import SessionCore

/// What the account and model-service pages show (Mac design 4.6, 5).
@MainActor public final class CloudAccountModel: ObservableObject {
    public static let resendCooldownSeconds = 60
    public enum SignInStage: Equatable { case email, code(String) }

    /// A consent request shown as a sheet with the server's text (design 5.4).
    public struct ConsentPrompt: Identifiable, Equatable {
        public let id = UUID()
        public let kind: ConsentKind
        public var text: LegalText?
        public var failed = false
        public var busy = false

        public init(kind: ConsentKind, text: LegalText? = nil, failed: Bool = false, busy: Bool = false) {
            self.kind = kind
            self.text = text
            self.failed = failed
            self.busy = busy
        }
    }

    @Published public internal(set) var account: AccountSummary?
    @Published public internal(set) var usage: CloudUsage?
    @Published public internal(set) var profileTitle: String?
    @Published public internal(set) var vocabularyLimit: Int?
    @Published public internal(set) var devices: [CloudDevice] = []
    @Published public internal(set) var syncStatus = SyncStatus()
    @Published public internal(set) var consentVersions: [String: String] = [:]
    @Published public var dictionarySyncWanted = true
    @Published public var signInStage = SignInStage.email
    @Published public var signInBusy = false
    @Published public var signInError: String?
    @Published public var codeSentAt: Date?
    @Published public var consent: ConsentPrompt?
    @Published public var viewingLegal: ConsentPrompt?
    @Published public var showMergeWizard = false
    @Published public var overCapacityCount: Int?
    @Published public var notice: String?
    @Published public var upgradeRequired = false
    /// "不保存" while history sync is on: ask whether to delete this Mac's cloud history too.
    @Published public var confirmRetentionOff = false
    /// P1 "我的用量" (`GET /v1/me/usage`, design 4.6).
    @Published public var showUsageSheet = false
    @Published public var usagePeriod: UsagePeriod = .day
    @Published public internal(set) var usageReport: UsageReport?
    @Published public internal(set) var usageLoading = false
    @Published public internal(set) var usageError: String?
    /// User-facing state of the server address (debug builds only).
    @Published public internal(set) var serverDescription = ""
    /// The API address in use and where it came from (hidden server panel in Settings → About).
    @Published public internal(set) var server = CloudServerAddress(url: MacCloudServer.production, source: .builtIn)

    // P1-1 / P2-4 Clipboard Relay & Temporary Pairing UI state
    public enum PairingUIState: Equatable {
        case idle
        case claiming
        case awaitingApproval(sas: String?)
        case active(label: String, expiresAt: Date)
        case failed(String)
    }

    @Published public internal(set) var hasClipboardKey = false
    @Published public internal(set) var clipboardRecoveryCode: String?
    @Published public internal(set) var clipboardQRString: String?
    @Published public var clipboardKeyMismatch = false
    @Published public var clipboardStatusMessage: String?
    @Published public var pairingState: PairingUIState = .idle

    public let localDevice: UUID

    var onStartSignIn: (String) -> Void = { _ in }
    var onVerify: (String, String) -> Void = { _, _ in }
    var onSignOut: (_ removeSyncedCopies: Bool) -> Void = { _ in }
    var onDeleteAccount: () -> Void = {}
    var onRenameDevice: (String, String) -> Void = { _, _ in }
    var onRemoveDevice: (String, Bool) -> Void = { _, _ in }
    var onSetDictionarySync: (Bool) -> Void = { _ in }
    var onSetSnippetsSync: (Bool) -> Void = { _ in }
    var onSetHistorySync: (_ enabled: Bool, _ removeCopies: Bool) -> Void = { _, _ in }
    var onGenerateClipboardKey: () -> Void = {}
    var onImportClipboardKey: (String) -> Bool = { _ in false }
    var onClearClipboardKey: () -> Void = {}
    var onClaimPairingCode: (String) -> Void = { _ in }
    var onCancelPairing: () -> Void = {}
    var onDisconnectTemporaryPairing: () -> Void = {}
    var onWithdrawConsent: (ConsentKind) -> Void = { _ in }
    var onInspectLegal: (ConsentKind) -> Void = { _ in }
    var onChooseRoute: (ServiceRoute) -> Void = { _ in }
    var onFinishWizard: (_ dictionary: Bool, _ history: Bool) -> Void = { _, _ in }
    var onResolveOverCapacity: (_ keepNewestOnly: Bool) -> Void = { _ in }
    var onAnswerConsent: (Bool) -> Void = { _ in }
    var onRetryConsentText: () -> Void = {}
    var onRetentionOff: (_ deleteCloudHistory: Bool) -> Void = { _ in }
    var onLoadUsage: (UsagePeriod) -> Void = { _ in }
    var onRefresh: () -> Void = {}
    /// Saves a new API address (nil restores the default), signs out and restarts the app.
    var onApplyServer: (URL?) -> Void = { _ in }

    public init(localDevice: UUID) { self.localDevice = localDevice }

    public var signedIn: Bool { account != nil }
    public var activeDevices: [CloudDevice] { devices.filter { $0.removedAt == nil } }
    /// Device filters appear only with two or more devices on the account.
    public var hasSeveralDevices: Bool { signedIn && activeDevices.count >= 2 }
    public var historySyncOn: Bool { account?.historySync == true }
    public var canRestoreHistoryFromCloud: Bool {
        signedIn && (historySyncOn || account?.consentVersion(.historySync) != nil)
    }
    public var dictionarySyncActive: Bool { signedIn && dictionarySyncWanted && featureAvailable(.dictionarySync) }

    public func resendRemainingSeconds(at now: Date = Date()) -> Int {
        guard let codeSentAt else { return 0 }
        let elapsed = Int(now.timeIntervalSince(codeSentAt).rounded(.down))
        return max(0, Self.resendCooldownSeconds - max(0, elapsed))
    }

    public func isCurrentDevice(_ device: CloudDevice) -> Bool {
        device.isCurrent == true || UUID(uuidString: device.id) == localDevice
    }

    public func deviceName(_ id: UUID?, _ l: InterfaceLanguage) -> String {
        guard let id else { return l.text("本机", "This Mac") }
        if id == localDevice { return l.text("本机", "This Mac") }
        return devices.first { UUID(uuidString: $0.id) == id }?.name ?? l.text("其他设备", "Another device")
    }

    /// "标准 · 本周已用 36.70%（12月21日 重置）"
    public func usageLine(_ l: InterfaceLanguage) -> String? {
        guard let usage else { return nil }
        var line = (profileTitle.map { l.text("档位：\($0) · ", "\($0) · ") } ?? "")
            + l.text("本周已用 \(usage.percentText)%", "\(usage.percentText)% used this week")
        if let reset = usage.resetsAt {
            line += l.text("（\(CloudDate.text(Date(cloudMillis: reset), l)) 重置）",
                           " (resets \(CloudDate.text(Date(cloudMillis: reset), l)))")
        }
        return line
    }

    /// Details: tokens with input/output, and audio seconds.
    public func usageDetails(_ l: InterfaceLanguage) -> [String] {
        guard let usage else { return [] }
        func n(_ v: Int64?) -> String { (v ?? 0).formatted(.number.locale(Locale(identifier: "en_US"))) }
        let tokens = l.text(
            "本周 \(n(usage.tokens.used)) / \(n(usage.tokens.limit)) tokens（输入 \(n(usage.tokens.input)) · 输出 \(n(usage.tokens.output))）",
            "This week \(n(usage.tokens.used)) / \(n(usage.tokens.limit)) tokens (input \(n(usage.tokens.input)) · output \(n(usage.tokens.output)))"
        )
        let audio = l.text("音频 \(n(usage.audioSeconds.used)) / \(n(usage.audioSeconds.limit)) 秒",
                           "Audio \(n(usage.audioSeconds.used)) / \(n(usage.audioSeconds.limit)) s")
        return [tokens, audio, l.text("按模型实际用量统计", "Based on actual model usage")]
    }

    public func featureAvailable(_ feature: CloudFeature) -> Bool { syncStatus.available(feature) }
    public var textTasksAvailable: Bool { syncStatus.features.textTasks }
    public var realtimeWsAvailable: Bool { syncStatus.features.realtimeWs }

    public func needsConsent(_ kind: ConsentKind) -> Bool {
        guard let account else { return true }
        guard let accepted = account.consentVersion(kind) else { return true }
        if let current = consentVersions[kind.rawValue], current != accepted { return true }
        return false
    }
}

/// Thread-safe values the cloud provider and sync engine read off the main actor.
final class CloudShared: @unchecked Sendable {
    private let lock = NSLock()
    private var cloudVocabulary = false
    private var wantDictionary = true
    private var wantSnippets = false
    private var features = CloudFeatures()
    private var realtimeAllowed = false
    private var missingConsent: ConsentKind?
    private var providers: [UUID: ProviderID] = [:]

    var usesCloudVocabulary: Bool {
        get { lock.withLock { cloudVocabulary } }
        set { lock.withLock { cloudVocabulary = newValue } }
    }

    var dictionaryWanted: Bool {
        get { lock.withLock { wantDictionary } }
        set { lock.withLock { wantDictionary = newValue } }
    }

    var snippetsWanted: Bool {
        get { lock.withLock { wantSnippets } }
        set { lock.withLock { wantSnippets = newValue } }
    }

    var currentFeatures: CloudFeatures {
        get { lock.withLock { features } }
        set { lock.withLock { features = newValue } }
    }

    var realtimeEnabled: Bool {
        get { lock.withLock { realtimeAllowed } }
        set { lock.withLock { realtimeAllowed = newValue } }
    }

    var pendingConsent: ConsentKind? {
        get { lock.withLock { missingConsent } }
        set { lock.withLock { missingConsent = newValue } }
    }

    func record(_ outcome: CloudChatOutcome) {
        guard let id = outcome.entryID, let raw = outcome.provider, let provider = ProviderID(rawValue: raw) else { return }
        lock.withLock {
            if providers.count > 200 { providers.removeAll() }
            providers[id] = provider
        }
    }

    func provider(for id: UUID) -> ProviderID? { lock.withLock { providers[id] } }
}

/// History of this Mac as seen by `HistorySync` (copies of other devices live in the same archive).
final class MacHistorySyncStore: HistorySyncStore, @unchecked Sendable {
    private let controller: HistoryController
    private let localDevice: UUID

    init(controller: HistoryController, localDevice: UUID) {
        self.controller = controller
        self.localDevice = localDevice
    }

    func localEntries() async throws -> [HistoryEntry] { try await controller.localRecordsForSync() }
    func saveRemote(_ entries: [HistoryEntry]) async throws { await controller.applySync(.remoteUpsert(entries)) }
    func deleteRemote(_ ids: [UUID]) async throws { await controller.applySync(.remoteRemove(ids)) }
    func removeAllRemote() async throws { await controller.applySync(.removeRemoteCopies(localDevice: localDevice)) }
}

/// Account, consent, model-service choice and sync orchestration for the Mac app.
@MainActor public final class CloudCoordinator {
    private static let lastUserKey = "heytype.lastAccountUserID"

    private let model: PreferencesModel
    private var cloud: CloudAccountModel { model.cloud }
    public let client: CloudClient
    private let history: HistoryController
    private let dictionary: DictionaryStore
    private let snippets: SnippetsStore
    private let clipboardKeyStore: VaultClipboardKeyStore?
    private let temporaryPairingStore: VaultTemporaryPairingStore?
    private let deviceInfo: MacDeviceInfo
    private let enableLiveClipboardWatcher: Bool
    private let syncRoot: URL?
    private let defaults: UserDefaults
    private let hasAnyKey: () -> Bool
    private let shared = CloudShared()
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "cloud")
    private var engine: SyncEngine?
    private var historySync: HistorySync?
    private var syncState: SyncStateStore?
    private var timer: Timer?
    private var activation: NSObjectProtocol?
    private var consentWaiters: [(Bool) -> Void] = []
    private var promptedOverCapacityUsers: Set<String> = []
    private var clipboardWatcher: MacClipboardWatcher?
    private var clipboardPollTask: Task<Void, Never>?
    private var activeClipboardBindingKey: String?
    private var pairingTask: Task<Void, Never>?
    private var tempCloudSession: IsolatedTemporaryCloudSession?

    /// Notifies the host app when signed-in account summary changes (e.g. menu bar title).
    public var onAccountChange: () -> Void = {}
    /// Notifies the host app when a modal consent/wizard sheet needs the workspace window visible.
    public var onPresentPrompt: () -> Void = {}
    /// Asks the host app to restart after the API address changed (the cloud client is built once at launch).
    public var onServerChanged: () -> Void = {}

    public lazy var speechProvider = CloudSpeechProvider(
        client: client, timeout: 60,
        cloudVocabulary: { [shared] in shared.usesCloudVocabulary },
        onOutcome: { [weak self, shared] outcome in
            shared.record(outcome)
            Task { @MainActor in if let quota = outcome.quota { self?.cloud.usage = quota } }
        })

    public lazy var realtimeProvider = CloudRealtimeProvider(
        client: client,
        isEnabled: { [shared] in shared.realtimeEnabled },
        cloudVocabulary: { [shared] in shared.usesCloudVocabulary },
        onOutcome: { [weak self, shared] outcome in
            shared.record(outcome)
            Task { @MainActor in if let quota = outcome.quota { self?.cloud.usage = quota } }
        }
    )

    public lazy var textTaskProvider = CloudTextTaskProvider(
        client: client,
        timeout: 60,
        features: { [shared] in shared.currentFeatures },
        cloudVocabulary: { [shared] in shared.usesCloudVocabulary },
        onOutcome: { [weak self, shared] outcome in
            shared.record(outcome)
            Task { @MainActor in if let quota = outcome.quota { self?.cloud.usage = quota } }
        }
    )

    /// For `SessionCoordinator` and history retries: the HeyType Cloud side of service resolution.
    public lazy var sessionService = CloudSessionService(
        provider: speechProvider,
        realtimeProvider: realtimeProvider,
        isSignedIn: { [weak self] in self?.cloud.signedIn == true },
        token: { [shared, client] in
            if let missing = shared.pendingConsent {
                throw DictationError.consentRequired(kind: missing.rawValue)
            }
            do { return try await client.account.validAccessToken() }
            catch { throw CloudErrorMapping.dictationError(error) }
        },
        providerForEntry: { [shared] in shared.provider(for: $0) })

    /// For `CorrectionLearner`: `heytype-learn` when the device uses the cloud.
    public var learnerCloud: CorrectionLearner.Cloud? {
        guard !model.settings.pureOfflineMode,
              model.settings.serviceRoute == .cloud,
              cloud.signedIn else { return nil }
        return CorrectionLearner.Cloud(provider: speechProvider, token: { [client] in try await client.account.validAccessToken() })
    }

    public init(
        model: PreferencesModel,
        client: CloudClient,
        history: HistoryController,
        dictionary: DictionaryStore,
        snippets: SnippetsStore? = nil,
        clipboardKeyStore: VaultClipboardKeyStore? = nil,
        temporaryPairingStore: VaultTemporaryPairingStore? = nil,
        deviceInfo: MacDeviceInfo = MacDeviceInfo(),
        enableLiveClipboardWatcher: Bool = false,
        syncRoot: URL?,
        server: CloudServerAddress,
        defaults: UserDefaults = .standard,
        hasAnyKey: @escaping () -> Bool
    ) {
        self.model = model
        self.client = client
        self.history = history
        self.dictionary = dictionary
        self.snippets = snippets ?? model.snippets
        self.clipboardKeyStore = clipboardKeyStore
        self.temporaryPairingStore = temporaryPairingStore
        self.deviceInfo = deviceInfo
        self.enableLiveClipboardWatcher = enableLiveClipboardWatcher
        self.syncRoot = syncRoot
        self.defaults = defaults
        self.hasAnyKey = hasAnyKey
        model.cloud.server = server
        model.cloud.serverDescription = server.source == .custom ? server.url.absoluteString : ""
        shared.snippetsWanted = model.settings.snippetsSyncEnabled
        reloadClipboardKeySummary()
        bind()
    }

    private func syncSharedConsent() {
        guard cloud.signedIn else {
            shared.pendingConsent = nil
            return
        }
        if !cloud.consentVersions.isEmpty && cloud.needsConsent(.privacy) {
            shared.pendingConsent = .privacy
        } else if cloud.needsConsent(.cloudAudio) {
            shared.pendingConsent = .cloudAudio
        } else {
            shared.pendingConsent = nil
        }
    }

    // MARK: Lifecycle

    public func start() {
        Task { [weak self] in
            guard let self else { return }
            await client.account.observe { [weak self] event in Task { @MainActor in self?.handle(event) } }
            let account = await client.account.account
            cloud.account = account
            syncSharedConsent()
            onAccountChange()
            if let account {
                await disconnectTemporaryPairingIfAny()
                _ = await client.account.flushPendingSave(force: true)
                await isolateAccountIfNeeded(for: account)
                configureSync(for: account)
                refresh()
                await engine?.schedule(.launch, after: 0)
            } else {
                syncDictionaryFlag()
                restoreTemporaryPairingIfNeeded()
            }
            refreshClipboardRelayState()
        }
        dictionary.observe { [weak self] in Task { @MainActor in self?.dictionaryChanged() } }
        snippets.observe { [weak self] in Task { @MainActor in self?.snippetsChanged() } }
        history.onUserDeletion = { [weak self] id in
            self?.historySync?.recordDeletion(id)
            self?.scheduleSync()
        }
        history.onLocalMutation = { [weak self] in
            self?.scheduleSync()
        }
        history.onArchiveRebuilt = { [weak self] in
            guard let self else { return }
            self.historySync?.prepareArchiveRestore()
            guard self.cloud.signedIn else { return }
            if self.cloud.historySyncOn {
                if let engine = self.engine {
                    Task { await engine.syncNow(.manual) }
                }
            } else if self.cloud.account?.consentVersion(.historySync) != nil {
                Task { await self.restoreCloudHistoryAfterArchiveRebuild() }
            }
        }
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                            queue: .main) { [weak self] _ in
            Task { @MainActor in self?.foreground() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let engine = self?.engine else { return }
                await engine.syncNow(.timer)
            }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        pairingTask?.cancel()
        pairingTask = nil
        stopClipboardRelay()
        if let activation {
            NotificationCenter.default.removeObserver(activation)
            self.activation = nil
        }
        teardownSync()
    }

    /// Re-evaluates live settings (pureOfflineMode, clipboardRelayEnabled, snippetsSyncEnabled).
    public func settingsDidUpdate(_ settings: DictationSettings) {
        shared.snippetsWanted = settings.snippetsSyncEnabled
        refreshClipboardRelayState()
    }

    private func foreground() {
        guard cloud.signedIn else { return }
        Task { _ = await client.account.flushPendingSave() }
        refresh()
        if let engine { Task { await engine.schedule(.foreground, after: 0) } }
    }

    /// Debounced sync after local dictation or edits (5 s).
    public func scheduleSync() {
        guard let engine else { return }
        Task { await engine.schedule(.change, after: 5) }
    }

    /// Ensures switching to a different user purges any retained remote history copies from the previous account (design 5.6).
    private func isolateAccountIfNeeded(for account: AccountSummary) async {
        let previous = defaults.string(forKey: Self.lastUserKey)
        if let previous, previous != account.userID {
            await history.applySync(.removeRemoteCopies(localDevice: cloud.localDevice))
            HistoryDeviceFilter.local.save(defaults)
            history.resetDeviceFilter()
        }
        defaults.set(account.userID, forKey: Self.lastUserKey)
    }

    private func handle(_ event: AccountEvent) {
        switch event {
        case .signedIn(let account, _):
            cloud.account = account
            cloud.signInStage = .email
            cloud.signInError = nil
            cloud.codeSentAt = nil
            syncSharedConsent()
            onAccountChange()
            applyRoute(.signedIn)
            Task {
                await disconnectTemporaryPairingIfAny()
                await afterSignIn(account)
                refreshClipboardRelayState()
            }
        case .updated(let account):
            cloud.account = account
            syncSharedConsent()
            onAccountChange()
        case .signedOut(let reason):
            let l = model.settings.interfaceLanguage
            cloud.account = nil
            cloud.devices = []
            cloud.usage = nil
            cloud.profileTitle = nil
            cloud.vocabularyLimit = nil
            cloud.usageReport = nil
            cloud.showMergeWizard = false
            cloud.overCapacityCount = nil
            syncSharedConsent()
            HistoryDeviceFilter.local.save(defaults)
            history.resetDeviceFilter()
            teardownSync()
            refreshClipboardRelayState()
            onAccountChange()
            applyRoute(reason == .user || reason == .deleted ? .signedOut : .sessionEnded)
            switch reason {
            case .disabled: cloud.notice = DictationError.accountDisabled.description(in: l)
            case .revoked, .expired: cloud.notice = DictationError.signInRequired.description(in: l)
            case .user, .deleted: break
            }
            logger.notice("signed out reason=\(reason.rawValue, privacy: .public)")
        }
    }

    private func afterSignIn(_ account: AccountSummary) async {
        await isolateAccountIfNeeded(for: account)
        if let config = try? await client.config() {
            applyConfig(config)
        }
        // Privacy consent first; declining signs out immediately (design 5.4).
        guard await requireConsent(.privacy) else {
            await client.account.signOut()
            return
        }
        configureSync(for: account)
        refresh()
        let key = "heytype.mergeWizardShown.\(account.userID)"
        if !defaults.bool(forKey: key) {
            defaults.set(true, forKey: key)
            cloud.showMergeWizard = true
            onPresentPrompt()
        } else {
            await engine?.schedule(.signIn, after: 0)
        }
        if model.settings.serviceRoute == .cloud {
            _ = await requireConsent(.cloudAudio)
        }
    }

    // MARK: Model service choice (design 4.2)

    private func applyRoute(_ event: RouteEvent) {
        let inputs = ServiceRouting.inputs(model.settings, signedIn: cloud.signedIn, hasAnyKey: hasAnyKey())
        let decision = ServiceRouting.next(inputs, event)
        if decision.route != model.settings.serviceRoute || decision.chosenByUser != model.settings.routeChosenByUser {
            var settings = model.settings
            ServiceRouting.apply(decision, to: &settings)
            model.settings = settings
        }
        if let notice = decision.notice { cloud.notice = notice.text(model.settings.interfaceLanguage) }
    }

    /// The selected provider's key (or any key) was removed.
    public func keyRemoved(_ provider: ProviderID) {
        applyRoute(.keyRemoved(wasSelected: provider == model.settings.provider))
    }

    /// User attempted to switch history retention to `.disabled` while history sync is active (design 7.3).
    public func noteRetentionDisabledIfSynced() {
        if cloud.signedIn && cloud.historySyncOn {
            cloud.confirmRetentionOff = true
        }
    }

    // MARK: Consent (design 5.4)

    /// Shows the server's text when this account has not accepted the current version.
    @discardableResult
    public func requireConsent(_ kind: ConsentKind, force: Bool = false) async -> Bool {
        if !force, let current = cloud.consentVersions[kind.rawValue], cloud.account?.consentVersion(kind) == current {
            return true
        }
        if cloud.consent == nil {
            presentConsent(kind)
            onPresentPrompt()
        }
        return await withCheckedContinuation { continuation in
            consentWaiters.append { continuation.resume(returning: $0) }
        }
    }

    private func presentConsent(_ kind: ConsentKind) {
        cloud.consent = CloudAccountModel.ConsentPrompt(kind: kind)
        loadConsentText()
    }

    private func loadConsentText() {
        guard let kind = cloud.consent?.kind else { return }
        cloud.consent?.failed = false
        Task {
            do {
                let text = try await client.legal(kind)
                if cloud.consent?.kind == kind { cloud.consent?.text = text }
            } catch {
                if cloud.consent?.kind == kind { cloud.consent?.failed = true }
            }
        }
    }

    private func inspectLegal(_ kind: ConsentKind) {
        cloud.viewingLegal = CloudAccountModel.ConsentPrompt(kind: kind)
        Task {
            do {
                let text = try await client.legal(kind)
                if cloud.viewingLegal?.kind == kind { cloud.viewingLegal?.text = text }
            } catch {
                if cloud.viewingLegal?.kind == kind { cloud.viewingLegal?.failed = true }
            }
        }
    }

    private func answerConsent(_ accepted: Bool) {
        guard let prompt = cloud.consent else { return }
        guard accepted, let text = prompt.text, !prompt.failed else {
            finishConsent(false)
            return
        }
        cloud.consent?.busy = true
        Task {
            do {
                try await client.grantConsent(prompt.kind, version: text.version)
                cloud.consentVersions[prompt.kind.rawValue] = text.version
                syncSharedConsent()
                finishConsent(true)
            } catch CloudClientError.api(let error) where error.code == "conflict" {
                // The text changed while it was shown: fetch and show the new version (design 5.4).
                cloud.consent?.busy = false
                cloud.consent?.text = nil
                loadConsentText()
            } catch {
                cloud.consent?.busy = false
                cloud.consent?.failed = true
            }
        }
    }

    private func finishConsent(_ accepted: Bool) {
        cloud.consent = nil
        let waiters = consentWaiters
        consentWaiters.removeAll()
        waiters.forEach { $0(accepted) }
    }

    // MARK: Failures from dictation (design 4.5)

    public func handleFailure(_ error: Error) {
        guard let failure = error as? DictationError else { return }
        let l = model.settings.interfaceLanguage
        switch failure {
        case .consentRequired(let raw):
            if let kind = ConsentKind(rawValue: raw) {
                Task { await requireConsent(kind, force: true) }
            }
        case .upgradeRequired:
            cloud.upgradeRequired = true
            cloud.notice = DictationError.upgradeRequired.description(in: l)
        case .cloudQuotaExceeded:
            cloud.notice = failure.description(in: l) + (hasAnyKey()
                ? l.text("可在 模型服务 中改用自己的 Key。", " You can switch to your own key in Model Service.") : "")
            refresh()
        case .cloudUnavailable:
            cloud.notice = failure.description(in: l)
        default:
            break
        }
    }

    // MARK: Account data

    private func applyConfig(_ config: CloudConfig) {
        cloud.usage = config.usage
        cloud.profileTitle = config.profile?.title
        cloud.vocabularyLimit = config.limits?.vocabularyLimit
        cloud.consentVersions = config.consentVersions
        cloud.upgradeRequired = false
        var status = cloud.syncStatus
        status.features = config.features
        for feature in [CloudFeature.dictionarySync, .historySync, .clipboardRelay, .snippetsSync, .pairing]
            where config.features.isEnabled(feature) {
            status.disabledByServer.remove(feature.rawValue)
        }
        cloud.syncStatus = status
        shared.currentFeatures = config.features
        shared.realtimeEnabled = config.features.realtimeWs
        syncDictionaryFlag()
        syncSharedConsent()
        refreshClipboardRelayState()
    }

    public func refresh() {
        guard cloud.signedIn else { return }
        Task {
            do {
                let config = try await client.config()
                applyConfig(config)
                // Re-prompt privacy or history_sync if server published a newer consent version (design 5.4).
                if let requiredPrivacy = config.consentVersions[ConsentKind.privacy.rawValue],
                   cloud.account?.consentVersion(.privacy) != requiredPrivacy {
                    let ok = await requireConsent(.privacy, force: true)
                    if !ok { await client.account.signOut(); return }
                }
                if cloud.historySyncOn,
                   let requiredHistory = config.consentVersions[ConsentKind.historySync.rawValue],
                   cloud.account?.consentVersion(.historySync) != requiredHistory {
                    let ok = await requireConsent(.historySync, force: true)
                    if !ok { await setHistorySync(false, removeCopies: true) }
                }
            } catch {
                record(error)
            }
            if let me = try? await client.me() {
                await client.account.apply(me)
                if let usage = me.usage { cloud.usage = usage }
            }
            if let devices = try? await client.devices() { cloud.devices = devices }
        }
    }

    private func record(_ error: Error) {
        guard let api = (error as? CloudClientError)?.apiError else { return }
        switch api.code {
        case "upgrade_required": cloud.upgradeRequired = true
        case "consent_required":
            if let kind = api.consentKind { Task { await requireConsent(kind, force: true) } }
        default: break
        }
    }

    // MARK: Sync

    private func dictionaryKey(_ user: String) -> String { "heytype.dictionarySync.\(user)" }

    private func syncDictionaryFlag() {
        guard let user = cloud.account?.userID else {
            shared.dictionaryWanted = false
            shared.usesCloudVocabulary = false
            return
        }
        let wanted = defaults.object(forKey: dictionaryKey(user)) as? Bool ?? true
        cloud.dictionarySyncWanted = wanted
        shared.dictionaryWanted = wanted
        shared.usesCloudVocabulary = wanted && cloud.featureAvailable(.dictionarySync)
    }

    private func configureSync(for account: AccountSummary) {
        guard engine == nil, let syncRoot else { return }
        let state = SyncStateStore(root: syncRoot, userID: account.userID)
        let historySync = HistorySync(
            client: client,
            store: MacHistorySyncStore(controller: history, localDevice: cloud.localDevice),
            state: state,
            deviceID: cloud.localDevice,
            fallbackProvider: model.settings.provider
        )
        let dictionarySync = DictionarySync(client: client, store: dictionary, state: state)
        let snippetsSync = SnippetsSync(client: client, store: snippets, state: state)
        let shared = self.shared
        shared.snippetsWanted = model.settings.snippetsSyncEnabled
        let engine = SyncEngine(
            client: client,
            dictionary: dictionarySync,
            history: historySync,
            snippets: snippetsSync,
            wanted: { (shared.dictionaryWanted, true, shared.snippetsWanted) }
        )
        self.engine = engine
        self.historySync = historySync
        syncState = state
        syncDictionaryFlag()
        Task { [weak self] in
            guard let self else { return }
            await engine.observe { [weak self] status in
                Task { @MainActor in self?.syncFinished(status) }
            }
        }
    }

    private func teardownSync() {
        if let engine { Task { await engine.cancel() } }
        engine = nil
        historySync = nil
        syncState = nil
        shared.usesCloudVocabulary = false
        shared.realtimeEnabled = false
    }

    private func syncFinished(_ status: SyncStatus) {
        cloud.syncStatus = status
        shared.currentFeatures = status.features
        shared.realtimeEnabled = status.features.realtimeWs
        syncDictionaryFlag()
        refreshClipboardRelayState()
        if let conflicts = status.dictionary?.conflicts, !conflicts.isEmpty {
            cloud.notice = model.settings.interfaceLanguage.text(
                "该写法已存在：\(conflicts.joined(separator: "、"))",
                "Spelling already exists: \(conflicts.joined(separator: ", "))"
            )
        }
        model.syncDictionaryFromStore()
        model.syncSnippetsFromStore()
        let over = max(status.dictionary?.overCapacity ?? 0,
                       max(0, dictionary.entries.count - DictionaryVocabulary.capacity))
        if over > 0, let user = cloud.account?.userID,
           (status.dictionary?.overCapacity ?? 0) > 0 || !promptedOverCapacityUsers.contains(user) {
            promptedOverCapacityUsers.insert(user)
            cloud.overCapacityCount = over
            onPresentPrompt()
        }
    }

    private func dictionaryChanged() {
        model.syncDictionaryFromStore()
        scheduleSync()
    }

    private func snippetsChanged() {
        model.syncSnippetsFromStore()
        if model.settings.snippetsSyncEnabled {
            scheduleSync()
        }
    }

    // MARK: - Clipboard Relay & Temporary Pairing (P1-1, P2-4)

    private func reloadClipboardKeySummary() {
        guard let store = clipboardKeyStore, let key = try? store.loadKey() else {
            cloud.hasClipboardKey = false
            cloud.clipboardRecoveryCode = nil
            cloud.clipboardQRString = nil
            return
        }
        cloud.hasClipboardKey = true
        cloud.clipboardRecoveryCode = try? ClipboardCrypto.recoveryCode(forKey: key)
        cloud.clipboardQRString = try? ClipboardCrypto.qrCode(forKey: key)
    }

    private func restoreTemporaryPairingIfNeeded() {
        guard !cloud.signedIn,
              let store = temporaryPairingStore,
              let stored = try? store.load() else { return }
        if stored.isExpired() {
            try? store.clear()
            cloud.pairingState = .idle
            return
        }
        let identity = DeviceIdentity(id: cloud.localDevice)
        let info = deviceInfo
        let isolated = IsolatedTemporaryCloudSession(
            transport: client.transport,
            store: store,
            deviceInfo: { info.cloudDevice(identity) }
        )
        tempCloudSession = isolated
        let label = !stored.deviceName.isEmpty ? stored.deviceName : (stored.email.isEmpty ? "Phone" : stored.email)
        cloud.pairingState = .active(label: label, expiresAt: Date(cloudMillis: stored.expiresAt))
    }

    private func disconnectTemporaryPairingIfAny() async {
        pairingTask?.cancel()
        pairingTask = nil
        if let temp = tempCloudSession {
            tempCloudSession = nil
            await temp.disconnect()
        } else {
            try? temporaryPairingStore?.clear()
        }
        cloud.pairingState = .idle
        refreshClipboardRelayState()
    }

    private func claimPairingCode(_ rawCode: String) {
        let digits = rawCode.filter(\.isNumber)
        let l = model.settings.interfaceLanguage
        guard digits.count == 6 else {
            cloud.pairingState = .failed(l.text("请输入 6 位数字匹配码。", "Enter a 6-digit pairing code."))
            return
        }
        guard !model.settings.pureOfflineMode else {
            cloud.pairingState = .failed(l.text("单机纯离线模式下无法建立网络连接。", "Unlock Pure Offline Mode first."))
            return
        }
        pairingTask?.cancel()
        cloud.pairingState = .claiming
        let transport = client.transport
        let deviceName = deviceInfo.defaultName
        let identity = DeviceIdentity(id: cloud.localDevice)
        let info = deviceInfo
        let store = temporaryPairingStore ?? VaultTemporaryPairingStore(credentialsDirectory: nil)

        pairingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let api = PairingClient(transport: transport)
                let flow = try await PairingClaimerFlow.claim(
                    api: api,
                    code: digits,
                    deviceName: deviceName,
                    platform: "mac"
                )
                guard !Task.isCancelled else { return }
                self.cloud.pairingState = .awaitingApproval(sas: nil)

                while !Task.isCancelled {
                    let status = try await flow.advance()
                    if let derived = await flow.derived {
                        self.cloud.pairingState = .awaitingApproval(sas: derived.formattedSAS)
                    }
                    switch status.status {
                    case .approved:
                        guard let approved = await flow.approvedSession else {
                            throw CloudClientError.invalidResponse
                        }
                        let initial = await flow.initialAccessToken
                        let isolated = IsolatedTemporaryCloudSession(
                            transport: transport,
                            store: store,
                            deviceInfo: { info.cloudDevice(identity) }
                        )
                        try await isolated.activate(approved, initialAccessToken: initial)
                        self.tempCloudSession = isolated
                        let label = !approved.deviceName.isEmpty
                            ? approved.deviceName
                            : (approved.email.isEmpty ? "Phone" : approved.email)
                        self.cloud.pairingState = .active(
                            label: label,
                            expiresAt: Date(cloudMillis: approved.expiresAt)
                        )
                        self.refreshClipboardRelayState()
                        return
                    case .rejected:
                        self.cloud.pairingState = .failed(l.text("手机端已拒绝此次临时连接。", "The phone rejected this pairing request."))
                        return
                    case .expired:
                        self.cloud.pairingState = .failed(l.text("匹配码已过期，请重新生成。", "The pairing code expired. Generate a new one."))
                        return
                    case .open, .claimed, .nonced, .revealed:
                        try await Task.sleep(for: .milliseconds(1_200))
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.cloud.pairingState = .failed(
                    (CloudErrorMapping.dictationError(error) as? DictationError)?.description(in: l)
                        ?? l.text("匹配失败，请检查 6 位匹配码与网络连接。", "Pairing failed. Check the 6-digit code and network.")
                )
            }
        }
    }

    private func stopClipboardRelay() {
        clipboardPollTask?.cancel()
        clipboardPollTask = nil
        clipboardWatcher?.stop()
        clipboardWatcher = nil
        activeClipboardBindingKey = nil
    }

    private func refreshClipboardRelayState() {
        guard enableLiveClipboardWatcher, !model.settings.pureOfflineMode else {
            stopClipboardRelay()
            return
        }

        let targetChannel: ClipboardChannel
        let relay: ClipboardRelayClient
        let userID: String
        let senderDeviceID: String
        let key: Data
        let allowImages: Bool

        if let account = cloud.account {
            guard cloud.featureAvailable(.clipboardRelay),
                  model.settings.clipboardRelayEnabled,
                  let loadedKey = try? clipboardKeyStore?.loadKey() else {
                stopClipboardRelay()
                return
            }
            targetChannel = .account
            relay = ClipboardRelayClient(client: client)
            userID = account.userID.lowercased()
            senderDeviceID = cloud.localDevice.uuidString.lowercased()
            key = loadedKey
            allowImages = model.settings.clipboardRelayImages
        } else if let temp = tempCloudSession,
                  let pairing = temp.currentPairing,
                  let pairKey = Data(base64Encoded: pairing.pairingKeyBase64),
                  pairKey.count == ClipboardCrypto.keyByteCount {
            targetChannel = .pairing(pairing.pairingID)
            relay = temp.clipboard
            userID = pairing.userID.lowercased()
            senderDeviceID = pairing.deviceID.lowercased()
            key = pairKey
            allowImages = true
        } else {
            stopClipboardRelay()
            return
        }

        let bindingSignature = "\(targetChannel.rawValue)|\(userID)|\(senderDeviceID)|\(allowImages)|\(key.prefix(4).base64EncodedString())"
        if activeClipboardBindingKey == bindingSignature, clipboardWatcher?.isRunning == true {
            return
        }
        stopClipboardRelay()
        activeClipboardBindingKey = bindingSignature

        let watcher = MacClipboardWatcher()
        watcher.allowImages = allowImages
        watcher.onLocalCopy = { [weak self] (local: LocalClipboardRead) in
            Task {
                do {
                    switch local {
                    case .text(let text):
                        _ = try await relay.uploadText(
                            channel: targetChannel,
                            userID: userID,
                            senderDeviceID: senderDeviceID,
                            text: text,
                            key: key
                        )
                    case .image(let mime, let data):
                        _ = try await relay.uploadImage(
                            channel: targetChannel,
                            userID: userID,
                            senderDeviceID: senderDeviceID,
                            mime: mime,
                            imageData: data,
                            key: key
                        )
                    }
                } catch {
                    await MainActor.run {
                        self?.logger.notice("clipboard upload skipped: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }
        watcher.start()
        clipboardWatcher = watcher

        clipboardPollTask = Task { [weak self] in
            var cursor: Int64?
            do {
                let boot = try await relay.latest(channel: targetChannel, afterSeq: nil, waitSec: 0)
                cursor = boot.nextSeq
            } catch {
                cursor = 0
            }
            while !Task.isCancelled {
                do {
                    let batch = try await relay.latest(channel: targetChannel, afterSeq: cursor, waitSec: 15)
                    cursor = batch.nextSeq
                    for item in batch.items where item.senderDeviceId.lowercased() != senderDeviceID {
                        if item.kind == .image && !allowImages { continue }
                        do {
                            let payload = try await relay.decryptItem(
                                item,
                                userID: userID,
                                key: key,
                                channel: targetChannel
                            )
                            await MainActor.run {
                                guard let self, self.activeClipboardBindingKey == bindingSignature else { return }
                                self.cloud.clipboardKeyMismatch = false
                                switch item.kind {
                                case .text:
                                    if let text = payload.text {
                                        _ = self.clipboardWatcher?.applyRemote(.text(text))
                                    }
                                case .image:
                                    _ = self.clipboardWatcher?.applyRemote(.image(mime: payload.mime, data: payload.body))
                                }
                            }
                        } catch ClipboardCryptoError.decryptionFailed {
                            await MainActor.run {
                                if targetChannel == .account {
                                    self?.cloud.clipboardKeyMismatch = true
                                }
                            }
                        } catch {
                            continue
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    private func keepNewestEnabledOnly() {
        let all = dictionary.entries
        guard all.count > DictionaryVocabulary.capacity else { return }
        let keepIDs = Set(all.suffix(DictionaryVocabulary.capacity).map(\.localID))
        // Disable older entries first so capacity slots free up before enabling newer ones.
        for entry in all where !keepIDs.contains(entry.localID) && entry.enabled {
            dictionary.setEnabled(entry.localID, false)
        }
        for entry in all where keepIDs.contains(entry.localID) && !entry.enabled {
            dictionary.setEnabled(entry.localID, true)
        }
        model.syncDictionaryFromStore()
        scheduleSync()
    }

    // MARK: Bindings

    private func bind() {
        let account = client.account
        cloud.onStartSignIn = { [weak self] email in
            guard let self else { return }
            let l = model.settings.interfaceLanguage
            cloud.signInBusy = true
            cloud.signInError = nil
            Task {
                defer { self.cloud.signInBusy = false }
                do {
                    try await account.startEmailSignIn(email)
                    self.cloud.signInStage = .code(email.trimmingCharacters(in: .whitespacesAndNewlines))
                    self.cloud.codeSentAt = Date()
                    self.logger.notice("email code requested to=\(CloudLogRedaction.maskEmail(email), privacy: .public)")
                } catch {
                    self.cloud.signInError = Self.signInMessage(error, l)
                }
            }
        }
        cloud.onVerify = { [weak self] email, code in
            guard let self else { return }
            let l = model.settings.interfaceLanguage
            cloud.signInBusy = true
            cloud.signInError = nil
            Task {
                defer { self.cloud.signInBusy = false }
                do {
                    _ = try await account.verify(email: email, code: code)
                    self.logger.notice("sign in verified to=\(CloudLogRedaction.maskEmail(email), privacy: .public)")
                } catch {
                    self.cloud.signInError = Self.signInMessage(error, l)
                }
            }
        }
        cloud.onSignOut = { [weak self] removeCopies in
            guard let self else { return }
            Task {
                if removeCopies {
                    await self.history.applySync(.removeRemoteCopies(localDevice: self.cloud.localDevice))
                    self.syncState?.erase()
                    self.defaults.removeObject(forKey: Self.lastUserKey)
                }
                await account.signOut()
            }
        }
        cloud.onApplyServer = { [weak self] url in
            guard let self else { return }
            Task {
                if self.cloud.signedIn { await account.signOut() }
                MacCloudServer.save(url, defaults: self.defaults)
                self.logger.notice("api server changed source=\(url == nil ? "default" : "custom", privacy: .public)")
                self.onServerChanged()
            }
        }
        cloud.onDeleteAccount = { [weak self] in
            guard let self else { return }
            Task {
                do {
                    let deletedUser = self.cloud.account?.userID
                    let stateToErase = self.syncState
                    try await self.client.deleteAccount()
                    await self.history.applySync(.removeRemoteCopies(localDevice: self.cloud.localDevice))
                    stateToErase?.erase()
                    if let deletedUser {
                        self.defaults.removeObject(forKey: self.dictionaryKey(deletedUser))
                        self.defaults.removeObject(forKey: "heytype.mergeWizardShown.\(deletedUser)")
                    }
                    self.defaults.removeObject(forKey: Self.lastUserKey)
                } catch {
                    self.cloud.notice = (CloudErrorMapping.dictationError(error) as? DictationError)?
                        .description(in: self.model.settings.interfaceLanguage) ?? error.localizedDescription
                }
            }
        }
        cloud.onRenameDevice = { [weak self] id, name in
            guard let self else { return }
            let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
            guard !trimmed.isEmpty else { return }
            Task {
                do { try await self.client.renameDevice(id, to: trimmed) }
                catch { self.cloud.notice = error.localizedDescription }
                self.refresh()
            }
        }
        cloud.onRemoveDevice = { [weak self] id, deleteHistory in
            guard let self else { return }
            Task {
                do { try await self.client.removeDevice(id, deleteHistory: deleteHistory) }
                catch { self.cloud.notice = error.localizedDescription }
                self.refresh()
            }
        }
        cloud.onSetDictionarySync = { [weak self] enabled in
            guard let self, let user = cloud.account?.userID else { return }
            defaults.set(enabled, forKey: dictionaryKey(user))
            syncDictionaryFlag()
            if enabled, let engine { Task { await engine.schedule(.manual, after: 0) } }
        }
        cloud.onSetSnippetsSync = { [weak self] enabled in
            guard let self else { return }
            model.settings.snippetsSyncEnabled = enabled
            shared.snippetsWanted = enabled
            if enabled, let engine { Task { await engine.schedule(.manual, after: 0) } }
        }
        cloud.onGenerateClipboardKey = { [weak self] in
            guard let self, let store = clipboardKeyStore else { return }
            let l = model.settings.interfaceLanguage
            do {
                let key = ClipboardCrypto.generateMasterKey()
                try store.saveKey(key)
                cloud.clipboardKeyMismatch = false
                reloadClipboardKeySummary()
                cloud.clipboardStatusMessage = l.text("已生成新的 256 位端到端加密主密钥。", "Generated a new 256-bit E2EE master key.")
                refreshClipboardRelayState()
            } catch {
                cloud.clipboardStatusMessage = error.localizedDescription
            }
        }
        cloud.onImportClipboardKey = { [weak self] raw in
            guard let self, let store = clipboardKeyStore else { return false }
            let l = model.settings.interfaceLanguage
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                let key = try ClipboardCrypto.decodeRecoveryCode(trimmed)
                try store.saveKey(key)
                cloud.clipboardKeyMismatch = false
                reloadClipboardKeySummary()
                cloud.clipboardStatusMessage = l.text("主密钥导入成功，已可正常加解密跨端剪贴板。", "Master key imported successfully.")
                refreshClipboardRelayState()
                return true
            } catch {
                cloud.clipboardStatusMessage = l.text("恢复码格式或校验和无效，请核对 55 位字符。", "Invalid recovery code or checksum.")
                return false
            }
        }
        cloud.onClearClipboardKey = { [weak self] in
            guard let self else { return }
            try? clipboardKeyStore?.clearKey()
            reloadClipboardKeySummary()
            refreshClipboardRelayState()
        }
        cloud.onClaimPairingCode = { [weak self] code in
            self?.claimPairingCode(code)
        }
        cloud.onCancelPairing = { [weak self] in
            guard let self else { return }
            pairingTask?.cancel()
            pairingTask = nil
            cloud.pairingState = .idle
        }
        cloud.onDisconnectTemporaryPairing = { [weak self] in
            guard let self else { return }
            Task { await self.disconnectTemporaryPairingIfAny() }
        }
        cloud.onSetHistorySync = { [weak self] enabled, removeCopies in
            guard let self else { return }
            Task { await self.setHistorySync(enabled, removeCopies: removeCopies) }
        }
        cloud.onWithdrawConsent = { [weak self] kind in
            guard let self else { return }
            Task {
                do {
                    try await self.client.withdrawConsent(kind)
                    if kind == .historySync {
                        await self.history.applySync(.removeRemoteCopies(localDevice: self.cloud.localDevice))
                    }
                    if kind == .cloudAudio, self.model.settings.serviceRoute == .cloud {
                        self.applyRoute(.userChose(.byok))
                    }
                    if kind == .privacy {
                        await account.signOut()
                        return
                    }
                } catch {
                    self.cloud.notice = error.localizedDescription
                }
                self.refresh()
            }
        }
        cloud.onInspectLegal = { [weak self] kind in
            self?.inspectLegal(kind)
        }
        cloud.onChooseRoute = { [weak self] route in
            guard let self else { return }
            applyRoute(.userChose(route))
            if route == .cloud, cloud.signedIn {
                Task {
                    let granted = await self.requireConsent(.cloudAudio)
                    if !granted { self.applyRoute(.userChose(.byok)) }
                }
            }
        }
        cloud.onFinishWizard = { [weak self] dictionaryOn, historyOn in
            guard let self, let user = cloud.account?.userID else { return }
            cloud.showMergeWizard = false
            defaults.set(dictionaryOn, forKey: dictionaryKey(user))
            syncDictionaryFlag()
            Task {
                if historyOn { await self.setHistorySync(true, removeCopies: false) }
                await self.engine?.syncNow(.signIn)
            }
        }
        cloud.onResolveOverCapacity = { [weak self] keepNewest in
            guard let self else { return }
            cloud.overCapacityCount = nil
            if keepNewest { keepNewestEnabledOnly() }
        }
        cloud.onAnswerConsent = { [weak self] in self?.answerConsent($0) }
        cloud.onRetryConsentText = { [weak self] in self?.loadConsentText() }
        cloud.onRetentionOff = { [weak self] deleteCloud in
            guard let self else { return }
            cloud.confirmRetentionOff = false
            if deleteCloud { Task { await self.setHistorySync(false, removeCopies: true) } }
        }
        cloud.onLoadUsage = { [weak self] period in
            guard let self, cloud.signedIn else { return }
            cloud.usagePeriod = period
            cloud.usageLoading = true
            cloud.usageError = nil
            Task {
                defer { self.cloud.usageLoading = false }
                do {
                    self.cloud.usageReport = try await self.client.usage(period)
                } catch {
                    self.cloud.usageError = (CloudErrorMapping.dictationError(error) as? DictationError)?
                        .description(in: self.model.settings.interfaceLanguage)
                        ?? self.model.settings.interfaceLanguage.text("无法加载用量数据。", "Unable to load usage data.")
                }
            }
        }
        cloud.onRefresh = { [weak self] in
            self?.refresh()
            if let engine = self?.engine { Task { await engine.syncNow(.manual) } }
        }
    }

    private func restoreCloudHistoryAfterArchiveRebuild() async {
        guard let historySync else { return }
        do {
            guard await requireConsent(.historySync) else { return }
            try await historySync.enable(restoreOwnHistory: true)
            await engine?.syncNow(.manual)
        } catch {
            cloud.notice = (CloudErrorMapping.dictationError(error) as? DictationError)?.description(in: model.settings.interfaceLanguage)
                ?? error.localizedDescription
        }
        refresh()
    }

    private func setHistorySync(_ enabled: Bool, removeCopies: Bool) async {
        guard let historySync else { return }
        do {
            if enabled {
                guard await requireConsent(.historySync) else { return }
                try await historySync.enable()
                await engine?.syncNow(.manual)
            } else {
                try await historySync.disable(removeOtherDevices: removeCopies)
            }
        } catch {
            cloud.notice = (CloudErrorMapping.dictationError(error) as? DictationError)?.description(in: model.settings.interfaceLanguage)
                ?? error.localizedDescription
        }
        refresh()
    }

    public static func signInMessage(_ error: Error, _ l: InterfaceLanguage) -> String {
        switch (error as? CloudClientError)?.code {
        case "invite_required":
            return l.text("此邮箱尚未被邀请，请联系管理员。", "This email has not been invited. Contact the administrator.")
        case "account_disabled":
            return DictationError.accountDisabled.description(in: l)
        case "rate_limited":
            return l.text("请求过于频繁，请稍后再试。", "Too many attempts. Try again later.")
        case "invalid_request":
            return l.text("邮箱或验证码格式不正确。", "Check the email address or code.")
        case "unauthorized", "invalid_code", "code_expired":
            return l.text("验证码错误或已过期。", "The code is wrong or has expired.")
        case "upgrade_required":
            return DictationError.upgradeRequired.description(in: l)
        default:
            if let api = (error as? CloudClientError)?.apiError, let message = api.message { return message }
            return (CloudErrorMapping.dictationError(error) as? DictationError)?.description(in: l)
                ?? l.text("登录失败，请稍后重试。", "Sign-in failed. Try again later.")
        }
    }
}
