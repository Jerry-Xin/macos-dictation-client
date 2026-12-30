import AppKit
import DictationContracts
import MacIntegration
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
                let isRebuild = model.historyIndex.isEmpty && model.historyError != nil
                ConfirmationHUD(
                    title: isRebuild
                        ? (model.cloud.canRestoreHistoryFromCloud
                           ? l.text("重建本机无法解密的旧历史归档，并从云端自动恢复已同步的历史文字？词典保持不变。",
                                    "Rebuild the unreadable local history archive and automatically restore cloud-synced history? Your dictionary will be kept.")
                           : l.text("清空本机无法解密的旧历史归档并重新初始化？词典将保留。",
                                    "Reset the unreadable local history archive on this Mac? Your dictionary will be kept."))
                        : l.text("永久删除全部 \(model.historyIndex.count) 条历史及关联录音？词典将保留。",
                                 "Permanently delete all \(model.historyIndex.count) entries and their recordings? The dictionary will be kept."),
                    actionTitle: isRebuild
                        ? l.text("重建历史库", "Rebuild Archive")
                        : l.text("清空历史", "Clear History"),
                    language: l,
                    onCancel: { confirmClear = false },
                    onConfirm: {
                        confirmClear = false
                        if isRebuild {
                            model.onRebuildHistory()
                        } else {
                            model.onClearHistory()
                        }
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
        ShortcutHealthAndProbeCard(model: model)

        if FeishuConflictDetector.usesPlainFn(model.settings.shortcuts) {
            fnCompatibilityBanner
        }

        HTSettingsGroup(l.text("触发手势", "Trigger Gesture")) {
            Picker(l.text("录音触发方式", "Trigger Mode"), selection: $model.settings.triggerGesture) {
                Text(l.text("点按切换（按一次开始，再按一次结束）", "Tap to Toggle (press to start, press to stop)"))
                    .tag(ShortcutTriggerGesture.tapToToggle)
                Text(l.text("按住说话（按住录音，松开立即结束）", "Hold to Talk (hold to speak, release to finish)"))
                    .tag(ShortcutTriggerGesture.holdToTalk)
                Text(l.text("智能混合 Hybrid（短按锁定 · 长按松手即停，推荐）", "Hybrid (short tap locks, hold releases to stop — Recommended)"))
                    .tag(ShortcutTriggerGesture.hybrid)
            }
            Text(l.text(
                "Hybrid 模式下：按住超过 0.28 秒后松手立即停止并转写；轻点一下则锁定录音，再按一次结束。与 Fn 组合键（如 Fn + Space）自动消歧，零误触。",
                "In Hybrid mode, holding longer than 0.28 s stops on release, while a quick tap locks recording until tapped again. Fn combos are disambiguated automatically."
            ))
            .font(.callout)
            .foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
        }

        HTSettingsGroup(l.text("语音模式快捷键（按 Esc 取消）", "Voice Mode Shortcuts (Press Esc to cancel)")) {
            Text(l.text(
                "录入规则：支持单按 Fn / 右 Option / 右 Command（或 Fn + 左 Shift），以及「修饰键（Fn / ⌃ / ⌥ / ⇧ / ⌘）+ 任意键」组合（如 ⌥ + Space、⌃ + Z、⌘ + ⇧ + K）。不支持无修饰键的单字母/空格（避免干扰正常打字），也不支持单独「⌘ + 单键」（保留系统 ⌘C / ⌘V 等快捷键）。",
                "Rules: Solo Fn / Right Option / Right Command (or Fn + Left Shift), or any modifier (Fn / ⌃ / ⌥ / ⇧ / ⌘) + key chord (e.g. ⌥ + Space, ⌃ + Z, ⌘ + ⇧ + K). Unmodified single keys/Space and bare ⌘ + key chords are blocked so normal typing and system ⌘C/⌘V shortcuts stay intact."
            ))
            .font(.callout)
            .foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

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

        HTSettingsGroup(l.text("文字指令浮条（静默 AI 输入）", "Text Command Bar (Silent AI Input)")) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(l.text("呼出/收起文字指令浮条", "Toggle Command Bar")).font(.headline)
                    Text(l.text("无需开口，随时对选中文字润色、翻译、提问或输入 / 展开常用语。",
                                "Silently rewrite selections, translate, ask questions, or expand /snippets."))
                        .font(.callout)
                        .foregroundStyle(HTTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                HStack(spacing: 8) {
                    Button(l.text("打开浮条", "Open")) {
                        model.onOpenCommandBar()
                    }
                    ShortcutCaptureButton(
                        title: l.text("修改快捷键", "Change Shortcut"),
                        value: model.settings.commandBarShortcut ?? MacHotkeyMonitor.defaultCommandBarShortcut,
                        onCaptureChange: model.onCaptureShortcut,
                        onCommit: { binding in
                            for (mode, list) in model.settings.shortcuts where list.contains(where: { $0.matches(binding) }) {
                                return l.text("已用于 \(mode.title(in: l))。", "Already assigned to \(mode.title(in: l)).")
                            }
                            model.settings.commandBarShortcut = binding.matches(MacHotkeyMonitor.defaultCommandBarShortcut) ? nil : binding
                            return nil
                        },
                        language: l
                    )
                    if model.settings.commandBarShortcut != nil {
                        Button(l.text("恢复默认", "Reset")) {
                            model.settings.commandBarShortcut = nil
                        }
                    }
                }
            }
        }
    }

    private var fnCompatibilityBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(HTTheme.accent)
                Text(l.text("快捷键兼容提示：单键 Fn 可能与其他应用的语音或输入法快捷键同时触发",
                            "Shortcut tip: Solo Fn may also trigger dictation or IME shortcuts in other apps"))
                    .font(.system(size: 13, weight: .semibold))
            }
            Text(l.text(
                "若同时使用系统听写/输入法切换、飞书、微信输入法、豆包、Typeless 等同样监听 Fn 键的功能，可将单键 Fn 一键改为「右 Option」或「右 Command」（同样支持短按锁定与长按松手即停），或在对应应用中关闭 Fn 快捷键。",
                "If macOS Dictation/Input Source switching, Feishu, WeType, Doubao, Typeless, or another tool also listens to Fn, you can switch HeyType's solo Fn trigger to Right Option or Right Command (both support Tap and Hold-to-Talk), or disable Fn in the other app."
            ))
            .font(.callout)
            .foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button(l.text("一键改为右 Option（推荐）", "Switch to Right Option")) {
                    rebindPlainFn(to: FunctionShortcutGesture.rightOption)
                }
                .buttonStyle(HTButtonStyle(primary: true))
                Button(l.text("一键改为右 Command", "Switch to Right Command")) {
                    rebindPlainFn(to: FunctionShortcutGesture.rightCommand)
                }
            }
        }
        .padding(12)
        .background(HTTheme.mint, in: RoundedRectangle(cornerRadius: 11))
    }

    private func rebindPlainFn(to replacement: ShortcutBinding) {
        var next = model.settings.shortcuts
        for mode in DictationMode.allCases {
            guard var list = next[mode] else { continue }
            for idx in list.indices where list[idx].matches(FunctionShortcutGesture.fnOnly) {
                list[idx] = replacement
            }
            next[mode] = list
        }
        model.settings.shortcuts = next
    }

    @ViewBuilder private var languages: some View {
        HTSettingsGroup(l.text("界面与听写", "Interface and Dictation")) {
            Picker(l.text("界面语言", "Interface Language"), selection: $model.settings.interfaceLanguage) {
                Text(l.text("跟随系统", "System")).tag(InterfaceLanguage.system)
                Text("简体中文").tag(InterfaceLanguage.chinese)
                Text("English").tag(InterfaceLanguage.english)
            }
            Picker(l.text("语音识别语言与方言", "Speech Language & Dialect"), selection: $model.settings.languageHint) {
                Text(l.text("自动检测", "Detect Automatically")).tag(nil as String?)
                ForEach(LanguageChoices.speech, id: \.self) { Text(localeName($0)).tag(Optional($0)) }
                Divider()
                ForEach(SpokenDialect.all.filter { $0.tag != "yue-Hant-HK" }) { dialect in
                    Text(l.usesChinese ? "\(dialect.chinese)（方言识别）" : "\(dialect.english)").tag(Optional(dialect.tag))
                }
            }
            Picker(l.text("方言输出风格", "Dialect Output"), selection: $model.settings.dialectOutput) {
                Text(l.text("转为标准普通话书面语", "Standard written Mandarin")).tag(DialectOutput.mandarin)
                Text(l.text("保留地道方言词汇（如粤语唔该/边度）", "Preserve dialect vocabulary")).tag(DialectOutput.preserve)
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
            Toggle(l.text("录音时自动将媒体音量压低至 20%（结束后自动恢复）",
                          "Automatically duck media volume to 20% while recording"),
                   isOn: $model.settings.duckMediaOnRecord)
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
            Picker(l.text("听写整理预设", "Dictation Preset"), selection: $model.settings.dictationPreset) {
                Text(l.text("默认（自然段落与口述列表）", "Default (natural prose)")).tag(nil as TextPreset?)
                Text(TextPreset.organizePoints.title(l)).tag(Optional(TextPreset.organizePoints))
                Text(TextPreset.organizeTodo.title(l)).tag(Optional(TextPreset.organizeTodo))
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
        HTSettingsGroup(l.text("单机纯离线隐私锁", "Pure Offline Privacy Lock")) {
            Toggle(l.text("开启单机纯离线模式（物理阻断一切外发网络请求）",
                          "Enable Pure Offline Mode (physically block all outbound network traffic)"),
                   isOn: $model.settings.pureOfflineMode)
            Text(l.text(
                "开启后，传输层门闸会物理拦截全部云端与第三方 API 请求，所有听写与改词学习强制在此 Mac 本地运行；关闭后自动恢复原有的服务方式。",
                "When enabled, a transport-level network gate blocks all cloud and third-party API calls, running dictation and learning strictly on this Mac."
            ))
            .foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
        }

        HTSettingsGroup(l.text("上下文感知（默认关闭）", "Context Awareness (Off by default)")) {
            Toggle(l.text("参考输入框前文（优化专有名词拼写与半句续写标点）",
                          "Reference preceding text before cursor (improves names & mid-sentence punctuation)"),
                   isOn: $model.settings.contextAwareDictation)
            Text(l.text(
                "默认关闭。开启后仅读取当前焦点输入框光标前最多 120 个字符，并在本机先行脱敏 API Key、口令、高熵令牌（替换为 [REDACTED]）及手机号、身份证号、银行卡号（替换为 [NUM]），密码框与终端永不读取。",
                "Off by default. When enabled, reads up to 120 characters before the cursor and locally redacts API keys, passwords, tokens ([REDACTED]) and phone/ID/card numbers ([NUM]) before sending. Password fields and terminals are never read."
            ))
            .foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
        }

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
                Button(model.historyIndex.isEmpty && model.historyError != nil
                       ? (model.cloud.canRestoreHistoryFromCloud
                          ? l.text("重建并从云端恢复…", "Rebuild & Restore…")
                          : l.text("重建历史库…", "Rebuild Archive…"))
                       : l.text("清空历史…", "Clear History…")) { confirmClear = true }
                    .disabled(model.historyIndex.isEmpty && model.historyError == nil)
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
                let cmdShortcut = model.settings.commandBarShortcut ?? MacHotkeyMonitor.defaultCommandBarShortcut
                if binding.matches(cmdShortcut) {
                    return l.text("已用于文字指令浮条。", "Already assigned to Command Bar.")
                }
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
        if let dialect = SpokenDialect.find(identifier), identifier != "yue-Hant-HK" {
            return l.usesChinese ? dialect.chinese : dialect.english
        }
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
