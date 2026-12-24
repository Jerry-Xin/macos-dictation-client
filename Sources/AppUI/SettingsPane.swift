import AppKit
import DictationContracts
import SwiftUI

@MainActor struct SettingsPane: View {
    @ObservedObject var model: PreferencesModel
    @State private var keyEditor = ProviderKeyEditor()
    @State private var targetToAdd = ""
    @State private var confirmClear = false
    @State private var copied = false
    @State private var showServerPanel = false
    private let app = AppVersion()

    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        let selected = model.settingsPage ?? .general
        HStack(spacing: 0) {
            VStack(spacing: 4) {
                ForEach(WorkspacePage.settingsPages) { page in
                    HTNavigationRow(page: page, language: l, selected: selected == page) { model.settingsPage = page }
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 18)
            .frame(width: 172)
            .background(HTTheme.rail)

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(selected.title(l))
                        .font(.system(size: 23, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { model.settingsPage = nil } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(HTTheme.muted)
                            .frame(width: 26, height: 26)
                            .background(HTTheme.rail, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(l.text("关闭设置", "Close settings"))
                    .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        switch selected {
                        case .account: AccountPage(model: model)
                        case .connection: connection
                        case .shortcuts: shortcuts
                        case .languages: languages
                        case .audio: audio
                        case .general: general
                        case .personalization: CorrectionSettingsView(model: model)
                        case .privacy: privacy
                        case .version: about
                        default: EmptyView()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
                    .font(.system(size: 13))
                    .toggleStyle(.switch)
                    .buttonStyle(HTButtonStyle())
                }
                .id(selected)
            }
        }
        .onChange(of: model.settings.provider) {
            clearKeyDraft()
        }
        .onChange(of: model.settingsPage) {
            confirmClear = false
            clearKeyDraft()
        }
        .onDisappear(perform: clearKeyDraft)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard PreferencesModel.closesWorkspace(event, owner: model.window) else { return }
            confirmClear = false
            clearKeyDraft()
        }
        .disabled(keyEditor.removing != nil || confirmClear)
        .accessibilityHidden(keyEditor.removing != nil || confirmClear)
        .overlay {
            if confirmClear {
                ConfirmationHUD(
                    title: l.text("永久删除全部 \(model.historyIndex.count) 条历史及关联录音？词典将保留。",
                                  "Permanently delete all \(model.historyIndex.count) entries and their recordings? The dictionary will be kept."),
                    actionTitle: l.text("清空历史", "Clear History"), language: l,
                    onCancel: { confirmClear = false },
                    onConfirm: {
                        confirmClear = false
                        model.onClearHistory()
                    }
                )
            } else if let provider = keyEditor.removing {
                ConfirmationHUD(
                    title: l.text("移除这台 Mac 上保存的 \(provider.title) 密钥？移除后需重新输入才能使用 \(provider.title)，不会撤销供应商端的密钥。",
                                  "Remove the \(provider.title) key from this Mac? You’ll need to enter it again to use \(provider.title). The key remains active with the provider."),
                    actionTitle: l.text("移除密钥", "Remove Key"), language: l,
                    onCancel: clearKeyDraft,
                    onConfirm: { keyEditor.confirmRemoval(of: provider, in: model) }
                )
            }
        }
    }

    private var connection: some View {
        ProviderSettings(model: model, editor: $keyEditor)
    }

    @ViewBuilder private var shortcuts: some View {
        HTSettingsGroup(l.text("按一次开始，再按一次结束。按 Esc 取消。", "Press once to start and again to finish. Press Esc to cancel.")) {
            ForEach(DictationMode.allCases) { mode in
                HStack(alignment: .top) {
                    Text(mode.title(in: l)).font(.headline).padding(.top, 3)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 8) {
                        let assigned = model.settings.shortcuts[mode, default: []]
                        ForEach(assigned.indices, id: \.self) { index in
                            HStack {
                                capture(mode, index: index, value: assigned[index])
                                Button {
                                    model.settings.shortcuts[mode]?.remove(at: index)
                                } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.borderless)
                                    .help(l.text("移除快捷键", "Remove Shortcut"))
                                    .accessibilityLabel(l.text("移除快捷键", "Remove Shortcut"))
                            }
                        }
                        if assigned.count < 3 {
                            capture(mode, index: nil, value: nil)
                        }
                    }
                }
                .padding(.vertical, 3)
            }
            Button(l.text("恢复默认快捷键", "Restore Default Shortcuts")) {
                model.settings.shortcuts = DictationSettings.defaultShortcuts
            }
        }
    }

    @ViewBuilder private var languages: some View {
        HTSettingsGroup(l.text("界面与听写", "Interface and Dictation")) {
            Picker(l.text("界面语言", "Interface Language"), selection: $model.settings.interfaceLanguage) {
                Text(l.text("跟随系统", "System")).tag(InterfaceLanguage.system)
                Text("简体中文").tag(InterfaceLanguage.chinese)
                Text("English").tag(InterfaceLanguage.english)
            }
            Picker(l.text("语音识别语言", "Speech Language"), selection: $model.settings.languageHint) {
                Text(l.text("自动检测", "Detect Automatically")).tag(nil as String?)
                ForEach(LanguageChoices.speech, id: \.self) { Text(localeName($0)).tag(Optional($0)) }
            }
            Picker(l.text("输出书写变体", "Writing Variant"), selection: $model.settings.writingVariant) {
                Text(l.text("自动", "Automatic")).tag(nil as String?)
                ForEach(LanguageChoices.writing, id: \.self) { Text(localeName($0)).tag(Optional($0)) }
            }
            Text(l.text("书写变体用于同语种的文本整理，例如英式拼写或繁体中文。翻译模式使用所选的目标。", "The writing variant guides same-language formatting, such as British spelling or Traditional Chinese. Translate uses your selected target."))
                .font(.callout).foregroundStyle(.secondary)
        }
        HTSettingsGroup(l.text("翻译目标", "Translation Targets")) {
            Picker(l.text("当前目标", "Active Target"), selection: $model.settings.targetLanguage) {
                ForEach(model.settings.translationTargets, id: \.self) { Text(targetName($0)).tag($0) }
            }
            ForEach(model.settings.translationTargets, id: \.self) { target in
                LabeledContent(targetName(target)) {
                    if model.settings.translationTargets.count > 1 {
                        Button {
                            var settings = model.settings
                            settings.translationTargets.removeAll { $0 == target }
                            if settings.targetLanguage == target, let first = settings.translationTargets.first {
                                settings.targetLanguage = first
                            }
                            model.settings = settings
                        } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(l.text("移除 \(targetName(target))", "Remove \(targetName(target))"))
                    }
                }
            }
            if model.settings.translationTargets.count < 3 {
                let available = LanguageChoices.targets.map(\.0).filter { !model.settings.translationTargets.contains($0) }
                HStack {
                    Picker(l.text("添加目标", "Add Target"), selection: $targetToAdd) {
                        Text(l.text("选择语言…", "Select a Language…")).tag("")
                        ForEach(available, id: \.self) { Text(targetName($0)).tag($0) }
                    }
                    Button(l.text("添加", "Add")) {
                        guard available.contains(targetToAdd) else { return }
                        model.settings.translationTargets.append(targetToAdd)
                        targetToAdd = ""
                    }
                    .disabled(!available.contains(targetToAdd))
                }
            }
        }
    }

    @ViewBuilder private var audio: some View {
        HTSettingsGroup(l.text("输入设备", "Input Device")) {
            Picker(l.text("麦克风", "Microphone"), selection: $model.settings.microphoneID) {
                Text(l.text("系统默认", "System Default")).tag(nil as String?)
                ForEach(model.availableMicrophones) { Text($0.name).tag(Optional($0.id)) }
                if let saved = model.settings.microphoneID, !model.availableMicrophones.contains(where: { $0.id == saved }) {
                    Text(l.text("已选设备未连接", "Selected Device Disconnected")).tag(Optional(saved))
                }
            }
            LabeledContent(l.text("录音电平", "Recording Level")) {
                ProgressView(value: model.inputLevel).frame(width: 160)
                    .accessibilityLabel(l.text("录音电平", "Recording Level"))
            }
            permission(l.text("录音权限", "Microphone Permission"), step: model.microphonePermission, action: model.onRequestMicrophone)
        }
        Text(l.text("单次录音最长 5 分钟，到时自动停止并处理。", "Each recording stops automatically after 5 minutes and is then processed."))
            .font(.callout).foregroundStyle(HTTheme.muted)
        HTSettingsGroup(l.text("声音", "Sounds")) {
            Toggle(l.text("开始与结束录音时播放提示音", "Play sounds when recording starts and stops"), isOn: $model.settings.interactionSounds)
        }
    }

    @ViewBuilder private var general: some View {
        HTSettingsGroup(l.text("应用", "App")) {
            Picker(l.text("外观", "Appearance"), selection: $model.settings.appearance) {
                Text(l.text("跟随系统", "System")).tag(AppAppearance.system)
                Text(l.text("浅色", "Light")).tag(AppAppearance.light)
                Text(l.text("深色", "Dark")).tag(AppAppearance.dark)
            }
            Toggle(l.text("在 Dock 中显示", "Show in Dock"), isOn: $model.settings.showInDock)
            Toggle(l.text("登录时启动", "Open at Login"), isOn: Binding(
                get: { model.loginEnabled }, set: { model.onSetLoginEnabled($0) }
            ))
            if let message = model.loginMessage {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
        }
        HTSettingsGroup(l.text("输入行为", "Input Behavior")) {
            Picker(l.text("默认模式", "Default Mode"), selection: $model.settings.mode) {
                ForEach(DictationMode.allCases) { Text($0.title(in: l)).tag($0) }
            }
            Toggle(l.text("把听写、翻译和随便问写回原输入框", "Insert dictation, translation, and Ask results at the original cursor"), isOn: $model.settings.autoPaste)
            Toggle(l.text("语音提问可引用原选区", "Allow Ask by Voice to use the selection"), isOn: $model.settings.useSelectionForAsk)
            permission(l.text("辅助功能", "Accessibility"), step: model.accessibilityPermission, action: model.onRequestAccessibility)
            if !model.accessibilityAllowed {
                Text(l.text("允许 HeyType 使用辅助功能，才能使用全局快捷键并写回其他应用。", "Allow HeyType in Accessibility to use global shortcuts and insert text in other apps."))
                    .font(.callout).foregroundStyle(.secondary)
                if model.accessibilityPermission == .requestAndOpenSettings {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(l.text("列表里找不到 HeyType？把当前应用从访达拖入辅助功能列表。",
                                    "If HeyType is missing, drag this app from Finder into the Accessibility list."))
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(l.text("在访达中显示", "Show in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }.fixedSize()
                    }
                }
            } else {
                DisclosureGroup(l.text("高级", "Advanced")) {
                    VStack(alignment: .leading, spacing: 8) {
                        Button(
                            model.writebackTestRunning ? l.text("取消写回测试", "Cancel Writeback Test") : l.text("测试写回", "Test Writeback"),
                            action: model.onTestWriteback
                        )
                        if let message = model.writebackTestMessage {
                            Text(message).font(.callout).foregroundStyle(HTTheme.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 10)
                }
            }
        }
    }

    @ViewBuilder private var privacy: some View {
        HTSettingsGroup(l.text("本地历史记录", "Local history")) {
            LabeledContent(l.text("录音与文字", "Recordings and text")) {
                HistoryRetentionPicker(model: model)
            }
            Text(l.text("保存期限适用于录音、文字和重试记录。到期自动清理。", "Recordings, text and retries expire together."))
                .foregroundStyle(HTTheme.muted)
            Toggle(l.text("记录最终使用文字", "Save submitted text"), isOn: $model.settings.saveFinalText)
                .disabled(model.settings.historyRetention == .disabled)
            Text(l.text(
                "仅保存能确认归属本次听写的提交片段。关闭后不再保存新的终稿，不影响词典学习。选择不保存历史时，终稿也不会保存。",
                "Only confirmed submitted dictation is saved. Turning this off stops saving future submissions without changing word learning. Disabling history also stops saving submissions."
            ))
            .foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
        }

        HTSettingsGroup(l.text("空间与数据", "Storage and data")) {
            let localCount = model.historyIndex.filter { $0.deviceID == nil || $0.deviceID == model.cloud.localDevice }.count
            LabeledContent(l.text("本机占用", "Storage used"), value: ByteCountFormatter.string(fromByteCount: model.storageBytes, countStyle: .file))
            HStack {
                Button(l.text("导出语料…", "Export dataset…"), action: model.onShowExport)
                    .buttonStyle(HTButtonStyle(primary: true))
                    .disabled(localCount == 0)
                Button(l.text("清空历史…", "Clear History…")) { confirmClear = true }
                    .disabled(model.historyIndex.isEmpty)
            }
            if let error = model.historyError { Text(error).foregroundStyle(.red) }
        }
    }

    private var about: some View {
        HTSettingsGroup(AppVersion.productName) {
            HStack(spacing: 12) {
                HStack(spacing: 12) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable().frame(width: 68, height: 68).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(l.text("当前版本 \(app.version)", "Version \(app.version)")).font(.headline)
                        Text(l.text("构建号 \(app.build)", "Build \(app.build)")).foregroundStyle(HTTheme.muted)
                    }
                }
                .modifier(HiddenServerPanelTrigger(isPresented: $showServerPanel))
                .accessibilityIdentifier("about.version")
                .sheet(isPresented: $showServerPanel) { ServerAddressSheet(cloud: model.cloud, language: l) }
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(app.displayString, forType: .string)
                } label: {
                    Label(copied ? l.text("已复制", "Copied") : l.text("复制版本信息", "Copy version info"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    copied = false
                }
            }
            HStack {
                Button(model.checkingUpdates ? l.text("正在检查…", "Checking…") : l.text("检查更新…", "Check for updates…"), action: model.onCheckUpdates)
                    .disabled(model.checkingUpdates)
                Link("GitHub ↗", destination: HTTheme.repository)
            }
            if let message = model.updateMessage {
                Text(message).foregroundStyle(HTTheme.muted).textSelection(.enabled)
            }
        }
    }

    private func capture(_ mode: DictationMode, index: Int?, value: ShortcutBinding?) -> some View {
        ShortcutCaptureButton(
            title: index == nil ? l.text("添加快捷键", "Add Shortcut") : l.text("修改快捷键", "Change Shortcut"),
            value: value,
            onCaptureChange: model.onCaptureShortcut,
            onCommit: { binding in
                var assignments = model.settings.shortcuts
                if let otherMode = ShortcutEditor.assign(binding, to: mode, index: index, in: &assignments) {
                    return l.text("已用于 \(otherMode.title(in: l))。", "Already assigned to \(otherMode.title(in: l)).")
                }
                model.settings.shortcuts = assignments
                return nil
            },
            language: l
        )
    }

    private func permission(_ title: String, step: PermissionStep, action: @escaping () -> Void) -> some View {
        LabeledContent(title) {
            switch step {
            case .allowed: Label(l.text("已授权", "Allowed"), systemImage: "checkmark.circle")
            case .request: Button(l.text("开启权限", "Grant Access"), action: action)
            case .openSettings, .requestAndOpenSettings: Button(l.text("打开系统设置", "Open System Settings"), action: action)
            }
        }
    }

    private func clearKeyDraft() {
        keyEditor = ProviderKeyEditor()
        model.credentialMessage = nil
    }

    private func localeName(_ identifier: String) -> String {
        let locale = Locale(identifier: l.usesChinese ? "zh-Hans" : "en")
        let speechNames: [String: String] = [
            "cmn-Hans-CN": l.text("普通话（中国大陆）", "Mandarin (Mainland China)"),
            "cmn-Hant-TW": l.text("国语（台湾）", "Mandarin (Taiwan)"),
            "yue-Hant-HK": l.text("粤语（香港）", "Cantonese (Hong Kong)"),
        ]
        return speechNames[identifier] ?? locale.localizedString(forIdentifier: identifier) ?? identifier
    }

    private func targetName(_ name: String) -> String {
        l.usesChinese ? LanguageChoices.targets.first { $0.0 == name }?.1 ?? name : name
    }
}

private enum LanguageChoices {
    static let speech = [
        "cmn-Hans-CN", "cmn-Hant-TW", "yue-Hant-HK", "en-US", "en-GB", "ja-JP", "ko-KR",
        "es-ES", "es-MX", "fr-FR", "fr-CA", "de-DE", "it-IT", "pt-PT", "pt-BR", "hi-IN",
    ]
    static let writing = ["zh-Hans-CN", "zh-Hant-TW", "zh-Hant-HK", "en-US", "en-GB", "es-ES", "es-MX", "fr-FR", "fr-CA", "pt-PT", "pt-BR"]
    static let targets = [
        ("English", "英语"), ("Simplified Chinese", "简体中文"), ("Traditional Chinese", "繁体中文"),
        ("Japanese", "日语"), ("Korean", "韩语"), ("French", "法语"), ("German", "德语"),
        ("Spanish", "西班牙语"), ("Portuguese", "葡萄牙语"), ("Italian", "意大利语"),
        ("Hindi", "印地语"), ("Arabic", "阿拉伯语"), ("Russian", "俄语"), ("Vietnamese", "越南语"),
    ]
}

struct HTSettingsGroup<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(HTTheme.muted)
                .accessibilityAddTraits(.isHeader)
            Rectangle().fill(HTTheme.line).frame(height: 1)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum ShortcutEditor {
    /// A replacement can reuse its own chord, but never another slot’s.
    static func assign(_ binding: ShortcutBinding, to mode: DictationMode, index: Int?,
                       in assignments: inout [DictationMode: [ShortcutBinding]]) -> DictationMode? {
        for (otherMode, shortcuts) in assignments {
            for (otherIndex, shortcut) in shortcuts.enumerated()
                where !(otherMode == mode && otherIndex == index) && binding.matches(shortcut) {
                return otherMode
            }
        }
        if let index {
            guard assignments[mode, default: []].indices.contains(index) else { return nil }
            assignments[mode]?[index] = binding
        } else if assignments[mode, default: []].count < 3 {
            assignments[mode, default: []].append(binding)
        }
        return nil
    }
}
