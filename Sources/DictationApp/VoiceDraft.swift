import AppKit
import AppUI
import AudioCapture
import DictationContracts
import GoogleProvider
import LocalData
import MacIntegration
import OpenAIProvider
import SessionCore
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
    private let hotkey = MacHotkeyMonitor()
    private var hotkeyStarted = false
    private var microphonePromptActive = false
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var statusPanel: RecordingPanel?
    private var permissionTimer: Timer?

    private lazy var preferences = PreferencesModel(settings: storage.load())
    private lazy var coordinator = SessionCoordinator(
        recorder: MacAudioRecorder(),
        target: MacTextTargeting(),
        providers: [GoogleSpeechProvider(), OpenAISpeechProvider()],
        maximumDuration: MacAudioRecorder.maximumDuration,
        keyForProvider: { [storage] provider in try storage.loadKey(provider) }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Voice Draft")
        item.button?.toolTip = "Voice Draft"
        statusItem = item

        bindPreferences()
        coordinator.onChange = { [weak self] in self?.updateSession($0) }
        refreshPermissions()
        refreshCredentials()
        rebuildMenu()
        permissionTimer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(refreshPermissions), userInfo: nil, repeats: true)

        if preferences.configuredProviders.isEmpty {
            showSettings()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        hotkey.stop()
        coordinator.cancel()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Let an in-flight paste finish its clipboard restoration.
        coordinator.snapshot.phase == .delivering ? .terminateCancel : .terminateNow
    }

    private func bindPreferences() {
        preferences.onSettingsChange = { [weak self] settings in
            self?.storage.save(settings)
            self?.rebuildMenu()
        }
        preferences.onSaveKey = { [weak self] key, provider in
            guard let self else { return false }
            do {
                try storage.saveKey(key, for: provider)
                refreshCredentials()
                preferences.credentialMessage = "已保存 \(provider.title) 的密钥。"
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
                refreshCredentials()
                preferences.credentialMessage = "本机密钥已移除。"
            } catch {
                preferences.credentialMessage = error.localizedDescription
            }
        }
        preferences.onRequestMicrophone = { [weak self] in self?.requestMicrophone() }
        preferences.onRequestAccessibility = { [weak self] in self?.requestAccessibility() }
    }

    private func refreshCredentials() {
        preferences.configuredProviders = Set(ProviderID.allCases.filter { storage.hasKey($0) })
    }

    @objc private func refreshPermissions() {
        let microphoneAllowed = MacAudioRecorder.isMicrophoneAuthorized
        let accessibilityAllowed = MacHotkeyMonitor.isTrusted
        if preferences.microphoneAllowed != microphoneAllowed {
            preferences.microphoneAllowed = microphoneAllowed
        }
        if preferences.accessibilityAllowed != accessibilityAllowed {
            preferences.accessibilityAllowed = accessibilityAllowed
        }
        if accessibilityAllowed, !hotkeyStarted {
            hotkeyStarted = hotkey.start(
                onToggle: { [weak self] in self?.toggleRecording() },
                onCancel: { [weak self] in self?.coordinator.cancel() }
            )
        } else if !accessibilityAllowed, hotkeyStarted {
            hotkey.stop()
            hotkeyStarted = false
        }
    }

    @objc private func toggleRecording() {
        if coordinator.snapshot.phase == .recording {
            coordinator.toggle(settings: preferences.settings)
            return
        }
        guard coordinator.snapshot.phase != .processing, coordinator.snapshot.phase != .delivering else { return }
        if !MacAudioRecorder.isMicrophoneAuthorized {
            requestMicrophone()
            return
        }
        coordinator.toggle(settings: preferences.settings)
    }

    private func requestMicrophone() {
        guard !microphonePromptActive else { return }
        microphonePromptActive = true
        Task { [weak self] in
            let allowed = await MacAudioRecorder.requestMicrophoneAccess()
            guard let self else { return }
            microphonePromptActive = false
            refreshPermissions()
            if !allowed {
                openSystemSettings("Privacy_Microphone")
            }
        }
    }

    private func requestAccessibility() {
        if !MacHotkeyMonitor.requestTrust() { openSystemSettings("Privacy_Accessibility") }
        refreshPermissions()
    }

    private func openSystemSettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func showSettings() {
        refreshPermissions()
        refreshCredentials()
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 530, height: 510),
                styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false
            )
            window.title = "Voice Draft 设置"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: PreferencesView(model: preferences))
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func rebuildMenu() {
        let snapshot = coordinator.snapshot
        let menu = NSMenu()
        let title = snapshot.phase == .recording ? "停止听写" : "开始听写"
        let toggle = menuItem(title, #selector(toggleRecording))
        toggle.keyEquivalent = " "
        toggle.keyEquivalentModifierMask = [.control, .option]
        toggle.isEnabled = snapshot.phase != .processing && snapshot.phase != .delivering
        menu.addItem(toggle)

        let modeItem = NSMenuItem(title: "模式 · \(preferences.settings.mode.title)", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for mode in DictationMode.allCases {
            let item = menuItem(mode.title, #selector(selectMode(_:)))
            item.representedObject = mode.rawValue
            item.state = mode == preferences.settings.mode ? .on : .off
            modeMenu.addItem(item)
        }
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        let providerItem = NSMenuItem(title: "供应商 · \(preferences.settings.provider.title)", action: nil, keyEquivalent: "")
        let providerMenu = NSMenu()
        for provider in ProviderID.allCases {
            let item = menuItem(provider.title, #selector(selectProvider(_:)))
            item.representedObject = provider.rawValue
            item.state = provider == preferences.settings.provider ? .on : .off
            providerMenu.addItem(item)
        }
        providerItem.submenu = providerMenu
        menu.addItem(providerItem)

        if snapshot.result != nil {
            menu.addItem(menuItem("查看最近成稿", #selector(showLatestResult)))
        }
        menu.addItem(.separator())
        menu.addItem(menuItem("设置…", #selector(showSettings)))
        menu.addItem(menuItem("退出 Voice Draft", #selector(quit)))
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

    @objc private func showLatestResult() { showPanel(coordinator.snapshot) }
    @objc private func quit() { NSApp.terminate(nil) }

    private func updateSession(_ snapshot: SessionSnapshot) {
        hotkey.cancellationEnabled = snapshot.phase != .idle && snapshot.phase != .delivering
        let symbol = snapshot.phase == .recording ? "mic.fill" : "waveform"
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Voice Draft")
        rebuildMenu()
        if snapshot.phase == .idle {
            statusPanel?.orderOut(nil)
        } else {
            showPanel(snapshot)
        }
    }

    private func copyResult() {
        guard let text = coordinator.snapshot.result else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func showPanel(_ snapshot: SessionSnapshot) {
        if statusPanel == nil {
            let panel = RecordingPanel(
                contentRect: NSRect(x: 0, y: 0, width: 360, height: 85),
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
        let content = NSHostingView(rootView: SessionPanelView(
            snapshot: snapshot,
            onStop: { [weak self] in self?.toggleRecording() },
            onClose: { [weak self] in self?.coordinator.cancel() },
            onCopy: { [weak self] in self?.copyResult() },
            onReplace: { [weak self] in self?.coordinator.confirmReplacement() },
            onRetry: { [weak self] in self?.coordinator.retry() }
        ))
        panel.contentView = content
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let size = content.fittingSize
        panel.setFrame(
            NSRect(x: bounds.midX - size.width / 2, y: bounds.minY + 26, width: size.width, height: size.height),
            display: true
        )
        panel.orderFrontRegardless()
    }
}

private final class RecordingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
