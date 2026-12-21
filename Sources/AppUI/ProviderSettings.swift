import DictationContracts
import SwiftUI

/// Holds only new input. Saving and confirming removal are scoped to the original provider.
@MainActor struct ProviderKeyEditor {
    enum Presentation { case empty, saved, replacing }

    private var owner: ProviderID?
    private var draft = ""
    var urlDraft: String?

    private var replacing = false
    private(set) var removing: ProviderID?

    func presentation(for provider: ProviderID, configured: Bool) -> Presentation {
        guard configured else { return .empty }
        return owner == provider && replacing ? .replacing : .saved
    }

    func text(for provider: ProviderID) -> String { owner == provider ? draft : "" }

    mutating func replace(_ provider: ProviderID) {
        self = Self()
        owner = provider
        replacing = true
    }

    mutating func update(_ value: String, for provider: ProviderID, in model: PreferencesModel) {
        guard model.settings.provider == provider, removing == nil,
              presentation(for: provider, configured: model.configuredProviders.contains(provider)) != .saved
        else { return }
        owner = provider
        draft = value
        model.credentialMessage = nil
    }

    func canSave(_ provider: ProviderID, url: String = "") -> Bool {
        if provider == .qwen && QwenEndpoint(urlDraft ?? url) == nil { return false }
        return removing == nil && !text(for: provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    mutating func save(_ provider: ProviderID, in model: PreferencesModel) {
        guard model.settings.provider == provider, canSave(provider, url: model.settings.qwenBaseURL),
              replacing == model.configuredProviders.contains(provider) else { return }
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = QwenEndpoint(urlDraft ?? model.settings.qwenBaseURL)
        if model.onSaveKey(value, provider) {
            if provider == .qwen, let endpoint { model.settings.qwenBaseURL = endpoint.baseURL }
            self = Self()
        }
    }

    mutating func requestRemoval(_ provider: ProviderID) {
        self = Self()
        removing = provider
    }

    mutating func confirmRemoval(of provider: ProviderID, in model: PreferencesModel) {
        guard removing == provider else { return }
        self = Self()
        guard model.settings.provider == provider, model.configuredProviders.contains(provider) else { return }
        model.onRemoveKey(provider)
    }
}

@MainActor struct ProviderSettings: View {
    @ObservedObject var model: PreferencesModel
    @Binding var editor: ProviderKeyEditor
    @State private var showAdvanced = false
    @State private var showUsageDetails = false
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    private var provider: ProviderID { model.settings.provider }
    private var cloud: CloudAccountModel { model.cloud }

    var body: some View {
        if cloud.signedIn {
            signedInServiceChoice
            offlineFallbackSection
            DisclosureGroup(l.text("高级：自己的 API Key", "Advanced: Own API Keys"), isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 22) {
                    byokSections(signedIn: true)
                }
                .padding(.top, 14)
            }
            .onAppear {
                showAdvanced = model.settings.serviceRoute == .byok
            }
            .onChange(of: model.settings.serviceRoute) { _, route in
                if route == .byok { showAdvanced = true }
            }
        } else {
            signedOutBanner
            signedOutServiceChoice
            offlineFallbackSection
            if model.settings.serviceRoute != .offline {
                byokSections(signedIn: false)
            }
        }
    }

    private var signedOutBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "cloud")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(HTTheme.accent)
            Text(l.text("受邀账号可直接使用 HeyType 云端模型并同步多端词典。",
                        "Invited accounts can use HeyType Cloud models directly and sync dictionaries."))
                .font(.callout)
                .foregroundStyle(HTTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(l.text("登录以使用 HeyType 云端", "Sign in to use HeyType Cloud")) {
                model.settingsPage = .account
            }
            .buttonStyle(HTButtonStyle(primary: true))
        }
        .padding(12)
        .background(HTTheme.mint, in: RoundedRectangle(cornerRadius: 11))
    }

    @ViewBuilder private var signedInServiceChoice: some View {
        HTSettingsGroup(l.text("模型服务", "Model service")) {
            VStack(alignment: .leading, spacing: 10) {
                routeOption(
                    selected: model.settings.serviceRoute == .cloud,
                    title: l.text("HeyType 云端（推荐）", "HeyType Cloud (Recommended)"),
                    subtitle: cloud.usageLine(l),
                    action: { cloud.onChooseRoute(.cloud) }
                )

                if cloud.usage != nil {
                    Button {
                        showUsageDetails.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: showUsageDetails ? "chevron.down" : "chevron.right")
                                .font(.caption2)
                            Text(l.text("查看具体 Token 与音频用量", "Show exact token & audio usage"))
                                .font(.caption)
                        }
                        .foregroundStyle(HTTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 26)

                    if showUsageDetails {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(cloud.usageDetails(l), id: \.self) { detail in
                                Text(detail).font(.caption).foregroundStyle(HTTheme.muted).monospacedDigit()
                            }
                        }
                        .padding(.leading, 26)
                    }
                }

                if cloud.upgradeRequired {
                    Text(DictationError.upgradeRequired.description(in: l))
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding(.leading, 26)
                }

                Divider()

                routeOption(
                    selected: model.settings.serviceRoute == .byok,
                    title: l.text("使用自己的 API Key（\(provider.title)）",
                                  "Use my own API key (\(provider.title))"),
                    subtitle: model.configuredProviders.contains(provider)
                        ? l.text("已配置 \(provider.title) 密钥", "\(provider.title) key configured")
                        : l.text("尚未保存 \(provider.title) 密钥", "No \(provider.title) key saved yet"),
                    action: {
                        showAdvanced = true
                        cloud.onChooseRoute(.byok)
                    }
                )

                Divider()

                offlineRouteOption
            }
        }
    }

    @ViewBuilder private var signedOutServiceChoice: some View {
        HTSettingsGroup(l.text("模型服务", "Model service")) {
            VStack(alignment: .leading, spacing: 10) {
                routeOption(
                    selected: model.settings.serviceRoute != .offline,
                    title: l.text("使用自己的 API Key（\(provider.title)）",
                                  "Use my own API key (\(provider.title))"),
                    subtitle: model.configuredProviders.contains(provider)
                        ? l.text("已配置 \(provider.title) 密钥", "\(provider.title) key configured")
                        : l.text("尚未保存 \(provider.title) 密钥", "No \(provider.title) key saved yet"),
                    action: { cloud.onChooseRoute(.byok) }
                )
                Divider()
                offlineRouteOption
            }
        }
    }

    private var offlineRouteOption: some View {
        VStack(alignment: .leading, spacing: 8) {
            routeOption(
                selected: model.settings.serviceRoute == .offline,
                title: l.text("Apple 本机离线识别（0 MB 额外体积）", "Apple On-Device Offline (0 MB extra download)"),
                subtitle: l.text("使用 macOS 系统内置端侧语音引擎与个人词典热词，支持智能听写与逐字转写，录音不出本机。",
                                 "Uses macOS built-in on-device speech engine and your personal dictionary for Dictate and Verbatim. Audio never leaves this Mac."),
                action: { cloud.onChooseRoute(.offline) }
            )
            if model.settings.serviceRoute == .offline, model.offlineCacheBytes > 0 {
                offlineCacheRow
                    .padding(.leading, 26)
            }
        }
    }

    @ViewBuilder private var offlineFallbackSection: some View {
        if model.settings.serviceRoute != .offline {
            HTSettingsGroup(l.text("离线兜底", "Offline fallback")) {
                Toggle(l.text("断网或飞行模式时自动改用 Apple 本机离线识别",
                              "Automatically fall back to Apple On-Device Speech when offline"),
                       isOn: $model.settings.offlineFallback)
                note(l.text("开启后，在飞机上、无网或无法连接云端接口时，智能听写与逐字转写会自动切换至系统端侧语音引擎并注入个人词典（按需编译，关闭后自动卸载缓存）。",
                            "When offline or unable to reach the server, Dictate and Verbatim automatically run on Apple's built-in on-device speech engine with your personal dictionary (compiled on demand and unloaded automatically when disabled)."))
                if model.offlineCacheBytes > 0 {
                    offlineCacheRow
                        .padding(.top, 4)
                }
            }
        }
    }

    private var offlineCacheRow: some View {
        let sizeText = ByteCountFormatter.string(fromByteCount: model.offlineCacheBytes, countStyle: .file)
        return HStack(spacing: 10) {
            Text(l.text("已缓存离线词典模型（\(sizeText)）", "Offline dictionary model cached (\(sizeText))"))
                .font(.caption)
                .foregroundStyle(HTTheme.muted)
            Spacer(minLength: 8)
            Button(l.text("卸载缓存", "Unload Cache")) {
                model.onClearOfflineCache()
            }
            .buttonStyle(HTButtonStyle())
            .controlSize(.small)
        }
    }

    private func routeOption(selected: Bool, title: String, subtitle: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? HTTheme.accent : HTTheme.muted)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 14, weight: selected ? .semibold : .regular))
                        .foregroundStyle(HTTheme.ink)
                    if let subtitle {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(HTTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func byokSections(signedIn: Bool) -> some View {
        HTSettingsGroup(l.text("供应商", "Provider")) {
            row(l.text("连接方式", "Connect to")) {
                Picker(l.text("连接方式", "Connect to"), selection: $model.settings.provider) {
                    ForEach(ProviderID.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented)
            }
            if provider == .qwen { qwenURLRow }
            keyRow(for: provider)
                .id(provider)
        }
        HTSettingsGroup(l.text("模型", "Models")) {
            if signedIn {
                note(l.text("仅在使用自己的 Key 时生效。", "Applies only when using your own API key."))
            }
            if provider == .google {
                googleModels
            } else if provider == .qwen {
                qwenModels
            } else {
                fixedModel(l.text("智能听写与随便问", "Dictation & Ask"), "GPT Audio 1.5")
                fixedModel(l.text("翻译与选区改写", "Translate & rewrite"), "GPT Audio 1.5")
                fixedModel(l.text("逐字转写", "Verbatim"), "GPT Transcribe")
                if model.settings.vocabulary.count > 997 {
                    note(l.text("OpenAI 逐字稿最多参考最近 998 条，指定语言时为 997 条。",
                                "OpenAI verbatim uses the latest 998 terms, or 997 with a language hint."))
                }
            }
        }
        HTSettingsGroup(l.text("数据安全", "Data security")) {
            VStack(alignment: .leading, spacing: 8) {
                securityNote("lock", l.text("各供应商的密钥分别加密保存在这台 Mac 上，绝不上传。",
                                            "Keys for each provider are encrypted separately on this Mac and never uploaded."))
                if signedIn && model.settings.serviceRoute == .cloud {
                    securityNote("cloud", l.text(
                        "使用 HeyType 云端时，录音会发送到 HeyType 服务器和模型供应商处理，处理后不保存。",
                        "With HeyType Cloud, audio is sent to HeyType and the model provider for processing and is never stored."))
                } else {
                    securityNote("arrow.up.right", l.text(
                        "使用自己的 Key 听写时，录音、适用的词条和允许引用的选区会直接发送给 \(provider.title)。",
                        "With your own key, audio, relevant terms and permitted selections go directly to \(provider.title)."))
                }
            }
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title).frame(width: l.usesChinese ? 94 : 124, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var qwenURL: String {
        editor.urlDraft ?? (model.settings.qwenBaseURL.isEmpty ? QwenEndpoint.template : model.settings.qwenBaseURL)
    }

    private var qwenUS: Bool { QwenEndpoint(qwenURL)?.isUS == true }

    private var qwenURLRow: some View {
        let saved = editor.presentation(for: .qwen, configured: model.configuredProviders.contains(.qwen)) == .saved
        return VStack(alignment: .leading, spacing: 6) {
            row("API URL") {
                if saved {
                    Text(qwenURL).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } else {
                    TextField("API URL", text: Binding(get: { qwenURL }, set: { editor.urlDraft = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                }
            }
            if !saved {
                note(l.text("将 {workspaceId} 换成真实业务空间 ID。北京用 cn-beijing，新加坡改为 ap-southeast-1，美国改为 us-east-1。请使用同地域的 API Key。",
                            "Replace {workspaceId} with your workspace ID. Use cn-beijing for Beijing, ap-southeast-1 for Singapore or us-east-1 for Virginia, with a key from the same region."))
                if qwenURL != QwenEndpoint.template && QwenEndpoint(qwenURL) == nil {
                    Text(l.text("请输入有效的百炼业务空间 HTTPS 地址。", "Enter a valid HTTPS URL for a Bailian workspace."))
                        .foregroundStyle(.red).font(.callout)
                }
            }
        }
    }

    @ViewBuilder private func keyRow(for id: ProviderID) -> some View {
        let state = editor.presentation(for: id, configured: model.configuredProviders.contains(id))
        VStack(alignment: .leading, spacing: 6) {
            row("API Key") {
                if state == .saved {
                    HStack(spacing: 12) {
                        Label(l.text("已加密保存", "Encrypted"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(HTTheme.accent)
                        Spacer(minLength: 0)
                        Button(id == .qwen ? l.text("修改配置", "Edit") : l.text("修改密钥", "Change key")) {
                            model.credentialMessage = nil
                            editor.replace(id)
                        }
                        Button(l.text("移除…", "Remove…"), role: .destructive) {
                            model.credentialMessage = nil
                            editor.requestRemoval(id)
                        }
                        .buttonStyle(.plain).foregroundStyle(Color.red)
                        .accessibilityLabel(l.text("移除 \(id.title) 密钥", "Remove \(id.title) key"))
                    }
                } else {
                    HStack(spacing: 8) {
                        SecureKeyField(
                            text: Binding(get: { editor.text(for: id) },
                                          set: { editor.update($0, for: id, in: model) }),
                            label: "\(id.title) API Key",
                            prompt: state == .replacing
                                ? l.text("输入新的 \(id.title) 密钥", "New \(id.title) key")
                                : l.text("输入或粘贴 \(id.title) 密钥", "Enter your \(id.title) key"),
                            focusOnCreation: state == .replacing,
                            onSubmit: { editor.save(id, in: model) }
                        )
                        .frame(maxWidth: .infinity).frame(height: 32)
                        if state == .replacing {
                            Button(l.text("取消", "Cancel")) {
                                editor = ProviderKeyEditor()
                                model.credentialMessage = nil
                            }
                        }
                        Button(l.text("保存", "Save")) { editor.save(id, in: model) }
                            .buttonStyle(HTButtonStyle(primary: true))
                            .disabled(!editor.canSave(id, url: model.settings.qwenBaseURL))
                    }
                }
            }
            if let message = model.credentialMessage {
                Text(message).font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if state == .replacing {
                note(l.text("保存新密钥前，原密钥仍可使用。", "Your current key stays in use until you save the new one."))
            }
        }
    }

    @ViewBuilder private var googleModels: some View {
        let label = l.text("智能听写", "Smart dictation")
        row(label) {
            Picker(label, selection: $model.settings.googleModel) {
                ForEach(GoogleDictationModel.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden()
        }
        if model.settings.googleModel == .transcribe {
            flashPicker(l.text("文风润色", "Style polishing"), $model.settings.googlePolishModel)
                .help(l.text("仅设置个人文风或书写变体后使用。", "Used only with a writing style or writing variant."))
        }
        flashPicker(l.text("随便问", "Ask by Voice"), $model.settings.googleAskModel, options: GoogleFlashModel.options(for: .ask))
        flashPicker(l.text("翻译", "Translation"), $model.settings.googleTranslationModel, options: GoogleFlashModel.options(for: .translate))
        flashPicker(l.text("选区改写", "Rewrite selection"), $model.settings.googleRewriteModel, options: GoogleFlashModel.options(for: .rewrite))
        fixedModel(l.text("逐字转写", "Verbatim"), "Gemini Transcribe 1")
        if model.settings.googleModel == .transcribe {
            note(l.text("逐字转写和 SMART 最多参考最近添加的 1,000 个词条。",
                        "Verbatim and SMART use up to 1,000 of the most recently added terms."))
        } else {
            note(l.text("逐字转写最多参考最近添加的 1,000 个词条。",
                        "Verbatim uses up to 1,000 of the most recently added terms."))
        }
    }

    private func flashPicker(_ label: String, _ selection: Binding<GoogleFlashModel>,
                             options: [GoogleFlashModel] = GoogleFlashModel.allCases) -> some View {
        row(label) {
            Picker(label, selection: selection) {
                ForEach(options, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden()
        }
    }

    @ViewBuilder private var qwenModels: some View {
        let label = l.text("智能听写", "Smart dictation")
        row(label) {
            Picker(label, selection: $model.settings.qwenModel) {
                ForEach(QwenDictationModel.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden()
        }
        qwenOmniPicker(l.text("随便问", "Ask by Voice"), $model.settings.qwenAskModel)
        qwenOmniPicker(l.text("翻译", "Translation"), $model.settings.qwenTranslationModel)
        qwenOmniPicker(l.text("选区改写", "Rewrite selection"), $model.settings.qwenRewriteModel)
        fixedModel(l.text("逐字转写", "Verbatim"), "Qwen Audio 3.1 ASR Flash")
        if model.settings.qwenModel == .asrPolish {
            note(l.text("逐字转写与智能听写（ASR 阶段）最多使用最近 2,000 个有效热词，润色阶段使用 Qwen3.8 Flash。",
                        "Verbatim and smart dictation (ASR step) use up to 2,000 recent eligible hotwords, polished by Qwen3.8 Flash."))
        } else {
            note(l.text("逐字转写最多使用最近 2,000 个有效热词。",
                        "Verbatim uses up to 2,000 recent eligible terms."))
        }
    }

    private func qwenOmniPicker(_ label: String, _ selection: Binding<QwenOmniModel>) -> some View {
        row(label) {
            Picker(label, selection: selection) {
                ForEach(QwenOmniModel.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden()
        }
    }

    private func fixedModel(_ title: String, _ name: String) -> some View {
        row(title) {
            Text(name).foregroundStyle(HTTheme.muted).padding(.leading, 9)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func securityNote(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).frame(width: 14).foregroundStyle(HTTheme.muted)
            note(text)
        }
    }
}
