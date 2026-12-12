import AppKit
import AppUI
import AudioCapture
import DictationContracts
import GoogleProvider
import LocalData
import MacIntegration
import OpenAIProvider
import OSLog
import SessionCore
import ServiceManagement
import SwiftUI

@main enum VoiceDraft {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let storage = LocalSettings()
    private let localHistory = LocalHistory()
    private let recorder = MacAudioRecorder()
    private let hotkey = MacHotkeyMonitor()
    private let textTarget = MacTextTargeting()
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "app")
    private let dictionaryLogger = Logger(subsystem: "com.jerryxin.voicedraft", category: "dictionary")
    private let learner = CorrectionLearner(providers: [GoogleSpeechProvider(), OpenAISpeechProvider()])
    private var learningTasks: [UUID: Task<Void, Never>] = [:]
    private var learnedChange: VocabularyChange?
    private var learnedTerm: String? { learnedChange?.term }
    private var dismissLearnedTermTask: Task<Void, Never>?
    private var hotkeyStarted = false
    private var hotkeyStartFailureReported = false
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

    private lazy var preferences = PreferencesModel(settings: storage.load())
    private lazy var coordinator = SessionCoordinator(
        recorder: recorder,
        target: textTarget,
        providers: [GoogleSpeechProvider(), OpenAISpeechProvider()],
        maximumDuration: MacAudioRecorder.maximumDuration,
        accessibilityAllowed: { MacHotkeyMonitor.isTrusted },
        keyForProvider: { [storage] provider in try storage.loadKey(provider) }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        logger.notice("launch version=\(version, privacy: .public) microphone=\(MacAudioRecorder.isMicrophoneAuthorized, privacy: .public) accessibility=\(MacHotkeyMonitor.isTrusted, privacy: .public)")
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Voice Draft")
        item.button?.toolTip = "Voice Draft"
        statusItem = item

        bindPreferences()
        coordinator.onChange = { [weak self] in self?.updateSession($0) }
        coordinator.onResult = { [weak self] in self?.appendHistory($0) }
        applySettings(preferences.settings)
        loadHistory()
        refreshPermissions()
        refreshCredentials()
        rebuildMenu()
        rebuildMainMenu()
        permissionTimer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(refreshPermissions), userInfo: nil, repeats: true)

        openPage(preferences.configuredProviders.isEmpty ? .connection : .home)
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
        cancelLearning()
        hotkey.stop()
        coordinator.cancel()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Let an in-flight paste finish its clipboard restoration.
        coordinator.snapshot.phase == .delivering || writebackTestDelivering ? .terminateCancel : .terminateNow
    }

    private func bindPreferences() {
        preferences.onSettingsChange = { [weak self] settings in
            guard let self else { return }
            let retentionChanged = previousSettings?.historyRetention != settings.historyRetention
            let languageChanged = previousSettings?.interfaceLanguage != settings.interfaceLanguage
            storage.save(settings)
            applySettings(settings)
            if retentionChanged { loadHistory() }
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
                preferences.credentialMessage = preferences.settings.interfaceLanguage.text("已在本机加密保存 \(provider.title) 密钥。", "Encrypted and saved the \(provider.title) key on this Mac.")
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
                preferences.credentialMessage = preferences.settings.interfaceLanguage.text("已移除 Voice Draft 保存的 \(provider.title) 密钥。", "Removed the \(provider.title) key saved by Voice Draft.")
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
        preferences.onTestWriteback = { [weak self] in self?.testWriteback() }
        preferences.onCaptureShortcut = { [weak self] in self?.hotkey.isCapturingShortcut = $0 }
        preferences.onSetLoginEnabled = { [weak self] in self?.setLoginEnabled($0) }
        preferences.onDeleteHistory = { [weak self] id in
            guard let self else { return }
            saveHistory(preferences.history.filter { $0.id != id })
        }
    }

    private func applySettings(_ settings: DictationSettings) {
        if previousSettings?.shortcuts != settings.shortcuts { hotkey.bindings = settings.shortcuts }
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
        if previousSettings?.learnDictionaryCorrections != settings.learnDictionaryCorrections ||
            previousSettings?.correction != settings.correction {
            cancelLearning()
            if settings.learnDictionaryCorrections {
                textTarget.onSubmittedCorrection = { [weak self] original, edited, anchor in
                    self?.learnCorrection(original: original, edited: edited, anchor: anchor)
                }
            } else {
                textTarget.onSubmittedCorrection = nil
                dismissLearnedTerm()
            }
            dictionaryLogger.notice("correction learning enabled=\(settings.learnDictionaryCorrections, privacy: .public)")
        }
        if let learnedTerm, !settings.vocabulary.contains(learnedTerm) { dismissLearnedTerm() }
        previousSettings = settings
    }

    private func cancelLearning() {
        textTarget.stopObservingCorrection()
        learningTasks.values.forEach { $0.cancel() }
        learningTasks.removeAll()
        preferences.correctionStatus = nil
    }

    private func learnCorrection(original: String, edited: String, anchor: UUID) {
        guard preferences.settings.learnDictionaryCorrections, learningTasks[anchor] == nil else { return }
        let settings = preferences.settings.correction
        let started = ProcessInfo.processInfo.systemUptime
        learningTasks[anchor] = Task { [weak self, learner, storage] in
            let result = await learner.identify(original: original, edited: edited, settings: settings) { provider in
                guard !Task.isCancelled else { return nil }
                return try storage.loadKey(provider)
            }
            guard let self else { return }
            defer { learningTasks[anchor] = nil }
            guard !Task.isCancelled, preferences.settings.learnDictionaryCorrections,
                  preferences.settings.correction == settings else { return }
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            let language = preferences.settings.interfaceLanguage
            dictionaryLogger.notice("correction checked anchor=\(anchor.uuidString, privacy: .public) engine=\(settings.engine.rawValue, privacy: .public) route=\(result.route.rawValue, privacy: .public) duration_ms=\(ms, privacy: .public) candidate=\(result.term != nil, privacy: .public)")
            switch result.route {
            case .cancelled: return
            case .model:
                preferences.correctionStatus = language.text("上次识别用时 \(ms) 毫秒", "Last analysis took \(ms) ms")
            case .local:
                preferences.correctionStatus = nil
            case .boundedLocal:
                preferences.correctionStatus = language.text("上次修改仅在本机处理。", "The last edit was processed locally.")
            case .missingKey, .invalidModel, .requestFailed:
                preferences.correctionStatus = language.text(
                    "上次已改用本地识别。请检查模型 ID、密钥或网络。", "Used local detection last time. Check the model ID, key or connection."
                )
            }
            if let candidate = result.term, let term = DictionaryVocabulary.term(candidate) {
                addLearnedTerm(term, id: anchor.uuidString)
            }
        }
    }

    private func addLearnedTerm(_ term: String, id: String) {
        var vocabulary = preferences.settings.vocabulary
        guard let change = VocabularyChange.apply(term, to: &vocabulary) else {
            dictionaryLogger.notice("correction skipped: duplicate or full anchor=\(id, privacy: .public)")
            return
        }
        preferences.settings.vocabulary = vocabulary
        dictionaryLogger.notice("correction added anchor=\(id, privacy: .public) count=\(vocabulary.count, privacy: .public) replaced=\(change.previous != nil, privacy: .public)")
        guard coordinator.snapshot.phase == .idle else { return }
        dismissLearnedTerm()
        learnedChange = change
        showPanel(coordinator.snapshot)
        dismissLearnedTermTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.dismissLearnedTerm()
        }
    }

    private func undoLearnedTerm(_ term: String) {
        guard let change = learnedChange, change.term == term else { return }
        dismissLearnedTerm()
        change.undo(in: &preferences.settings.vocabulary)
        dictionaryLogger.notice("learned correction undone")
    }

    private func dismissLearnedTerm() {
        dismissLearnedTermTask?.cancel()
        dismissLearnedTermTask = nil
        guard learnedTerm != nil else { return }
        learnedChange = nil
        statusPanel?.orderOut(nil)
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
                "请在系统设置的「登录项」中允许 Voice Draft。",
                "Allow Voice Draft in Login Items in System Settings."
            )
            if preferences.loginMessage != message { preferences.loginMessage = message }
        }
    }

    private func loadHistory() {
        do {
            preferences.history = try localHistory.load(retention: preferences.settings.historyRetention)
            preferences.historyError = nil
        } catch {
            preferences.history = []
            preferences.historyError = error.localizedDescription
            logger.error("history load failed code=\((error as NSError).code, privacy: .public)")
        }
    }

    private func appendHistory(_ entry: HistoryEntry) {
        guard preferences.settings.historyRetention != .disabled else { return }
        if preferences.historyError != nil { loadHistory() }
        guard preferences.historyError == nil else { return }
        saveHistory([entry] + preferences.history)
    }

    private func saveHistory(_ entries: [HistoryEntry]) {
        do {
            preferences.history = try localHistory.save(entries, retention: preferences.settings.historyRetention)
            preferences.historyError = nil
        } catch {
            preferences.historyError = error.localizedDescription
            logger.error("history save failed code=\((error as NSError).code, privacy: .public)")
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
        if accessibilityAllowed, !hotkeyStarted {
            hotkeyStarted = hotkey.start(
                onToggle: { [weak self] mode in self?.performToggle(mode: mode) },
                onCancel: { [weak self] in self?.coordinator.cancel() }
            )
            if hotkeyStarted {
                logger.notice("global shortcut monitor started")
                hotkeyStartFailureReported = false
            } else if !hotkeyStartFailureReported {
                logger.error("global shortcut monitor failed to start")
                hotkeyStartFailureReported = true
            }
        } else if !accessibilityAllowed, hotkeyStarted {
            hotkey.stop()
            hotkeyStarted = false
        }
    }

    @objc private func toggleRecording() { performToggle(mode: nil) }

    private func performToggle(mode: DictationMode?) {
        guard writebackTestTask == nil else { return }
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

    private func refreshWindowServices() {
        if preferences.page == .audio {
            let devices = MacAudioRecorder.availableInputDevices()
            if preferences.availableMicrophones != devices { preferences.availableMicrophones = devices }
        }
        if preferences.page == .general { refreshLoginStatus() }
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
            hudModel.level = 0
            if preferences.inputLevel != 0 { preferences.inputLevel = 0 }
        }
    }

    @objc private func refreshMeter() {
        let level = recorder.inputLevel
        let displayed = hudModel.level
        let response = level > displayed ? 0.72 : 0.24
        let next = displayed + response * (level - displayed)
        if abs(next - displayed) > 0.003 || (level == 0 && displayed > 0) {
            hudModel.level = next > 0.006 ? next : 0
        }
        if settingsWindow?.isVisible == true, preferences.page == .audio, preferences.inputLevel != level {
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

        let sample = language.text("Voice Draft 写回测试。\n\n第二段文字。", "Voice Draft writeback test.\n\nSecond paragraph.")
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

    @objc private func showSettings() { openPage(.connection) }
    @objc private func showHome() { openPage(.home) }
    @objc private func showHistory() { openPage(.history) }
    @objc private func showDictionary() { openPage(.dictionary) }

    private func openPage(_ page: WorkspacePage) {
        preferences.page = page
        loadHistory()
        refreshPermissions()
        refreshWindowServices()
        refreshCredentials()
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 805, height: 605),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
            )
            window.title = "Voice Draft"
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
        let quit = menuItem(language.text("退出 Voice Draft", "Quit Voice Draft"), #selector(quit))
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
        let title = snapshot.phase == .recording ? language.text("停止录音", "Stop Recording") : language.text("开始录音", "Start Recording")
        let toggle = menuItem(title, #selector(toggleRecording))
        toggle.isEnabled = snapshot.phase != .processing && snapshot.phase != .delivering
        menu.addItem(toggle)

        let modeItem = NSMenuItem(title: language.text("模式 · \(preferences.settings.mode.title(in: language))", "Mode · \(preferences.settings.mode.title(in: language))"), action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for mode in DictationMode.allCases {
            let item = menuItem(mode.title(in: language), #selector(selectMode(_:)))
            item.representedObject = mode.rawValue
            item.state = mode == preferences.settings.mode ? .on : .off
            modeMenu.addItem(item)
        }
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        let providerItem = NSMenuItem(title: language.text("供应商 · \(preferences.settings.provider.title)", "Provider · \(preferences.settings.provider.title)"), action: nil, keyEquivalent: "")
        let providerMenu = NSMenu()
        for provider in ProviderID.allCases {
            let item = menuItem(provider.title, #selector(selectProvider(_:)))
            item.representedObject = provider.rawValue
            item.state = provider == preferences.settings.provider ? .on : .off
            providerMenu.addItem(item)
        }
        providerItem.submenu = providerMenu
        menu.addItem(providerItem)

        let targetItem = NSMenuItem(title: language.text("翻译目标", "Translation Target"), action: nil, keyEquivalent: "")
        let targetMenu = NSMenu()
        for target in preferences.settings.translationTargets {
            let item = menuItem(target, #selector(selectTarget(_:)))
            item.representedObject = target
            item.state = preferences.settings.targetLanguage == target ? .on : .off
            targetMenu.addItem(item)
        }
        targetItem.submenu = targetMenu
        menu.addItem(targetItem)
        if snapshot.result != nil {
            menu.addItem(menuItem(language.text("查看最近成稿", "Show Last Result"), #selector(showLatestResult)))
        }
        menu.addItem(.separator())
        menu.addItem(menuItem(language.text("打开 Voice Draft", "Open Voice Draft"), #selector(showHome)))
        menu.addItem(menuItem(language.text("历史记录", "History"), #selector(showHistory)))
        menu.addItem(menuItem(language.text("词典", "Dictionary"), #selector(showDictionary)))
        menu.addItem(menuItem(language.text("设置…", "Settings…"), #selector(showSettings)))
        menu.addItem(menuItem(language.text("退出 Voice Draft", "Quit Voice Draft"), #selector(quit)))
        menu.autoenablesItems = false
        statusItem?.menu = menu
    }

    private func menuItem(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func selectMode(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let mode = DictationMode(rawValue: value) else { return }
        preferences.settings.mode = mode
    }

    @objc private func selectProvider(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String, let provider = ProviderID(rawValue: value) else { return }
        preferences.settings.provider = provider
    }

    @objc private func selectTarget(_ item: NSMenuItem) {
        guard let target = item.representedObject as? String, preferences.settings.translationTargets.contains(target) else { return }
        preferences.settings.targetLanguage = target
    }

    @objc private func showLatestResult() {
        dismissLearnedTerm()
        showPanel(coordinator.snapshot)
    }
    @objc private func quit() { NSApp.terminate(nil) }

    private func updateSession(_ snapshot: SessionSnapshot) {
        dismissLearnedTerm()
        hotkey.cancellationEnabled = snapshot.phase != .idle && snapshot.phase != .delivering
        hudModel.phase = snapshot.phase
        let recording = snapshot.phase == .recording
        if recording, !wasRecording { hudScreen = screenUnderPointer() }
        if recording != wasRecording, preferences.settings.interactionSounds {
            NSSound(named: NSSound.Name(recording ? "Tink" : "Pop"))?.play()
        }
        wasRecording = recording
        updateMeterSampling(recording: recording)
        let symbol = recording ? "mic.fill" : "waveform"
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Voice Draft")
        rebuildMenu()
        if snapshot.phase == .idle {
            statusPanel?.orderOut(nil)
            hudScreen = nil
        } else {
            showPanel(snapshot)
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
                    onStop: { [weak self] in self?.toggleRecording() },
                    onCancel: { [weak self] in self?.coordinator.cancel() }
                ))
                hudLanguage = language
            }
            guard let hudContent else { return }
            content = hudContent
            size = SessionHUDView.size
        } else if let learnedTerm {
            content = HUDHostingView(rootView: DictionaryLearnedHUD(
                term: learnedTerm, language: language,
                onUndo: { [weak self] in self?.undoLearnedTerm(learnedTerm) },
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
