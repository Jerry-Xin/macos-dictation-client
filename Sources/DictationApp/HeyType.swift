import AppKit
import AppleProvider
import AppUI
import AudioCapture
import Carbon
import Combine
import DictationContracts
import GoogleProvider
import HeyTypeCloud
import LocalData
import MacIntegration
import OpenAIProvider
import QwenProvider
import OSLog
import SessionCore
import ServiceManagement
import SwiftUI
import ZipformerProvider

@main enum HeyType {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let storage = LocalSettings()
    private let deviceInfo = MacDeviceInfo()
    private lazy var deviceIdentity: DeviceIdentity = {
        if let url = CloudPaths.deviceFile,
           let identity = try? FileDeviceIdentityStore(url: url).loadOrCreate() {
            return identity
        }
        return DeviceIdentity()
    }()
    private lazy var dictionary: DictionaryStore = {
        let url = CloudPaths.dictionaryFile
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("heytype-fallback-terms.json")
        return DictionaryStore(url: url, deviceID: deviceIdentity.id)
    }()
    private lazy var snippets: SnippetsStore = {
        let url = CloudPaths.snippetsFile
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("heytype-fallback-snippets.json")
        return SnippetsStore(url: url, deviceID: deviceIdentity.id)
    }()
    private lazy var history = HistoryController(model: preferences, localDevice: deviceIdentity.id)
    private lazy var cloudClient: (client: CloudClient, server: CloudServerAddress) = {
        let resolved = MacCloudServer.resolve()
        let identity = deviceIdentity
        let info = deviceInfo
        let transport = CloudTransport(baseURL: resolved.url, clientHeader: info.clientHeader)
        let session = AccountSession(
            transport: transport,
            store: storage.sessionStore(),
            deviceInfo: { info.cloudDevice(identity) }
        )
        return (CloudClient(transport: transport, account: session), resolved)
    }()
    private lazy var cloudCoordinator = CloudCoordinator(
        model: preferences,
        client: cloudClient.client,
        history: history,
        dictionary: dictionary,
        snippets: snippets,
        clipboardKeyStore: storage.clipboardKeyStore(),
        temporaryPairingStore: storage.temporaryPairingStore(),
        deviceInfo: deviceInfo,
        enableLiveClipboardWatcher: true,
        syncRoot: CloudPaths.syncRoot,
        server: cloudClient.server,
        hasAnyKey: { [storage] in ProviderID.allCases.contains { storage.hasKey($0) } }
    )
    private var learnedIDs = [UUID]()
    private var lastSettingsPage: WorkspacePage = .general
    private let recorder = MacAudioRecorder()
    private let hotkey = MacHotkeyMonitor()
    private let textTarget = MacTextTargeting()
    private let mediaDucker = MacMediaDucker()
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "app")
    private let dictionaryLogger = Logger(subsystem: "com.jerryxin.voicedraft", category: "dictionary")
    private lazy var httpTransport: HTTPTransport = URLSessionHTTPTransport.make(gate: .shared)
    private lazy var wsConnector: RealtimeConnector = URLSessionRealtimeSocket.connector(gate: .shared)
    private lazy var googleRealtime = GoogleRealtimeProvider(connector: wsConnector, transport: httpTransport, gate: .shared)
    private lazy var openAIRealtime = OpenAIRealtimeProvider(connector: wsConnector, transport: httpTransport, gate: .shared)
    private lazy var qwenRealtime = QwenRealtimeProvider(connector: wsConnector, transport: httpTransport, gate: .shared)
    private lazy var byokRealtimeProviders: [ProviderID: any RealtimeSpeechProvider] = [
        .google: googleRealtime,
        .openAI: openAIRealtime,
        .qwen: qwenRealtime,
    ]
    private lazy var byokTextProviders: [ProviderID: any TextTaskProvider] = [
        .google: googleRealtime,
        .openAI: openAIRealtime,
        .qwen: qwenRealtime,
    ]
    private lazy var services: [any SpeechProvider & CorrectionProvider] = {
        [GoogleSpeechProvider(), OpenAISpeechProvider(), QwenSpeechProvider { [weak preferences] in
            preferences?.settings.qwenEndpoint
        }]
    }()
    private let appleOffline = AppleSpeechProvider()
    private let zipformerOffline = ZipformerSpeechProvider()
    private let appleRealtimeOffline = AppleRealtimeProvider()
    private let zipformerRealtimeOffline = ZipformerRealtimeProvider()
    private let zipformerManager = ZipformerModelManager.shared
    private var zipformerCancellable: AnyCancellable?
    private lazy var offlineService = OfflineSessionService(
        provider: appleOffline,
        zipformerProvider: zipformerOffline,
        realtimeProvider: appleRealtimeOffline,
        zipformerRealtimeProvider: zipformerRealtimeOffline,
        isZipformerInstalled: { ZipformerModelStore.isInstalled() },
        isOnline: { AppleNetworkReachability.shared.isOnline },
        canProcessOffline: { [appleOffline] mode in appleOffline.canProcessOffline(mode: mode) },
        canProcessZipformerOffline: { [zipformerOffline] mode in zipformerOffline.canProcessOffline(mode: mode) },
        isFallbackEligible: { error in AppleNetworkReachability.isFallbackEligible(error) }
    )
    private lazy var learning = CorrectionController(
        model: preferences,
        history: history,
        learner: CorrectionLearner(providers: services),
        cloud: { [weak self] in self?.cloudCoordinator.learnerCloud },
        isOffline: { [weak preferences] in
            preferences?.settings.pureOfflineMode == true
                || preferences?.settings.serviceRoute == .offline
                || (preferences?.settings.offlineFallback == true && !AppleNetworkReachability.shared.isOnline)
        },
        loadKey: { [storage] in try storage.loadKey($0) }
    )
    private lazy var commandBar = CommandBarController(
        textTarget: textTarget,
        settingsProvider: { [weak self] in self?.preferences.settings ?? DictationSettings() },
        snippetsProvider: { [weak self] in self?.preferences.snippetEntries ?? [] },
        isAvailableProvider: { [weak self] in self?.isTextCommandBarAvailable() ?? false },
        runner: { [weak self] request, onText in
            guard let self else { throw DictationError.unsupportedMode }
            return try await self.runTextTask(request, onText: onText)
        }
    )
    private var learnedAdditions: [DictionaryAddition] = []
    private var learnedTerms: [String] { learnedAdditions.map(\.term) }
    private var dismissLearnedTermTask: Task<Void, Never>?
    private var hotkeyStarted = false
    private var hotkeyStartFailureReported = false
    private var shortcutHealthEvaluator = MacShortcutHealthEvaluator()
    private var shortcutProbeTask: Task<Void, Never>?
    private var microphonePromptActive = false
    private var accessibilityRequested = false
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var statusPanel: RecordingPanel?
    private let hudModel = SessionHUDModel()
    private var hudContent: NSHostingView<SessionHUDView>?
    private var hudLanguage: InterfaceLanguage?
    private var hudScreen: NSScreen?
    private var permissionTimer: Timer?
    private var meterTimer: Timer?
    private var wasRecording = false
    private var previousSettings: DictationSettings?
    private var writebackTestTask: Task<Void, Never>?
    private var writebackTestDelivering = false

    private lazy var preferences: PreferencesModel = {
        var loaded = storage.load()
        if dictionary.migrate(from: loaded) {
            dictionary.project(into: &loaded)
            storage.save(loaded)
        }
        return PreferencesModel(settings: loaded, localDevice: deviceIdentity.id, dictionary: dictionary, snippets: snippets)
    }()
    private lazy var coordinator = SessionCoordinator(
        recorder: recorder,
        target: textTarget,
        providers: services,
        realtimeProviders: byokRealtimeProviders,
        maximumDuration: MacAudioRecorder.maximumDuration,
        accessibilityAllowed: { MacHotkeyMonitor.isTrusted },
        cloud: cloudCoordinator.sessionService,
        offline: offlineService,
        keyForProvider: { [storage] provider in try storage.loadKey(provider) }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        NetworkGate.shared.isBlocked = preferences.settings.pureOfflineMode
        mediaDucker.recoverIfNeeded()
        AppleNetworkReachability.shared.start()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        logger.notice("launch version=\(version, privacy: .public) microphone=\(MacAudioRecorder.isMicrophoneAuthorized, privacy: .public) accessibility=\(MacHotkeyMonitor.isTrusted, privacy: .public)")
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = HeyTypeStatusIcon.idle
        item.button?.toolTip = AppVersion.productName
        statusItem = item

        recorder.onInterruption = { [weak self] in self?.coordinator.interruptRecording() }
        bindPreferences()
        coordinator.onChange = { [weak self] in self?.updateSession($0) }
        coordinator.onArchive = { [weak self] in self?.history.enqueue($0) }
        coordinator.onFailure = { [weak self] in self?.cloudCoordinator.handleFailure($0) }
        history.onFailure = { [weak self] in self?.cloudCoordinator.handleFailure($0) }
        cloudCoordinator.onAccountChange = { [weak self] in self?.rebuildMenu() }
        cloudCoordinator.onPresentPrompt = { [weak self] in self?.ensureWindowVisible() }
        cloudCoordinator.onServerChanged = { [weak self] in self?.relaunch() }
        applySettings(preferences.settings)
        refreshOfflineCacheSize()
        preferences.zipformerState = zipformerManager.state
        zipformerCancellable = zipformerManager.$state.sink { [weak self] newState in
            self?.preferences.zipformerState = newState
        }
        history.enqueue()
        refreshPermissions()
        refreshCredentials()
        cloudCoordinator.start()
        rebuildMenu()
        rebuildMainMenu()
        permissionTimer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(refreshPermissions), userInfo: nil, repeats: true)

        let hasCloudSession = (try? storage.sessionStore().load()) != nil
        let isOfflineChosen = preferences.settings.serviceRoute == .offline
        openPage((preferences.configuredProviders.isEmpty && !hasCloudSession && !isOfflineChosen) ? .connection : .home)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { openPage(.home) }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        meterTimer?.invalidate()
        writebackTestTask?.cancel()
        dismissLearnedTermTask?.cancel()
        commandBar.close(discardAnchor: true)
        mediaDucker.restore()
        cancelLearning()
        cloudCoordinator.stop()
        hotkey.stop()
        coordinator.cancel()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Let an in-flight paste finish its clipboard restoration.
        if coordinator.snapshot.phase == .delivering || writebackTestDelivering { return .terminateCancel }
        coordinator.cancel()
        if history.busy {
            history.flush { sender.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
        return .terminateNow
    }

    private func bindPreferences() {
        preferences.onSettingsChange = { [weak self] settings in
            guard let self else { return }
            let retentionChanged = previousSettings?.historyRetention != settings.historyRetention
            let languageChanged = previousSettings?.interfaceLanguage != settings.interfaceLanguage
            storage.save(settings)
            applySettings(settings)
            if retentionChanged {
                history.enqueue()
                if settings.historyRetention == .disabled {
                    cloudCoordinator.noteRetentionDisabledIfSynced()
                }
            }
            if languageChanged { rebuildMainMenu() }
            rebuildMenu()
        }
        preferences.onSaveKey = { [weak self] key, provider in
            guard let self else { return false }
            do {
                try storage.saveKey(key, for: provider)
                if preferences.settings.correction.engine.provider == provider { cancelLearning() }
                coordinator.invalidatePreparedCredential(for: provider)
                refreshCredentials()
                preferences.credentialMessage = nil
                return true
            } catch {
                preferences.credentialMessage = error.localizedDescription
                return false
            }
        }
        preferences.onRemoveKey = { [weak self] provider in
            guard let self else { return }
            do {
                try storage.removeKey(provider)
                if preferences.settings.correction.engine.provider == provider { cancelLearning() }
                coordinator.invalidatePreparedCredential(for: provider)
                refreshCredentials()
                cloudCoordinator.keyRemoved(provider)
                preferences.credentialMessage = nil
            } catch {
                preferences.credentialMessage = error.localizedDescription
            }
        }
        preferences.onRequestMicrophone = { [weak self] in
            guard let self else { return }
            preferences.microphonePermission.perform(
                request: requestMicrophone, openSettings: { self.openSystemSettings("Privacy_Microphone") }
            )
        }
        preferences.onRequestAccessibility = { [weak self] in self?.requestAccessibility() }
        preferences.onOpenAccessibilitySettings = { [weak self] in self?.openSystemSettings("Privacy_Accessibility") }
        preferences.onOpenInputMonitoringSettings = { [weak self] in
            _ = MacHotkeyMonitor.requestInputMonitoring()
            self?.openSystemSettings("Privacy_ListenEvent")
        }
        preferences.onOpenApplicationsFolder = {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
        }
        preferences.onActivateProcess = { pid in
            _ = NSRunningApplication(processIdentifier: pid)?.activate()
        }
        preferences.onRetryShortcutMonitor = { [weak self] in
            guard let self else { return }
            self.hotkey.stop()
            self.hotkeyStarted = false
            self.hotkeyStartFailureReported = false
            self.refreshPermissions()
        }
        preferences.onToggleShortcutSignalProbe = { [weak self] in self?.toggleShortcutSignalProbe() }
        preferences.onStopShortcutSignalProbe = { [weak self] in self?.stopShortcutSignalProbe(clearMessage: false) }
        preferences.onTestWriteback = { [weak self] in self?.testWriteback() }
        preferences.onTestConnection = { [weak self] provider in self?.testBYOKConnection(provider) }
        preferences.onOpenCommandBar = { [weak self] in self?.commandBar.toggle() }
        preferences.onCaptureShortcut = { [weak self] capturing in
            if capturing { self?.stopShortcutSignalProbe(clearMessage: true) }
            self?.hotkey.isCapturingShortcut = capturing
        }
        preferences.onSetLoginEnabled = { [weak self] in self?.setLoginEnabled($0) }
        learning.onAdded = { [weak self] in self?.showLearnedTerm($0, ids: $1) }
        preferences.onStartMode = { [weak self] in self?.performToggle(mode: $0) }
        preferences.onCheckUpdates = { [weak self] in self?.checkForUpdates() }
        preferences.onClearOfflineCache = { [weak self] in
            Task {
                await AppleOfflineCacheStore.purgeAll()
                await MainActor.run { self?.refreshOfflineCacheSize() }
            }
        }
        preferences.onDownloadZipformer = { [weak self] in
            self?.zipformerManager.startDownload()
        }
        preferences.onCancelZipformerDownload = { [weak self] in
            self?.zipformerManager.cancelDownload()
        }
        preferences.onDeleteZipformer = { [weak self] in
            Task { await self?.zipformerManager.deleteModel() }
        }
        preferences.onRetryHistory = { [weak self] id, provider, mode in
            guard let self else { return }
            guard coordinator.prepareHistoryRetry(for: id) else { return }
            guard let service = services.first(where: { $0.id == provider }) else { return }
            history.retry(id, using: service, mode: mode) { [storage] in try storage.loadKey(provider) }
        }
        preferences.onRetryHistoryCloud = { [weak self] id, mode in
            guard let self else { return }
            guard coordinator.prepareHistoryRetry(for: id) else { return }
            let cloud = cloudCoordinator.sessionService
            let resolver = ServiceResolution.resolver(
                providers: services,
                keyForProvider: { [storage] in try storage.loadKey($0) },
                cloud: cloud,
                offline: offlineService
            )
            history.retry(id, mode: mode, resolver: { settings in
                var cloudSettings = settings
                cloudSettings.serviceRoute = .cloud
                return try await resolver(cloudSettings)
            }, cloudService: cloud)
        }
        preferences.onRetryHistoryOffline = { [weak self] id, mode in
            guard let self else { return }
            guard coordinator.prepareHistoryRetry(for: id) else { return }
            let apple = appleOffline
            history.retry(id, mode: mode, resolver: { settings in
                guard apple.canProcessOffline(mode: mode) else { throw DictationError.offlineUnsupportedMode }
                return SessionCredential(provider: apple, credential: OfflineSessionService.credential,
                                         route: .offline, historyProvider: settings.provider)
            })
        }
        preferences.onRetryHistoryZipformer = { [weak self] id, mode in
            guard let self else { return }
            guard coordinator.prepareHistoryRetry(for: id) else { return }
            let zf = zipformerOffline
            history.retry(id, mode: mode, resolver: { settings in
                guard zf.canProcessOffline(mode: mode) else { throw DictationError.offlineUnsupportedMode }
                guard ZipformerModelStore.isInstalled() else { throw DictationError.offlineModelNotInstalled }
                return SessionCredential(provider: zf, credential: ZipformerSpeechProvider.sentinelCredential,
                                         route: .offline, historyProvider: settings.provider)
            })
        }
    }

    private func applySettings(_ settings: DictationSettings) {
        NetworkGate.shared.isBlocked = settings.pureOfflineMode
        if previousSettings?.shortcuts != settings.shortcuts { hotkey.bindings = settings.shortcuts }
        hotkey.triggerGesture = settings.triggerGesture
        hotkey.commandBarShortcut = settings.commandBarShortcut ?? MacHotkeyMonitor.defaultCommandBarShortcut
        if !settings.duckMediaOnRecord {
            mediaDucker.restore()
        }
        if settings.pureOfflineMode {
            commandBar.close(discardAnchor: true)
        }
        cloudCoordinator.settingsDidUpdate(settings)
        if previousSettings?.appearance != settings.appearance {
            switch settings.appearance {
            case .system: NSApp.appearance = nil
            case .light: NSApp.appearance = NSAppearance(named: .aqua)
            case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
            }
        }
        if previousSettings?.showInDock != settings.showInDock {
            NSApp.setActivationPolicy(settings.showInDock ? .regular : .accessory)
        }
        textTarget.observationSeconds = settings.observationSeconds
        if previousSettings?.learnDictionaryCorrections != settings.learnDictionaryCorrections ||
            previousSettings?.correction != settings.correction ||
            previousSettings?.savesSubmission != settings.savesSubmission {
            cancelLearning()
            if settings.observesSubmission {
                textTarget.onSubmission = { [weak self] original, edited, ids, action in
                    self?.learning.submitted(original: original, edited: edited, ids: ids, action: action)
                }
            } else { textTarget.onSubmission = nil }
            if !settings.learnDictionaryCorrections { dismissLearnedTerm() }
            dictionaryLogger.notice("correction learning enabled=\(settings.learnDictionaryCorrections, privacy: .public)")
        }
        if learnedTerms.contains(where: { !settings.vocabulary.contains($0) }) { dismissLearnedTerm() }
        if settings.serviceRoute != .offline, !settings.offlineFallback, AppleOfflineCacheStore.diskUsageBytes() > 0 {
            Task {
                await AppleOfflineCacheStore.purgeAll()
                await MainActor.run { [weak self] in self?.refreshOfflineCacheSize() }
            }
        }
        let zipformerMayRun = (settings.serviceRoute == .offline && settings.offlineEngine == .zipformer)
            || (settings.offlineFallback && settings.offlineEngine == .zipformer)
        if !zipformerMayRun {
            Task { await ZipformerRuntime.shared.unloadNow(reason: "settings_disabled") }
        }
        previousSettings = settings
    }

    private func refreshOfflineCacheSize() {
        let bytes = AppleOfflineCacheStore.diskUsageBytes()
        if preferences.offlineCacheBytes != bytes {
            preferences.offlineCacheBytes = bytes
        }
    }

    private func cancelLearning() {
        textTarget.stopObservingCorrection()
        learning.cancel()
    }

    private func showLearnedTerm(_ additions: [DictionaryAddition], ids: [UUID]) {
        guard !additions.isEmpty else { return }
        guard coordinator.snapshot.phase == .idle else {
            for addition in additions { dictionary.releaseHold(addition.localID) }
            cloudCoordinator.scheduleSync()
            return
        }
        dismissLearnedTerm()
        learnedIDs = ids
        learnedAdditions = additions
        showPanel(coordinator.snapshot)
        dismissLearnedTermTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.dismissLearnedTerm()
        }
    }

    private func undoLearnedTerm(_ terms: [String]) {
        let additions = learnedAdditions
        guard !additions.isEmpty, additions.map(\.term) == terms else { return }
        dismissLearnedTerm(releasingHold: false)
        for addition in additions.reversed() { dictionary.undo(addition) }
        preferences.syncDictionaryFromStore()
        if preferences.settings.savesSubmission { history.enqueue(.learning(learnedIDs, "undone", nil)) }
        dictionaryLogger.notice("learned correction undone")
    }

    private func dismissLearnedTerm(releasingHold: Bool = true) {
        dismissLearnedTermTask?.cancel()
        dismissLearnedTermTask = nil
        let additions = learnedAdditions
        guard !additions.isEmpty else { return }
        learnedAdditions = []
        statusPanel?.orderOut(nil)
        if releasingHold {
            for addition in additions { dictionary.releaseHold(addition.localID) }
            cloudCoordinator.scheduleSync()
        }
    }

    private func setLoginEnabled(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() }
            else { try service.unregister() }
            preferences.loginMessage = nil
        } catch {
            preferences.loginMessage = error.localizedDescription
        }
        refreshLoginStatus()
    }

    private func refreshLoginStatus() {
        let status = SMAppService.mainApp.status
        let enabled = status == .enabled || status == .requiresApproval
        if preferences.loginEnabled != enabled { preferences.loginEnabled = enabled }
        if status == .requiresApproval {
            let message = preferences.settings.interfaceLanguage.text(
                "请在系统设置的「登录项」中允许 HeyType。",
                "Allow HeyType in Login Items in System Settings."
            )
            if preferences.loginMessage != message { preferences.loginMessage = message }
        }
    }

    private func refreshCredentials() {
        preferences.configuredProviders = Set(ProviderID.allCases.filter { storage.hasKey($0) })
    }

    @objc private func refreshPermissions() {
        let microphone = MacAudioRecorder.microphonePermission
        let accessibilityAllowed = MacHotkeyMonitor.isTrusted
        if accessibilityAllowed { textTarget.prepareForegroundAccessibility() }
        if accessibilityAllowed { accessibilityRequested = false }
        let accessibility = PermissionStep.accessibility(trusted: accessibilityAllowed, requested: accessibilityRequested)
        if preferences.microphonePermission != microphone {
            logger.notice("microphone permission changed allowed=\(microphone == .allowed, privacy: .public)")
            preferences.microphonePermission = microphone
        }
        if preferences.accessibilityPermission != accessibility {
            logger.notice("Accessibility permission changed allowed=\(accessibilityAllowed, privacy: .public)")
            preferences.accessibilityPermission = accessibility
            if !accessibilityAllowed { textTarget.stopObservingCorrection() }
        }
        if settingsWindow?.isVisible == true { refreshWindowServices() }
        if accessibilityAllowed, hotkeyStarted, !hotkey.ensureHealthyIfStarted() {
            logger.notice("global shortcut monitor Mach port invalidated; recreating event tap")
            hotkey.stop()
            hotkeyStarted = false
        }
        if accessibilityAllowed, !hotkeyStarted {
            hotkeyStarted = hotkey.start(
                onToggle: { [weak self] mode in self?.performToggle(mode: mode) },
                onStartHold: { [weak self] mode in self?.performStartHold(mode: mode) },
                onStopHold: { [weak self] _ in self?.coordinator.stopHold() },
                onCommandBar: { [weak self] in self?.commandBar.toggle() },
                onCancel: { [weak self] in
                    if self?.commandBar.isOpen == true {
                        self?.commandBar.close(discardAnchor: true)
                    } else {
                        self?.coordinator.cancel()
                    }
                }
            )
            if hotkeyStarted {
                logger.notice("global shortcut monitor started")
                hotkeyStartFailureReported = false
            } else if !hotkeyStartFailureReported {
                logger.error("global shortcut monitor failed to start (inputMonitoring=\(MacHotkeyMonitor.isInputMonitoringAllowed, privacy: .public))")
                hotkeyStartFailureReported = true
            }
        } else if !accessibilityAllowed, hotkeyStarted {
            stopShortcutSignalProbe(clearMessage: true)
            hotkey.stop()
            hotkeyStarted = false
        }

        let tapHealthy = accessibilityAllowed && hotkeyStarted && hotkey.isEventTapHealthy
        if preferences.shortcutTapHealthy != tapHealthy {
            preferences.shortcutTapHealthy = tapHealthy
        }
        let issue = shortcutHealthEvaluator.evaluate(
            bundlePath: Bundle.main.bundleURL.path,
            accessibilityTrusted: accessibilityAllowed,
            eventTapHealthy: tapHealthy,
            inputMonitoringAllowed: MacHotkeyMonitor.isInputMonitoringAllowed,
            secureInputEnabled: IsSecureEventInputEnabled(),
            isOwnAppFrontmost: NSApp.isActive,
            isWorkspaceVisible: settingsWindow?.isVisible == true,
            now: ProcessInfo.processInfo.systemUptime
        )
        if preferences.shortcutBlockingIssue != issue {
            if let issue {
                logger.notice("shortcut health blocking issue detected: \(String(describing: issue), privacy: .public)")
            }
            preferences.shortcutBlockingIssue = issue
        }
    }

    private func toggleShortcutSignalProbe() {
        if preferences.shortcutSignalProbeActive {
            stopShortcutSignalProbe(clearMessage: true)
            return
        }
        stopShortcutSignalProbe(clearMessage: true)
        preferences.shortcutSignalProbeActive = true
        hotkey.diagnosticProbeReceiver = { [weak self] type, keyCode, flags in
            guard let self else { return false }
            if type == .keyDown, keyCode == UInt16(kVK_Escape) {
                self.stopShortcutSignalProbe(clearMessage: true)
                return true
            }
            if let obs = MacShortcutHealthEvaluator.classifyProbeEvent(type: type, keyCode: keyCode, flags: flags) {
                let l = self.preferences.settings.interfaceLanguage
                switch obs {
                case .receivedFunctionSignal(let summary):
                    self.preferences.shortcutSignalProbeIsWarning = false
                    self.preferences.shortcutSignalProbeMessage = l.text(
                        "✅ 已成功收到系统 Fn 按键信号（\(summary)）！键盘硬件与全局热键监听均正常。",
                        "✅ Received system Fn signal (\(summary))! Both your keyboard and the global shortcut listener are working properly."
                    )
                case .receivedBareKeyWithoutFunction(let keyLabel):
                    self.preferences.shortcutSignalProbeIsWarning = true
                    self.preferences.shortcutSignalProbeMessage = l.text(
                        "⚠️ 仅收到普通键「\(keyLabel)」，未收到任何 Fn 信号！若你刚才按住了外接键盘的 Fn 键，说明该键盘的 Fn 仅在键盘硬件内部生效、不会发给 macOS。请点击下方「一键改为右 Option（推荐）」或改绑 Option / Ctrl 组合键。",
                        "⚠️ Received bare '\(keyLabel)' without any Fn flag! If you were holding Fn on an external keyboard, its Fn key operates inside keyboard firmware only and is never sent to macOS. Click 'Switch to Right Option' below or use an Option/Ctrl chord."
                    )
                case .receivedNonFunctionShortcut(let summary):
                    self.preferences.shortcutSignalProbeIsWarning = false
                    self.preferences.shortcutSignalProbeMessage = l.text(
                        "✅ 已成功收到按键信号「\(summary)」，全局热键监听工作正常。",
                        "✅ Received shortcut signal '\(summary)' — global shortcut listener is working properly."
                    )
                }
                self.stopShortcutSignalProbe(clearMessage: false)
                return true
            }
            return type == .keyDown || type == .keyUp
        }
        shortcutProbeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled, self.preferences.shortcutSignalProbeActive else { return }
            let l = self.preferences.settings.interfaceLanguage
            self.preferences.shortcutSignalProbeIsWarning = true
            self.preferences.shortcutSignalProbeMessage = l.text(
                "⚠️ 5 秒内未收到任何按键信号：1) 若使用外接机械键盘，其 Fn 键通常只切键盘硬件层、不会发给 macOS，建议点击下方「一键改为右 Option（推荐）」；2) 若使用 Mac 自带键盘，请检查「系统设置 → 键盘 → 键盘快捷键 → 修饰键」中 🌐(Fn) 键是否被设为“无操作”，或被 Karabiner 等改键软件拦截。",
                "⚠️ No key signal received in 5 seconds: 1) External mechanical keyboards usually handle Fn inside firmware without sending it to macOS — click 'Switch to Right Option' below; 2) On a built-in Mac keyboard, check System Settings → Keyboard → Modifier Keys to ensure Globe/Fn isn't set to 'No Action' or intercepted by Karabiner."
            )
            self.stopShortcutSignalProbe(clearMessage: false)
        }
    }

    private func stopShortcutSignalProbe(clearMessage: Bool) {
        shortcutProbeTask?.cancel()
        shortcutProbeTask = nil
        hotkey.diagnosticProbeReceiver = nil
        if preferences.shortcutSignalProbeActive {
            preferences.shortcutSignalProbeActive = false
        }
        if clearMessage {
            preferences.shortcutSignalProbeMessage = nil
            preferences.shortcutSignalProbeIsWarning = false
        }
    }

    @objc private func toggleRecording() { performToggle(mode: nil) }

    private func performToggle(mode: DictationMode?) {
        defer { hotkey.isRecordingActive = coordinator.snapshot.phase == .recording }
        guard writebackTestTask == nil else { return }
        if commandBar.isOpen {
            commandBar.close(discardAnchor: true)
        }
        if coordinator.snapshot.phase == .recording {
            coordinator.toggle(settings: preferences.settings)
            return
        }
        guard coordinator.snapshot.phase != .processing, coordinator.snapshot.phase != .delivering else { return }
        if !MacAudioRecorder.isMicrophoneAuthorized {
            logger.notice("recording shortcut blocked: microphone permission missing")
            if MacAudioRecorder.microphonePermission == .request { requestMicrophone() }
            else { openPage(.audio) }
            return
        }
        var settings = preferences.settings
        if let mode { settings.mode = mode }
        recorder.preferredInputDeviceID = settings.microphoneID
        coordinator.toggle(settings: settings)
    }

    private func performStartHold(mode: DictationMode?) {
        defer { hotkey.isRecordingActive = coordinator.snapshot.phase == .recording }
        guard writebackTestTask == nil else { return }
        if commandBar.isOpen {
            commandBar.close(discardAnchor: true)
        }
        guard coordinator.snapshot.phase != .recording,
              coordinator.snapshot.phase != .processing,
              coordinator.snapshot.phase != .delivering else { return }
        if !MacAudioRecorder.isMicrophoneAuthorized {
            logger.notice("hold shortcut blocked: microphone permission missing")
            if MacAudioRecorder.microphonePermission == .request { requestMicrophone() }
            else { openPage(.audio) }
            return
        }
        let settings = preferences.settings
        recorder.preferredInputDeviceID = settings.microphoneID
        coordinator.startHold(mode: mode, settings: settings)
    }

    private func isTextCommandBarAvailable() -> Bool {
        let settings = preferences.settings
        guard !settings.pureOfflineMode else { return false }
        switch settings.serviceRoute {
        case .cloud:
            return preferences.cloud.signedIn && preferences.cloud.textTasksAvailable
        case .byok:
            return storage.hasKey(settings.provider)
        case .offline:
            return false
        }
    }

    private func runTextTask(
        _ request: TextTaskRequest,
        onText: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        let settings = preferences.settings
        if settings.pureOfflineMode {
            throw DictationError.offlineUnsupportedMode
        }
        if settings.serviceRoute == .cloud {
            guard preferences.cloud.signedIn else { throw DictationError.signInRequired }
            let token = try await cloudCoordinator.sessionService.token()
            return try await cloudCoordinator.textTaskProvider.run(request, credential: token, onText: onText)
        }
        guard settings.serviceRoute == .byok,
              let provider = byokTextProviders[settings.provider] else {
            throw DictationError.offlineUnsupportedMode
        }
        guard let key = try storage.loadKey(settings.provider), !key.isEmpty else {
            throw DictationError.invalidCredential
        }
        return try await provider.run(request, credential: key, onText: onText)
    }

    private func testBYOKConnection(_ provider: ProviderID) {
        let l = preferences.settings.interfaceLanguage
        guard !preferences.testingConnection else { return }
        guard !preferences.settings.pureOfflineMode else {
            preferences.connectionTestSucceeded = false
            preferences.connectionTestMessage = l.text("单机纯离线已开启，外发网络请求已锁定。", "Pure Offline Mode is locked.")
            return
        }
        guard let key = (try? storage.loadKey(provider)) ?? nil, !key.isEmpty else {
            preferences.connectionTestSucceeded = false
            preferences.connectionTestMessage = l.text("请先保存 \(provider.title) API Key。", "Save your \(provider.title) API key first.")
            return
        }
        if provider == .qwen, preferences.settings.qwenEndpoint == nil {
            preferences.connectionTestSucceeded = false
            preferences.connectionTestMessage = l.text("请先配置有效的百炼业务空间 API URL。", "Configure a valid Bailian workspace URL first.")
            return
        }
        guard let textProvider = byokTextProviders[provider] else { return }

        preferences.testingConnection = true
        preferences.connectionTestMessage = nil
        var probeSettings = preferences.settings
        probeSettings.provider = provider
        let modelID = probeSettings.modelID(provider, .text)

        Task { [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            do {
                let req = try TextTaskRequest(mode: .ask, text: "Reply with the single word OK.", settings: probeSettings)
                _ = try await textProvider.run(req, credential: key) { _ in }
                let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1_000)
                guard let self else { return }
                self.preferences.testingConnection = false
                self.preferences.connectionTestSucceeded = true
                self.preferences.connectionTestMessage = l.text(
                    "连接成功（模型 \(modelID) · 响应 \(ms) ms）",
                    "Connected (model \(modelID) · \(ms) ms)"
                )
            } catch {
                guard let self else { return }
                self.preferences.testingConnection = false
                self.preferences.connectionTestSucceeded = false
                let desc = (error as? DictationError)?.description(in: l) ?? error.localizedDescription
                self.preferences.connectionTestMessage = l.text("连接测试失败：\(desc)", "Connection test failed: \(desc)")
            }
        }
    }

    private func refreshWindowServices() {
        if let page = preferences.settingsPage { lastSettingsPage = page }
        if preferences.settingsPage == .audio {
            let devices = MacAudioRecorder.availableInputDevices()
            if preferences.availableMicrophones != devices { preferences.availableMicrophones = devices }
        }
        if preferences.settingsPage == .general { refreshLoginStatus() }
        if preferences.settingsPage == .connection {
            refreshOfflineCacheSize()
            zipformerManager.refreshState()
        }
    }

    private func updateMeterSampling(recording: Bool) {
        if recording {
            guard meterTimer == nil else { return }
            let timer = Timer(timeInterval: 0.05, target: self, selector: #selector(refreshMeter),
                              userInfo: nil, repeats: true)
            timer.tolerance = 0.01
            RunLoop.main.add(timer, forMode: .common)
            meterTimer = timer
            refreshMeter()
        } else if let meterTimer {
            meterTimer.invalidate()
            self.meterTimer = nil
            hudModel.countdown = nil
            hudModel.level = 0
            if preferences.inputLevel != 0 { preferences.inputLevel = 0 }
        }
    }

    @objc private func refreshMeter() {
        let remaining = coordinator.countdown
        if hudModel.countdown != remaining { hudModel.countdown = remaining }
        coordinator.syncLiveRecorderState()
        if hudModel.isWhispering != recorder.isWhispering {
            hudModel.isWhispering = recorder.isWhispering
            showPanel(coordinator.snapshot)
        }
        let level = recorder.inputLevel
        let displayed = hudModel.level
        let response = level > displayed ? 0.72 : 0.24
        let next = displayed + response * (level - displayed)
        if abs(next - displayed) > 0.003 || (level == 0 && displayed > 0) {
            hudModel.level = next > 0.006 ? next : 0
        }
        if settingsWindow?.isVisible == true, preferences.settingsPage == .audio, preferences.inputLevel != level {
            preferences.inputLevel = level
        }
    }

    private func requestMicrophone() {
        guard !microphonePromptActive else { return }
        microphonePromptActive = true
        Task { [weak self] in
            _ = await MacAudioRecorder.requestMicrophoneAccess()
            guard let self else { return }
            microphonePromptActive = false
            refreshPermissions()
        }
    }

    private func testWriteback() {
        let language = preferences.settings.interfaceLanguage
        if let writebackTestTask {
            if !writebackTestDelivering { writebackTestTask.cancel() }
            return
        }
        guard MacHotkeyMonitor.isTrusted else { return }
        switch coordinator.snapshot.phase {
        case .recording, .processing, .delivering:
            preferences.writebackTestMessage = language.text("请先结束当前听写。", "Finish the current dictation first.")
            return
        default: break
        }

        let sample = language.text("HeyType 写回测试。\n\n第二段文字。", "HeyType writeback test.\n\nSecond paragraph.")
        textTarget.stopObservingCorrection()
        logger.notice("writeback test scheduled")
        preferences.writebackTestRunning = true
        preferences.writebackTestMessage = language.text(
            "请在 10 秒内切到测试编辑器并放好光标。将尝试插入「\(sample)」",
            "Place the cursor in your test editor within 10 seconds. The app will try to insert “\(sample)”"
        )
        writebackTestTask = Task { [weak self] in
            guard let self else { return }
            defer {
                preferences.writebackTestRunning = false
                writebackTestDelivering = false
                writebackTestTask = nil
            }
            do { try await Task.sleep(for: .seconds(10)) } catch {
                preferences.writebackTestMessage = language.text("测试已取消。", "Test canceled.")
                return
            }
            let target = MacTextTargeting()
            guard let anchor = target.capture(includeSelection: false) else {
                preferences.writebackTestMessage = language.text("未检测到前台应用。", "No foreground app was detected.")
                return
            }
            guard anchor.isEditable else {
                preferences.writebackTestMessage = language.text(
                    "未找到可写入的输入框。",
                    "No editable field was found."
                )
                return
            }
            writebackTestDelivering = true
            let result = await target.deliver(sample, to: anchor, replaceSelection: false)
            logger.notice("writeback test result=\(String(describing: result), privacy: .public)")
            switch result {
            case .inserted:
                preferences.writebackTestMessage = language.text("测试文字已写入。", "The test text was inserted.")
            case .pasteRequested:
                preferences.writebackTestMessage = language.text("已发出粘贴指令，请查看测试输入框。", "Paste requested. Check the test field.")
            case .previewRequired:
                preferences.writebackTestMessage = language.text("目标已改变或无法写入。", "The target changed or could not be edited.")
            case .unknown:
                preferences.writebackTestMessage = language.text("请查看目标输入框里的测试结果。", "Check the target field for the test text.")
            }
        }
    }

    private func requestAccessibility() {
        let step = PermissionStep.accessibility(trusted: MacHotkeyMonitor.isTrusted, requested: accessibilityRequested)
        step.perform(request: {
            accessibilityRequested = true
            MacHotkeyMonitor.requestTrust()
        }, openSettings: { openSystemSettings("Privacy_Accessibility") })
        refreshPermissions()
    }

    private func openSystemSettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func showSettings() { openPage(lastSettingsPage) }
    @objc private func showAccount() { openPage(.account) }
    @objc private func showHome() { openPage(.home) }
    @objc private func showHistory() { openPage(.history) }
    @objc private func showDictionary() { openPage(.dictionary); preferences.addingTerm = true }

    private func ensureWindowVisible() {
        if settingsWindow?.isVisible == true {
            NSApp.activate(ignoringOtherApps: true)
            settingsWindow?.makeKeyAndOrderFront(nil)
        } else {
            openPage(preferences.cloud.signedIn ? .home : .account)
        }
    }

    private func openPage(_ page: WorkspacePage) {
        preferences.addingTerm = false
        if WorkspacePage.mainPages.contains(page) {
            preferences.settingsPage = nil
            preferences.page = page
        } else {
            preferences.settingsPage = page
        }
        refreshPermissions()
        refreshWindowServices()
        refreshCredentials()
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 805, height: 605),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
            )
            window.title = AppVersion.productName
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = false
            window.contentMinSize = NSSize(width: 735, height: 530)
            window.isReleasedWhenClosed = false
            preferences.window = window
            window.contentView = NSHostingView(rootView: PreferencesView(model: preferences))
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func rebuildMainMenu() {
        let language = preferences.settings.interfaceLanguage
        let root = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let settings = menuItem(language.text("设置…", "Settings…"), #selector(showSettings))
        settings.keyEquivalent = ","
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        let quit = menuItem(language.text("退出 HeyType", "Quit HeyType"), #selector(quit))
        quit.keyEquivalent = "q"
        appMenu.addItem(quit)
        appItem.submenu = appMenu
        root.addItem(appItem)

        let editTitle = language.text("编辑", "Edit")
        let editItem = NSMenuItem(title: editTitle, action: nil, keyEquivalent: "")
        let edit = NSMenu(title: editTitle)
        edit.addItem(withTitle: language.text("撤销", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: language.text("重做", "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: language.text("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: language.text("复制", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: language.text("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: language.text("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        root.addItem(editItem)
        NSApp.mainMenu = root
    }

    private func rebuildMenu() {
        let snapshot = coordinator.snapshot
        let menu = NSMenu()
        let language = preferences.settings.interfaceLanguage
        if snapshot.phase == .recording {
            menu.addItem(menuItem(language.text("停止录音", "Stop Recording"), #selector(toggleRecording)))
            menu.addItem(menuItem(language.text("取消录音", "Cancel Recording"), #selector(cancelRecording)))
            menu.addItem(.separator())
        } else if (snapshot.needsResultRecovery || snapshot.phase == .preview) && snapshot.result != nil {
            menu.addItem(menuItem(language.text("查看最近成稿", "Show Last Result"), #selector(showLatestResult)))
            menu.addItem(.separator())
        }
        menu.addItem(menuItem(language.text("打开 HeyType 主页", "Open HeyType Home"), #selector(showHome)))
        let cmdLabel = (preferences.settings.commandBarShortcut ?? MacHotkeyMonitor.defaultCommandBarShortcut).label
        let cmdItem = menuItem(language.text("文字指令浮条（\(cmdLabel)）", "Command Bar (\(cmdLabel))"), #selector(toggleCommandBar))
        cmdItem.isEnabled = isTextCommandBarAvailable()
        menu.addItem(cmdItem)
        menu.addItem(menuItem(language.text("显示历史记录", "Show History"), #selector(showHistory)))
        menu.addItem(menuItem(language.text("将词汇添加到词典", "Add a Word…"), #selector(showDictionary)))
        menu.addItem(.separator())

        let pureOfflineItem = menuItem(language.text("单机纯离线隐私锁", "Pure Offline Lock"), #selector(togglePureOfflineMode))
        pureOfflineItem.state = preferences.settings.pureOfflineMode ? .on : .off
        menu.addItem(pureOfflineItem)

        let presetRoot = NSMenuItem(title: language.text("文字整理预设", "Dictation Preset"), action: nil, keyEquivalent: "")
        let presetMenu = NSMenu()
        let nonePreset = menuItem(language.text("默认（不额外结构化）", "Default"), #selector(selectDictationPreset(_:)))
        nonePreset.representedObject = ""
        nonePreset.state = preferences.settings.dictationPreset == nil ? .on : .off
        presetMenu.addItem(nonePreset)
        for preset in [TextPreset.organizePoints, .organizeTodo] {
            let item = menuItem(preset.title(language), #selector(selectDictationPreset(_:)))
            item.representedObject = preset.rawValue
            item.state = preferences.settings.dictationPreset == preset ? .on : .off
            presetMenu.addItem(item)
        }
        presetRoot.submenu = presetMenu
        menu.addItem(presetRoot)

        let dialectRoot = NSMenuItem(title: language.text("方言输出风格", "Dialect Output"), action: nil, keyEquivalent: "")
        let dialectMenu = NSMenu()
        let mandarinItem = menuItem(language.text("标准普通话书面语", "Standard Written Mandarin"), #selector(selectDialectOutput(_:)))
        mandarinItem.representedObject = DialectOutput.mandarin.rawValue
        mandarinItem.state = preferences.settings.dialectOutput == .mandarin ? .on : .off
        dialectMenu.addItem(mandarinItem)
        let preserveItem = menuItem(language.text("保留地道方言词汇", "Preserve Dialect Vocabulary"), #selector(selectDialectOutput(_:)))
        preserveItem.representedObject = DialectOutput.preserve.rawValue
        preserveItem.state = preferences.settings.dialectOutput == .preserve ? .on : .off
        dialectMenu.addItem(preserveItem)
        dialectRoot.submenu = dialectMenu
        menu.addItem(dialectRoot)

        if !preferences.snippetEntries.isEmpty {
            let snippetsRoot = NSMenuItem(title: language.text("复制常用语", "Copy Snippet"), action: nil, keyEquivalent: "")
            let snippetsMenu = NSMenu()
            for entry in preferences.snippetEntries.prefix(15) {
                let preview = String(entry.content.replacingOccurrences(of: "\n", with: " ").prefix(24))
                let item = menuItem("/\(entry.triggerCode) · \(preview)", #selector(copyMenuSnippet(_:)))
                item.representedObject = entry.content
                snippetsMenu.addItem(item)
            }
            snippetsRoot.submenu = snippetsMenu
            menu.addItem(snippetsRoot)
        }

        menu.addItem(.separator())
        let accountLabel = preferences.cloud.account.map { language.text("账号：\($0.email)", "Account: \($0.email)") }
            ?? language.text("账号：未登录", "Account: Not Signed In")
        menu.addItem(menuItem(accountLabel, #selector(showAccount)))
        let settings = menuItem(language.text("设置…", "Settings…"), #selector(showSettings))
        settings.keyEquivalent = ","
        menu.addItem(settings)
        let microphone = NSMenuItem(title: language.text("选择麦克风", "Microphone"), action: nil, keyEquivalent: "")
        let devices = NSMenu()
        devices.delegate = self
        microphone.submenu = devices
        menu.addItem(microphone)
        menu.addItem(.separator())
        let version = NSMenuItem(title: language.text("版本 ", "Version ") + AppVersion().version, action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)
        menu.addItem(menuItem(language.text("检查更新…", "Check for Updates…"), #selector(showUpdate)))
        let quitItem = menuItem(language.text("退出 HeyType", "Quit HeyType"), #selector(quit))
        quitItem.keyEquivalent = "q"
        menu.addItem(quitItem)
        menu.autoenablesItems = false
        statusItem?.menu = menu
    }

    private func menuItem(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let language = preferences.settings.interfaceLanguage
        let names = [MicrophoneDevice(id: "", name: language.text("系统默认", "System Default"))] + MacAudioRecorder.availableInputDevices()
        for device in names {
            let item = menuItem(device.name, #selector(selectMicrophone(_:)))
            item.representedObject = device.id
            item.state = device.id == (preferences.settings.microphoneID ?? "") ? .on : .off
            menu.addItem(item)
        }
    }

    @objc private func selectMicrophone(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        preferences.settings.microphoneID = id.isEmpty ? nil : id
    }

    @objc private func toggleCommandBar() {
        commandBar.toggle()
    }

    @objc private func togglePureOfflineMode() {
        preferences.settings.pureOfflineMode.toggle()
    }

    @objc private func selectDictationPreset(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String else { return }
        preferences.settings.dictationPreset = raw.isEmpty ? nil : TextPreset(rawValue: raw)
    }

    @objc private func selectDialectOutput(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String,
              let choice = DialectOutput(rawValue: raw) else { return }
        preferences.settings.dialectOutput = choice
    }

    @objc private func copyMenuSnippet(_ item: NSMenuItem) {
        guard let content = item.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(content, forType: .string)
    }

    @objc private func cancelRecording() { coordinator.cancel() }

    @objc private func showUpdate() {
        openPage(.version)
        checkForUpdates()
    }

    private func checkForUpdates() {
        guard !preferences.checkingUpdates,
              let url = URL(string: "https://api.github.com/repos/Jerry-Xin/macos-dictation-client/releases") else { return }
        do {
            try NetworkGate.shared.check()
        } catch {
            preferences.updateMessage = preferences.settings.interfaceLanguage.text(
                "单机纯离线模式已开启，已拦截更新检查请求。",
                "Pure Offline Mode is active. Outbound update check was blocked."
            )
            return
        }
        preferences.checkingUpdates = true
        preferences.updateMessage = nil
        Task { [weak self] in
            let result: ReleaseCheck
            do {
                let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
                let (data, response) = try await URLSession.shared.data(for: request)
                result = .result(status: (response as? HTTPURLResponse)?.statusCode ?? 0,
                                 data: data, installed: AppVersion().version)
            } catch { result = .unavailable }
            guard let self else { return }
            preferences.checkingUpdates = false
            preferences.updateMessage = result.message(preferences.settings.interfaceLanguage)
        }
    }

    @objc private func showLatestResult() {
        dismissLearnedTerm()
        showPanel(coordinator.snapshot)
    }
    @objc private func quit() { NSApp.terminate(nil) }

    /// Restarts HeyType: a detached shell waits for this process to exit, then reopens the same bundle.
    private func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$2\"",
                          "heytype-relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        do { try task.run() } catch { logger.error("relaunch failed: \(error.localizedDescription, privacy: .public)") }
        NSApp.terminate(nil)
    }

    private func updateSession(_ snapshot: SessionSnapshot) {
        dismissLearnedTerm()
        hotkey.cancellationEnabled = snapshot.phase != .idle && snapshot.phase != .delivering || commandBar.isOpen
        let recording = snapshot.phase == .recording
        hotkey.isRecordingActive = recording
        if recording, !wasRecording {
            hudScreen = screenUnderPointer()
            mediaDucker.duckIfEnabled(preferences.settings.duckMediaOnRecord)
        } else if !recording, wasRecording {
            mediaDucker.restore()
        }
        if recording != wasRecording, preferences.settings.interactionSounds {
            NSSound(named: NSSound.Name(recording ? "Tink" : "Pop"))?.play()
        }
        wasRecording = recording
        updateMeterSampling(recording: recording)
        statusItem?.button?.image = recording
            ? NSImage(systemSymbolName: "mic.fill", accessibilityDescription: AppVersion.productName)
            : HeyTypeStatusIcon.idle
        rebuildMenu()
        if snapshot.phase == .idle { refreshOfflineCacheSize() }
        let previousContent = statusPanel?.contentView
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        hudModel.transition(to: snapshot, reduceMotion: reduceMotion) { [weak self, weak previousContent] in
            guard let self else { return }
            if snapshot.phase == .idle {
                // A learned term or a manually opened result may have replaced the HUD.
                if statusPanel?.contentView === previousContent {
                    statusPanel?.orderOut(nil)
                }
                hudScreen = nil
            } else {
                showPanel(snapshot)
            }
        }
    }

    private func copyResult() {
        guard let text = coordinator.snapshot.result else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func screenUnderPointer() -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    private func showPanel(_ snapshot: SessionSnapshot) {
        if statusPanel == nil {
            let panel = RecordingPanel(
                contentRect: NSRect(x: 0, y: 0, width: 144, height: 40),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
            )
            panel.isReleasedWhenClosed = false
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            statusPanel = panel
        }
        guard let panel = statusPanel else { return }
        let language = preferences.settings.interfaceLanguage
        let thinking = snapshot.phase == .processing || snapshot.phase == .delivering
        let compact = snapshot.phase == .recording || thinking
        let content: NSView
        let size: NSSize

        if compact {
            if hudContent == nil || hudLanguage != language {
                hudContent = HUDHostingView(rootView: SessionHUDView(
                    model: hudModel, language: language,
                    onStop: { [weak self] in if self?.coordinator.snapshot.phase == .recording { self?.toggleRecording() } },
                    onCancel: { [weak self] in self?.coordinator.cancel() }
                ))
                hudLanguage = language
            }
            guard let hudContent else { return }
            content = hudContent
            size = SessionHUDView.preferredSize(for: hudModel)
        } else if !learnedTerms.isEmpty {
            let terms = learnedTerms
            content = HUDHostingView(rootView: DictionaryLearnedHUD(
                terms: terms, language: language,
                onUndo: { [weak self] in self?.undoLearnedTerm(terms) },
                onDismiss: { [weak self] in self?.dismissLearnedTerm() }
            ))
            size = DictionaryLearnedHUD.size
        } else {
            content = HUDHostingView(rootView: SessionPanelView(
                snapshot: snapshot, language: language,
                onClose: { [weak self] in self?.coordinator.cancel() },
                onCopy: { [weak self] in self?.copyResult() },
                onReplace: { [weak self] in self?.coordinator.confirmReplacement() },
                onRetry: { [weak self] in self?.coordinator.retry() },
                onRequestAccessibility: { [weak self] in self?.requestAccessibility() },
                onHeightChange: { [weak self] height in self?.resizePreview(height: height) }
            ))
            size = content.fittingSize
        }
        if panel.contentView !== content { panel.contentView = content }
        panel.ignoresMouseEvents = thinking
        let anchoredScreen = hudScreen.flatMap { anchor in NSScreen.screens.first { $0.frame == anchor.frame } }
        let bounds = (anchoredScreen ?? screenUnderPointer())?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let frame = NSRect(x: bounds.midX - size.width / 2, y: bounds.minY + 8,
                           width: size.width, height: size.height)
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
    }

    private func resizePreview(height: CGFloat) {
        guard let panel = statusPanel, panel.isVisible, panel.contentView is HUDHostingView<SessionPanelView>,
              height.isFinite, height > 0, abs(panel.frame.height - height) >= 1 else { return }
        var frame = panel.frame
        frame.size.height = ceil(height)
        panel.setFrame(frame, display: true)
    }
}

private final class RecordingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class HUDHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
