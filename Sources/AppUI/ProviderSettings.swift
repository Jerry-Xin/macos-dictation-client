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
    @State private var showUsageDetails = false
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    private var provider: ProviderID { model.settings.provider }
    private var cloud: CloudAccountModel { model.cloud }

    private var effectiveRoute: ServiceRoute {
        if cloud.signedIn {
            return model.settings.serviceRoute
        }
        return model.settings.serviceRoute == .offline ? .offline : .byok
    }

    var body: some View {
        pureOfflineLockBanner
        if !cloud.signedIn && !model.settings.pureOfflineMode {
            signedOutBanner
        }
        serviceModeSection
        switch effectiveRoute {
        case .cloud:
            offlineFallbackSection
            dataSecuritySection(for: .cloud)
        case .byok:
            byokProviderSection
            byokModelsSection
            offlineFallbackSection
            dataSecuritySection(for: .byok)
        case .offline:
            offlineEngineSection
            dataSecuritySection(for: .offline)
        }
    }

    private var pureOfflineLockBanner: some View {
        HTSettingsGroup(l.text("单机纯离线隐私锁", "Pure Offline Privacy Lock")) {
            Toggle(
                l.text("开启单机纯离线模式（物理阻断一切外发网络请求）",
                       "Pure Offline Mode (physically block all outbound network requests)"),
                isOn: $model.settings.pureOfflineMode
            )
            note(model.settings.pureOfflineMode
                ? l.text("当前已锁定为单机纯离线：所有网络请求均在传输层被物理拦截，听写临时强制走本机离线引擎，关闭后自动恢复原服务方式。",
                         "Locked to Pure Offline: outbound network traffic is blocked at the transport gate and dictation runs strictly on-device until unlocked.")
                : l.text("开启后立即阻断所有云端与第三方 API 网络连接，强制仅使用本机离线识别与本地改词学习。",
                         "When enabled, blocks all cloud and third-party network calls and runs strictly on-device."))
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

    private var serviceModeSection: some View {
        HTSettingsGroup(l.text("服务方式", "Service mode")) {
            VStack(alignment: .leading, spacing: 11) {
                if cloud.signedIn {
                    routeOption(
                        selected: effectiveRoute == .cloud,
                        title: l.text("HeyType 云端（推荐）", "HeyType Cloud (Recommended)"),
                        subtitle: cloud.usageLine(l),
                        action: { cloud.onChooseRoute(.cloud) }
                    )

                    if effectiveRoute == .cloud, cloud.usage != nil {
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

                    if effectiveRoute == .cloud, cloud.upgradeRequired {
                        Text(DictationError.upgradeRequired.description(in: l))
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .padding(.leading, 26)
                    }

                    Divider()
                }

                routeOption(
                    selected: effectiveRoute == .byok,
                    title: l.text("使用自己的 API Key", "Use my own API key"),
                    subtitle: byokOptionSubtitle,
                    action: { cloud.onChooseRoute(.byok) }
                )

                Divider()

                routeOption(
                    selected: effectiveRoute == .offline && model.settings.offlineEngine == .apple,
                    title: l.text("Apple 系统原生离线", "Apple Native On-Device"),
                    subtitle: l.text("0 MB 下载 · 极低耗电与内存 · 使用 macOS 系统内置语音引擎与个人词典，录音不出本机。",
                                     "0 MB download · Minimal power & RAM · Uses macOS built-in speech engine and personal dictionary."),
                    action: {
                        model.settings.offlineEngine = .apple
                        cloud.onChooseRoute(.offline)
                    }
                )

                Divider()

                routeOption(
                    selected: effectiveRoute == .offline && model.settings.offlineEngine == .zipformer,
                    title: l.text("Zipformer 中英双语离线", "Zipformer Bilingual Offline"),
                    subtitle: zipformerOptionSubtitle,
                    action: {
                        model.settings.offlineEngine = .zipformer
                        cloud.onChooseRoute(.offline)
                    }
                )
            }
        }
    }

    private var zipformerOptionSubtitle: String {
        if case let .installed(bytes) = model.zipformerState {
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return l.text("中英混说增强 · 自动标点 + 个人词典热词（已安装离线语音包 \(size)），录音不出本机。",
                          "Enhanced zh-en code-switching · Auto punctuation & dictionary hotwords (installed: \(size)).")
        }
        return l.text("中英混说增强 · 自动标点 + 个人词典热词（需按需下载约 130 MB 离线语音包），录音不出本机。",
                      "Enhanced zh-en code-switching · Auto punctuation & dictionary hotwords (~130 MB optional pack).")
    }

    private var byokOptionSubtitle: String {
        if effectiveRoute == .byok {
            return model.configuredProviders.contains(provider)
                ? l.text("当前选定 \(provider.title) · 已加密保存密钥", "Active: \(provider.title) · Key saved on this Mac")
                : l.text("当前选定 \(provider.title) · 请在下方填写 API Key", "Active: \(provider.title) · Enter your API key below")
        }
        let configuredNames = ProviderID.allCases
            .filter { model.configuredProviders.contains($0) }
            .map(\.title)
        if !configuredNames.isEmpty {
            let joined = configuredNames.joined(separator: l.usesChinese ? "、" : ", ")
            return l.text("支持 Google、OpenAI、Qwen · 已保存 \(joined) 密钥",
                          "Supports Google, OpenAI, Qwen · Saved: \(joined)")
        }
        return l.text("支持配置 Google、OpenAI 或 Qwen 密钥，直连模型供应商。",
                      "Configure your own Google, OpenAI or Qwen API key.")
    }

    private var offlineFallbackSection: some View {
        HTSettingsGroup(l.text("离线兜底", "Offline fallback")) {
            Toggle(l.text("断网或飞行模式时自动改用本机离线识别",
                          "Automatically fall back to on-device speech when offline"),
                   isOn: $model.settings.offlineFallback)
            if model.settings.offlineFallback {
                row(l.text("兜底引擎", "Fallback engine")) {
                    Picker(l.text("兜底引擎", "Fallback engine"), selection: $model.settings.offlineEngine) {
                        Text(l.text("Apple 系统原生（0 MB · 省电）", "Apple Native (0 MB)")).tag(OfflineEngine.apple)
                        Text(l.text("Zipformer 中英双语（增强）", "Zipformer Bilingual")).tag(OfflineEngine.zipformer)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
            }
            if model.settings.offlineFallback, model.settings.offlineEngine == .zipformer {
                note(l.text("断网时优先使用 Zipformer 中英双语引擎（无需手动切换中英文，闲置 3 分钟自动释放内存）；若语音包尚未下载完成，会自动回退至 Apple 系统原生离线兜底。",
                            "Prefers Zipformer bilingual offline engine when disconnected (auto-unloads RAM after 3 min idle); falls back to Apple Native if the pack is not downloaded yet."))
                Divider()
                zipformerPackRow
            } else {
                note(l.text("开启后，在飞机上、无网或无法连接云端接口时，智能听写与逐字转写会自动切换至系统端侧语音引擎并注入个人词典（按需编译，关闭后自动卸载缓存）。",
                            "When offline or unable to reach the server, Dictate and Verbatim automatically run on Apple's built-in on-device speech engine with your personal dictionary (compiled on demand and unloaded automatically when disabled)."))
                if model.offlineCacheBytes > 0 {
                    Divider()
                    offlineCacheRow
                }
            }
        }
    }

    @ViewBuilder private var offlineEngineSection: some View {
        if model.settings.offlineEngine == .zipformer {
            zipformerEngineSection
        } else {
            appleOfflineEngineSection
        }
    }

    private var zipformerEngineSection: some View {
        HTSettingsGroup(l.text("Zipformer 离线增强包", "Zipformer offline pack")) {
            row(l.text("支持模式", "Supported modes")) {
                Text(l.text("智能听写、逐字转写（中英混说自动识别 + 自动标点，无需手动切语种）",
                            "Smart Dictation & Verbatim (automatic zh-en code-switching + punctuation)"))
                    .foregroundStyle(HTTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            row(l.text("词典与内存", "Dictionary & RAM")) {
                Text(l.text("BPE 热词束搜索 + 拼音同音词典纠偏 · 闲置 3 分钟自动卸载推理内存",
                            "BPE hotword beam search + Pinyin homophone matching · Auto-unloads RAM after 3 min idle"))
                    .foregroundStyle(HTTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            zipformerPackRow
        }
    }

    @ViewBuilder private var zipformerPackRow: some View {
        switch model.zipformerState {
        case .notInstalled:
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(l.text("Zipformer 中英双语语音包（约 130 MB 下载）",
                                "Zipformer Bilingual Speech Pack (~130 MB download)"))
                        .font(.system(size: 13, weight: .medium))
                    Text(l.text("按需下载并经 SHA-256 校验后保存在本机，可随时一键删除释放空间。",
                                "Downloaded on demand, SHA-256 verified, and removable anytime."))
                        .font(.caption)
                        .foregroundStyle(HTTheme.muted)
                }
                Spacer(minLength: 8)
                Button(l.text("下载语音包", "Download Pack")) {
                    model.onDownloadZipformer()
                }
                .buttonStyle(HTButtonStyle(primary: true))
            }
        case let .downloading(done, total):
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    let doneText = ByteCountFormatter.string(fromByteCount: done, countStyle: .file)
                    let totalText = ByteCountFormatter.string(fromByteCount: max(done, total), countStyle: .file)
                    let pctText = String(format: "%.2f%%", total > 0 ? min(100, Double(done) / Double(total) * 100) : 0)
                    Text(l.text("正在下载离线语音包… \(doneText) / \(totalText)（\(pctText)）",
                                "Downloading speech pack… \(doneText) / \(totalText) (\(pctText))"))
                        .font(.callout)
                        .monospacedDigit()
                    Spacer()
                    Button(l.text("取消", "Cancel")) {
                        model.onCancelZipformerDownload()
                    }
                    .buttonStyle(HTButtonStyle())
                    .controlSize(.small)
                }
                ProgressView(value: Double(done), total: Double(max(1, max(done, total))))
            }
        case .extracting:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(l.text("正在解压离线语音包…", "Extracting speech pack…"))
                    .font(.callout)
                    .foregroundStyle(HTTheme.muted)
            }
        case .verifying:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(l.text("正在进行 SHA-256 完整性校验…", "Verifying SHA-256 integrity…"))
                    .font(.callout)
                    .foregroundStyle(HTTheme.muted)
            }
        case let .installed(bytes):
            let sizeText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            HStack(spacing: 10) {
                Label(l.text("语音包已就绪（占用 \(sizeText)）", "Speech pack ready (\(sizeText) on disk)"),
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(HTTheme.accent)
                Spacer(minLength: 8)
                Button(l.text("删除语音包", "Delete Pack")) {
                    model.onDeleteZipformer()
                }
                .buttonStyle(HTButtonStyle())
                .controlSize(.small)
            }
        case let .failed(message):
            HStack(spacing: 12) {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(l.text("重新下载", "Retry Download")) {
                    model.onDownloadZipformer()
                }
                .buttonStyle(HTButtonStyle(primary: true))
            }
        }
    }

    private var appleOfflineEngineSection: some View {
        let sizeText = ByteCountFormatter.string(fromByteCount: model.offlineCacheBytes, countStyle: .file)
        return HTSettingsGroup(l.text("Apple 原生离线引擎与缓存", "Apple on-device engine & cache")) {
            row(l.text("支持模式", "Supported modes")) {
                Text(offlineSupportedModesText)
                    .foregroundStyle(HTTheme.muted)
            }
            row(l.text("词典增强", "Dictionary")) {
                Text(l.text("自动结合最近 128 个个人词典热词增强句中识别（平时 0 内存占用）",
                            "Boosts up to 128 recent personal dictionary terms mid-sentence (0 MB idle RAM)"))
                    .foregroundStyle(HTTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            row(l.text("词典缓存", "LM cache")) {
                if model.offlineCacheBytes > 0 {
                    HStack(spacing: 12) {
                        Text(l.text("已占用 \(sizeText)", "\(sizeText) on disk"))
                            .foregroundStyle(HTTheme.muted)
                        Spacer(minLength: 8)
                        Button(l.text("卸载缓存", "Unload Cache")) {
                            model.onClearOfflineCache()
                        }
                        .buttonStyle(HTButtonStyle())
                        .controlSize(.small)
                    }
                } else {
                    Text(l.text("未占用空间（首次离线识别时按需生成）",
                                "0 MB on disk (compiled on first offline dictation)"))
                        .foregroundStyle(HTTheme.muted)
                }
            }
        }
    }

    private var offlineSupportedModesText: String {
        if #available(macOS 26.0, *) {
            return l.text("智能听写、逐字转写（启用 Apple 智能后支持离线翻译）",
                          "Smart Dictation, Verbatim (and offline Translate with Apple Intelligence)")
        }
        return l.text("智能听写、逐字转写", "Smart Dictation, Verbatim")
    }

    private var offlineCacheRow: some View {
        let sizeText = ByteCountFormatter.string(fromByteCount: model.offlineCacheBytes, countStyle: .file)
        return HStack(spacing: 10) {
            Text(l.text("已缓存离线词典模型（\(sizeText)）", "Offline dictionary model cached (\(sizeText))"))
                .font(.callout)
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

    private var byokProviderSection: some View {
        HTSettingsGroup(l.text("供应商与密钥", "Provider & API Key")) {
            row(l.text("模型供应商", "Provider")) {
                Picker(l.text("模型供应商", "Provider"), selection: $model.settings.provider) {
                    ForEach(ProviderID.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented)
            }
            if provider == .qwen {
                qwenURLRow
            } else {
                BYOKBaseURLRow(model: model, provider: provider)
                    .id("baseurl-\(provider.rawValue)")
            }
            keyRow(for: provider)
                .id(provider)
            if model.configuredProviders.contains(provider) {
                connectionTestRow(for: provider)
            }
        }
    }

    @ViewBuilder private func connectionTestRow(for id: ProviderID) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            row(l.text("连通性检测", "Connectivity")) {
                HStack(spacing: 10) {
                    Button(model.testingConnection
                           ? l.text("正在测试…", "Testing…")
                           : l.text("测试连接", "Test Connection")) {
                        model.onTestConnection(id)
                    }
                    .disabled(model.testingConnection || model.settings.pureOfflineMode)
                    if model.settings.pureOfflineMode {
                        Text(l.text("单机纯离线已开启", "Pure Offline active"))
                            .font(.caption)
                            .foregroundStyle(HTTheme.muted)
                    }
                }
            }
            if let testMsg = model.connectionTestMessage {
                Text(testMsg)
                    .font(.callout)
                    .foregroundStyle(model.connectionTestSucceeded ? HTTheme.accent : .red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var byokModelsSection: some View {
        HTSettingsGroup(l.text("实时流式与多模型配置", "Realtime Streaming & Models")) {
            Toggle(
                l.text("实时流式边说边出字（WebSocket）", "Live streaming dictation while speaking (WebSocket)"),
                isOn: $model.settings.realtimeStreamingEnabled
            )
            Toggle(
                l.text("流式结束后自动二段智能润色", "Automatically polish streaming draft on stop"),
                isOn: $model.settings.realtimePolishEnabled
            )
            .disabled(!model.settings.realtimeStreamingEnabled)

            if model.settings.realtimeStreamingEnabled {
                BYOKModelSlotEditor(
                    model: model,
                    provider: provider,
                    slot: .stream,
                    label: l.text("流式语音模型", "Streaming model")
                )
                .id("slot-\(provider.rawValue)-stream")

                if provider == .qwen, qwenUS {
                    note(l.text("美国（us-east-1）工作空间暂不支持流式 WebSocket，录音结束后将自动无缝回退至整段识别。",
                                "US (us-east-1) workspaces do not support realtime WebSockets and automatically fall back to batch processing."))
                }
            }

            Divider()

            BYOKModelSlotEditor(
                model: model,
                provider: provider,
                slot: .dictate,
                label: l.text("智能听写（整段）", "Smart dictation (batch)")
            )
            .id("slot-\(provider.rawValue)-dictate")

            BYOKModelSlotEditor(
                model: model,
                provider: provider,
                slot: .polish,
                label: l.text("文风与二段润色", "Polishing model")
            )
            .id("slot-\(provider.rawValue)-polish")

            BYOKModelSlotEditor(
                model: model,
                provider: provider,
                slot: .text,
                label: l.text("静默文字指令", "Text Command Bar")
            )
            .id("slot-\(provider.rawValue)-text")

            BYOKModelSlotEditor(
                model: model,
                provider: provider,
                slot: .verbatim,
                label: l.text("逐字转写", "Verbatim")
            )
            .id("slot-\(provider.rawValue)-verbatim")

            BYOKModelSlotEditor(
                model: model,
                provider: provider,
                slot: .ask,
                label: l.text("随便问", "Ask by Voice")
            )
            .id("slot-\(provider.rawValue)-ask")

            BYOKModelSlotEditor(
                model: model,
                provider: provider,
                slot: .translate,
                label: l.text("翻译", "Translation")
            )
            .id("slot-\(provider.rawValue)-translate")

            BYOKModelSlotEditor(
                model: model,
                provider: provider,
                slot: .rewrite,
                label: l.text("选区改写", "Rewrite selection")
            )
            .id("slot-\(provider.rawValue)-rewrite")

            byokHotwordCapabilityNote
        }
    }

    @ViewBuilder private var byokHotwordCapabilityNote: some View {
        switch provider {
        case .google:
            let dictateID = model.settings.modelID(.google, .dictate)
            if ModelCatalog.isTranscriptionModel(dictateID) {
                note(l.text("当前专用转写模型与逐字转写最多参考最近添加的 1,000 个词条。",
                            "Dedicated transcription models use up to 1,000 of the most recently added terms."))
            } else {
                note(l.text("逐字转写最多参考最近添加的 1,000 个词条；通用多模态听写最多参考 5,000 个词条。",
                            "Verbatim uses up to 1,000 recent terms; multimodal dictation uses up to 5,000 terms."))
            }
        case .qwen:
            let dictateID = model.settings.modelID(.qwen, .dictate)
            if ModelCatalog.isTranscriptionModel(dictateID) {
                note(l.text("ASR 转写阶段最多注入最近 2,000 个有效热词，随后使用润色模型整理。",
                            "ASR stage injects up to 2,000 recent eligible hotwords before polishing."))
            } else {
                note(l.text("逐字转写最多使用最近 2,000 个有效热词。",
                            "Verbatim uses up to 2,000 recent eligible terms."))
            }
        case .openAI:
            if model.settings.vocabulary.count > 997 {
                note(l.text("OpenAI 逐字转写模型最多参考最近 998 条词条（指定语言时为 997 条）。",
                            "OpenAI transcription models use up to 998 recent terms (997 with a language hint)."))
            } else {
                note(l.text("支持从预设列表切换模型或输入自定义模型 ID（流式专用模型与整段请求模型自动隔离校验）。",
                            "Switch between preset models or enter a custom model ID (streaming and batch IDs are validated separately)."))
            }
        }
    }

    private func dataSecuritySection(for route: ServiceRoute) -> some View {
        HTSettingsGroup(l.text("数据安全", "Data security")) {
            VStack(alignment: .leading, spacing: 8) {
                switch route {
                case .cloud:
                    securityNote("cloud", l.text(
                        "使用 HeyType 云端时，录音仅在请求期间加密发送至 HeyType 服务器与模型供应商处理，转写完成后立即丢弃，不保存音频或文本。",
                        "With HeyType Cloud, audio is encrypted in transit to HeyType and the model provider for processing and is never stored."))
                case .byok:
                    securityNote("lock", l.text(
                        "各供应商的密钥分别加密保存在这台 Mac 上，绝不上传。",
                        "Keys for each provider are encrypted separately on this Mac and never uploaded."))
                    securityNote("arrow.up.right", l.text(
                        "使用自己的 Key 听写时，录音、适用的词条和允许引用的选区会直接发送给 \(provider.title)。",
                        "With your own key, audio, relevant terms and permitted selections go directly to \(provider.title)."))
                case .offline:
                    securityNote("lock.shield", l.text(
                        "语音识别、口水词整理与个人词典匹配全程在此 Mac 本地完成，不产生任何网络请求。",
                        "Speech recognition, filler cleanup and personal dictionary matching run entirely on this Mac with zero network traffic."))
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

// MARK: - Custom HTTPS Base URL Editor with API Key Destination Warning

@MainActor private struct BYOKBaseURLRow: View {
    @ObservedObject var model: PreferencesModel
    let provider: ProviderID
    @State private var draft = ""
    @State private var editing = false
    @State private var error: String?

    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    private var savedURL: String { model.settings.baseURLs[provider.rawValue] ?? "" }
    private var officialURL: String { ServiceBaseURL.standard(provider) ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                Text("Base URL").frame(width: l.usesChinese ? 94 : 124, alignment: .leading)
                if !editing {
                    HStack(spacing: 8) {
                        Text(savedURL.isEmpty ? l.text("官方默认（\(officialURL)）", "Official (\(officialURL))") : savedURL)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(savedURL.isEmpty ? HTTheme.muted : HTTheme.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button(l.text("自定义…", "Customize…")) {
                            draft = savedURL
                            error = nil
                            editing = true
                        }
                        .controlSize(.small)
                        if !savedURL.isEmpty {
                            Button(l.text("恢复官方", "Reset")) {
                                model.settings.baseURLs.removeValue(forKey: provider.rawValue)
                                model.connectionTestMessage = nil
                            }
                            .controlSize(.small)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        TextField(officialURL, text: $draft)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                        Button(l.text("确认并保存", "Confirm & Save")) {
                            commit()
                        }
                        .buttonStyle(HTButtonStyle(primary: true))
                        .controlSize(.small)
                        Button(l.text("取消", "Cancel")) {
                            editing = false
                            error = nil
                        }
                        .controlSize(.small)
                    }
                }
            }
            if editing {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(l.text(
                        "安全警告：保存自定义地址后，你的 \(provider.title) API Key 与音频/文本内容将发送到该服务器。仅支持 HTTPS。",
                        "Security warning: Your \(provider.title) API key and audio/text payloads will be sent to this custom HTTPS host."
                    ))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func commit() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            model.settings.baseURLs.removeValue(forKey: provider.rawValue)
            model.connectionTestMessage = nil
            editing = false
            error = nil
            return
        }
        guard let normalized = ServiceBaseURL.normalize(trimmed, provider: provider) else {
            error = l.text("请输入有效的 HTTPS 根地址（不含查询参数或明文 HTTP）。",
                           "Enter a valid HTTPS origin URL without query parameters.")
            return
        }
        if normalized == officialURL {
            model.settings.baseURLs.removeValue(forKey: provider.rawValue)
        } else {
            model.settings.baseURLs[provider.rawValue] = normalized
        }
        model.connectionTestMessage = nil
        editing = false
        error = nil
    }
}

// MARK: - Unified BYOK Multi-Model Slot Picker + Custom Model ID + Protocol Family

@MainActor private struct BYOKModelSlotEditor: View {
    private static let customTag = "__custom_model_id__"

    @ObservedObject var model: PreferencesModel
    let provider: ProviderID
    let slot: ModelSlot
    let label: String

    @State private var isCustomMode = false
    @State private var customDraft = ""
    @State private var selectedFamily: ModelFamily?
    @State private var validationError: String?

    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    private var presets: [String] { ModelCatalog.presets(provider, slot) }
    private var activeID: String { model.settings.modelID(provider, slot) }

    private var pickerSelection: Binding<String> {
        Binding(
            get: {
                if isCustomMode || !presets.contains(activeID) {
                    return Self.customTag
                }
                return activeID
            },
            set: { chosen in
                validationError = nil
                if chosen == Self.customTag {
                    isCustomMode = true
                    customDraft = presets.contains(activeID) ? "" : activeID
                    selectedFamily = model.settings.models.streamFamily(provider)
                } else {
                    isCustomMode = false
                    applyPreset(chosen)
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                Text(label).frame(width: l.usesChinese ? 94 : 124, alignment: .leading)
                Picker(label, selection: pickerSelection) {
                    ForEach(presets, id: \.self) { id in
                        Text(displayName(for: id)).tag(id)
                    }
                    Divider()
                    Text(l.text("自定义模型 ID…", "Custom model ID…")).tag(Self.customTag)
                }
                .labelsHidden()
            }

            if isCustomMode || !presets.contains(activeID) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Spacer().frame(width: l.usesChinese ? 94 : 124)
                        TextField(
                            l.text("输入模型 ID（如 \(presets.first ?? "model-id")）", "Enter model ID"),
                            text: $customDraft
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .onAppear {
                            if customDraft.isEmpty && !presets.contains(activeID) {
                                customDraft = activeID
                            }
                            if selectedFamily == nil {
                                selectedFamily = model.settings.models.streamFamily(provider)
                            }
                        }

                        if slot == .stream {
                            Picker(
                                l.text("协议族", "Protocol"),
                                selection: Binding(
                                    get: { selectedFamily ?? ModelFamily.options(for: provider)[0] },
                                    set: { selectedFamily = $0 }
                                )
                            ) {
                                ForEach(ModelFamily.options(for: provider), id: \.self) { family in
                                    Text(familyTitle(family)).tag(family)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 170)
                        }

                        Button(l.text("应用", "Apply")) {
                            saveCustomID()
                        }
                        .buttonStyle(HTButtonStyle(primary: true))
                        .controlSize(.small)

                        if model.settings.modelOverrides[slot.key(provider)] != nil {
                            Button(l.text("重置", "Reset")) {
                                resetOverride()
                            }
                            .controlSize(.small)
                        }
                    }

                    if let validationError {
                        HStack {
                            Spacer().frame(width: l.usesChinese ? 106 : 136)
                            Text(validationError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
        }
    }

    private func applyPreset(_ presetID: String) {
        let key = slot.key(provider)
        model.settings.modelFamilies.removeValue(forKey: key)
        if presetID == ModelCatalog.defaultModel(provider, slot) {
            model.settings.modelOverrides.removeValue(forKey: key)
        } else {
            model.settings.modelOverrides[key] = presetID
        }
        // Keep legacy enum fields aligned when a matching standard enum case is chosen.
        switch (provider, slot) {
        case (.google, .dictate):
            if let m = GoogleDictationModel.allCases.first(where: { $0.modelID == presetID }) {
                model.settings.googleModel = m
                model.settings.modelOverrides.removeValue(forKey: key)
            }
        case (.google, .polish):
            if let m = GoogleFlashModel.allCases.first(where: { $0.modelID == presetID }) {
                model.settings.googlePolishModel = m
                model.settings.modelOverrides.removeValue(forKey: key)
            }
        case (.google, .ask):
            if let m = GoogleFlashModel.allCases.first(where: { $0.modelID == presetID }) {
                model.settings.googleAskModel = m
                model.settings.modelOverrides.removeValue(forKey: key)
            }
        case (.google, .translate):
            if let m = GoogleFlashModel.allCases.first(where: { $0.modelID == presetID }) {
                model.settings.googleTranslationModel = m
                model.settings.modelOverrides.removeValue(forKey: key)
            }
        case (.google, .rewrite):
            if let m = GoogleFlashModel.allCases.first(where: { $0.modelID == presetID }) {
                model.settings.googleRewriteModel = m
                model.settings.modelOverrides.removeValue(forKey: key)
            }
        case (.qwen, .dictate):
            if let m = QwenDictationModel.allCases.first(where: { $0.modelID == presetID }) {
                model.settings.qwenModel = m
                model.settings.modelOverrides.removeValue(forKey: key)
            }
        case (.qwen, .ask):
            if let m = QwenOmniModel.allCases.first(where: { $0.modelID == presetID }) {
                model.settings.qwenAskModel = m
                model.settings.modelOverrides.removeValue(forKey: key)
            }
        case (.qwen, .translate):
            if let m = QwenOmniModel.allCases.first(where: { $0.modelID == presetID }) {
                model.settings.qwenTranslationModel = m
                model.settings.modelOverrides.removeValue(forKey: key)
            }
        case (.qwen, .rewrite):
            if let m = QwenOmniModel.allCases.first(where: { $0.modelID == presetID }) {
                model.settings.qwenRewriteModel = m
                model.settings.modelOverrides.removeValue(forKey: key)
            }
        default:
            break
        }
    }

    private func saveCustomID() {
        let family = slot == .stream ? (selectedFamily ?? ModelFamily.options(for: provider).first) : nil
        guard let cleaned = ModelCatalog.cleanID(customDraft),
              ModelCatalog.accepts(cleaned, provider: provider, slot: slot, family: family) else {
            if slot != .stream, let cleaned = ModelCatalog.cleanID(customDraft), ModelCatalog.isStreamingOnly(cleaned) {
                validationError = l.text("流式专用模型（live/realtime/streaming）不能填入整段请求槽位。",
                                         "Realtime streaming models cannot be assigned to batch/request slots.")
            } else if slot == .stream {
                validationError = l.text("请输入有效的实时流式模型 ID 并选择匹配的协议族。",
                                         "Enter a valid streaming model ID and choose its protocol family.")
            } else {
                validationError = l.text("模型 ID 格式无效（仅允许字母、数字及 ._:/@-）。",
                                         "Invalid model ID format.")
            }
            return
        }
        let key = slot.key(provider)
        model.settings.modelOverrides[key] = cleaned
        if slot == .stream, let family {
            model.settings.modelFamilies[key] = family.rawValue
        }
        validationError = nil
        if presets.contains(cleaned) {
            isCustomMode = false
        }
    }

    private func resetOverride() {
        let key = slot.key(provider)
        model.settings.modelOverrides.removeValue(forKey: key)
        model.settings.modelFamilies.removeValue(forKey: key)
        isCustomMode = false
        customDraft = ""
        validationError = nil
    }

    private func displayName(for id: String) -> String {
        if let m = GoogleDictationModel.allCases.first(where: { $0.modelID == id }) { return "\(m.title) (\(id))" }
        if let m = GoogleFlashModel.allCases.first(where: { $0.modelID == id }) { return "\(m.title) (\(id))" }
        if let m = QwenDictationModel.allCases.first(where: { $0.modelID == id }) { return "\(m.title) (\(id))" }
        if let m = QwenOmniModel.allCases.first(where: { $0.modelID == id }) { return "\(m.title) (\(id))" }
        return id
    }

    private func familyTitle(_ family: ModelFamily) -> String {
        switch family {
        case .dashscopeASR: "DashScope ASR"
        case .qwenRealtime: "Qwen Omni Realtime"
        case .geminiTranscribeLive: "Gemini Transcribe Live"
        case .geminiLive: "Gemini Live"
        case .openAITranscription: "OpenAI Transcription"
        case .openAIRealtime: "OpenAI Realtime"
        }
    }
}
