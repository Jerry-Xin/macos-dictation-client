import AppKit
import DictationContracts
import SwiftUI

@MainActor struct SettingsPane: View {
    @ObservedObject var model: PreferencesModel
    @State private var key = ""
    @State private var clipboardMessage: String?
    @State private var confirmKeyRemoval = false
    @State private var targetToAdd = ""

    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        Form {
            switch model.page {
            case .connection: connection
            case .shortcuts: shortcuts
            case .languages: languages
            case .audio: audio
            case .general: general
            default: EmptyView()
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.settings.provider) {
            clearKeyDraft()
            model.credentialMessage = nil
        }
        .onChange(of: model.page) {
            confirmKeyRemoval = false
            clearKeyDraft()
        }
        .onDisappear(perform: clearKeyDraft)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard PreferencesModel.closesWorkspace(event, owner: model.window) else { return }
            confirmKeyRemoval = false
            clearKeyDraft()
        }
        .disabled(confirmKeyRemoval)
        .accessibilityHidden(confirmKeyRemoval)
        .overlay {
            if confirmKeyRemoval {
                ConfirmationHUD(
                    title: l.text("移除 Voice Draft 保存的 \(model.settings.provider.title) 密钥？", "Remove the \(model.settings.provider.title) key saved by Voice Draft?"),
                    actionTitle: l.text("移除密钥", "Remove Key"), language: l,
                    onCancel: { confirmKeyRemoval = false },
                    onConfirm: {
                        confirmKeyRemoval = false
                        model.onRemoveKey(model.settings.provider)
                    }
                )
            }
        }
    }

    @ViewBuilder private var connection: some View {
        let configured = model.configuredProviders.contains(model.settings.provider)
        Section(l.text("供应商", "Provider")) {
            Picker(l.text("连接方式", "Connect To"), selection: $model.settings.provider) {
                ForEach(ProviderID.allCases) { Text($0.title).tag($0) }
            }
            LabeledContent(l.text("本机存储", "Local Storage")) {
                Label(
                    configured ? l.text("密钥已加密保存", "Key encrypted and saved") : l.text("尚未设置", "No key saved"),
                    systemImage: configured ? "checkmark.circle.fill" : "key"
                )
                .foregroundStyle(configured ? Color.green : Color.secondary)
            }
        }
        Section("API Key") {
            VStack(alignment: .leading, spacing: 9) {
                Text(l.text("粘贴 \(model.settings.provider.title) API Key", "Paste your \(model.settings.provider.title) API key"))
                    .font(.headline)
                SecureKeyField(
                    text: $key, label: "\(model.settings.provider.title) API Key",
                    prompt: model.settings.provider == .openAI ? "sk-…" : l.text("在这里输入或粘贴", "Type or paste here"),
                    onSubmit: saveKey
                )
                .frame(maxWidth: .infinity)
                .frame(height: 31)
                .onChange(of: key) { clipboardMessage = nil }
                HStack {
                    Button(l.text("保存密钥", "Save Key"), action: saveKey)
                        .buttonStyle(.borderedProminent)
                        .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(l.text("从剪贴板粘贴", "Paste from Clipboard"), action: pasteKey)
                        .buttonStyle(.bordered)
                    if configured {
                        Button(l.text("移除密钥…", "Remove Key…")) { confirmKeyRemoval = true }
                    }
                }
                if let message = clipboardMessage ?? model.credentialMessage {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                } else if !configured {
                    Text(l.text(
                        "从 0.4.1 或更早版本升级？请重新填写密钥。Voice Draft 不会读取旧钥匙串条目。",
                        "Upgrading from 0.4.1 or earlier? Enter your key again. Voice Draft won’t read old Keychain entries."
                    ))
                    .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
        Section {
            Text(l.text(
                "各供应商的密钥在这台 Mac 上分别加密保存。保存和使用密钥无需输入本机密码。",
                "Keys are encrypted separately on this Mac. Saving and using them requires no Mac password."
            ))
            .font(.callout).foregroundStyle(.secondary)
            Text(l.text("Voice Draft 会把录音、词典和本次允许引用的选区直接发给当前供应商。", "Voice Draft sends audio, dictionary terms, and any selection you choose to include directly to the current provider."))
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var shortcuts: some View {
        Section {
            ForEach(DictationMode.allCases) { mode in
                VStack(alignment: .leading, spacing: 9) {
                    Text(mode.title(in: l)).font(.headline)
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
                .padding(.vertical, 3)
            }
        } header: {
            Text(l.text("按一次开始，再按一次结束。按 Esc 取消。", "Press once to start and again to finish. Press Esc to cancel."))
        }
        Section {
            Button(l.text("恢复默认快捷键", "Restore Default Shortcuts")) {
                model.settings.shortcuts = DictationSettings.defaultShortcuts
            }
        }
    }

    @ViewBuilder private var languages: some View {
        Section(l.text("界面与听写", "Interface and Dictation")) {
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
        Section(l.text("翻译目标", "Translation Targets")) {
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
        Section(l.text("输入设备", "Input Device")) {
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
        Section(l.text("声音", "Sounds")) {
            Toggle(l.text("开始与结束录音时播放提示音", "Play sounds when recording starts and stops"), isOn: $model.settings.interactionSounds)
        }
    }

    @ViewBuilder private var general: some View {
        Section(l.text("应用", "App")) {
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
        Section(l.text("输入行为", "Input Behavior")) {
            Picker(l.text("默认模式", "Default Mode"), selection: $model.settings.mode) {
                ForEach(DictationMode.allCases) { Text($0.title(in: l)).tag($0) }
            }
            Toggle(l.text("把听写和翻译写回原输入框", "Insert dictation and translation at the original cursor"), isOn: $model.settings.autoPaste)
            Toggle(l.text("语音提问可引用原选区", "Allow Ask by Voice to use the selection"), isOn: $model.settings.useSelectionForAsk)
            permission(l.text("辅助功能", "Accessibility"), step: model.accessibilityPermission, action: model.onRequestAccessibility)
            if !model.accessibilityAllowed {
                Text(l.text("允许 Voice Draft 使用辅助功能，才能使用全局快捷键并写回其他应用。", "Allow Voice Draft in Accessibility to use global shortcuts and insert text in other apps."))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Button(
                    model.writebackTestRunning ? l.text("取消写回测试", "Cancel Writeback Test") : l.text("测试写回", "Test Writeback"),
                    action: model.onTestWriteback
                )
                if let message = model.writebackTestMessage {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        Section(l.text("个人文风", "Writing Style")) {
            VStack(alignment: .leading, spacing: 8) {
                Text(l.text("给整理后的听写一些写作指示", "Give polished dictation writing instructions"))
                TextEditor(text: $model.settings.style)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(5)
                    .frame(minHeight: 72)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                    .accessibilityLabel(l.text("个人文风", "Writing Style"))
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
                for (otherMode, shortcuts) in assignments {
                    for (otherIndex, shortcut) in shortcuts.enumerated()
                        where !(otherMode == mode && otherIndex == index) && binding.matches(shortcut) {
                        return l.text("已用于 \(otherMode.title(in: l))。", "Already assigned to \(otherMode.title(in: l)).")
                    }
                }
                if let index {
                    guard assignments[mode, default: []].indices.contains(index) else { return nil }
                    assignments[mode]?[index] = binding
                } else if assignments[mode, default: []].count < 3 {
                    assignments[mode, default: []].append(binding)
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
            case .openSettings: Button(l.text("打开系统设置", "Open System Settings"), action: action)
            }
        }
    }

    private func pasteKey() {
        guard let copied = SecureKeyField.clipboardText(from: .general) else {
            clipboardMessage = l.text("剪贴板没有文字。请先复制 API Key。", "The clipboard has no text. Copy the API key first.")
            return
        }
        key = copied
        clipboardMessage = nil
        model.credentialMessage = nil
    }

    private func saveKey() {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if model.onSaveKey(key, model.settings.provider) { clearKeyDraft() }
    }

    private func clearKeyDraft() {
        key = ""
        clipboardMessage = nil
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
