import DictationContracts
import SwiftUI

@MainActor public final class PreferencesModel: ObservableObject {
    @Published public var settings: DictationSettings {
        didSet { onSettingsChange(settings) }
    }
    @Published public var microphoneAllowed = false
    @Published public var accessibilityAllowed = false
    @Published public var configuredProviders = Set<ProviderID>()
    @Published public var credentialMessage: String?

    public var onSaveKey: (String, ProviderID) -> Bool = { _, _ in false }
    public var onRemoveKey: (ProviderID) -> Void = { _ in }
    public var onRequestMicrophone: () -> Void = {}
    public var onRequestAccessibility: () -> Void = {}
    public var onSettingsChange: (DictationSettings) -> Void = { _ in }

    public init(settings: DictationSettings) {
        self.settings = settings
    }
}

public struct PreferencesView: View {
    @ObservedObject var model: PreferencesModel
    @State private var key = ""
    @State private var confirmKeyRemoval = false

    public init(model: PreferencesModel) {
        self.model = model
    }

    public var body: some View {
        TabView {
            Form {
                Section("直连 API") {
                    Picker("供应商", selection: $model.settings.provider) {
                        ForEach(ProviderID.allCases) { Text($0.title).tag($0) }
                    }
                    LabeledContent("密钥") {
                        Text(model.configuredProviders.contains(model.settings.provider) ? "已存入钥匙串" : "尚未设置")
                            .foregroundStyle(.secondary)
                    }
                    SecureField("输入 API Key", text: $key)
                        .onSubmit(saveKey)
                    HStack {
                        Button("保存密钥", action: saveKey).disabled(key.isEmpty)
                        if model.configuredProviders.contains(model.settings.provider) {
                            Button("移除本机密钥") { confirmKeyRemoval = true }
                        }
                    }
                    if let message = model.credentialMessage {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                    Text("音频和本次允许的选区会发给当前供应商。钥匙串分开保存两家的密钥。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("macOS 权限") {
                    permissionRow("麦克风", allowed: model.microphoneAllowed, action: model.onRequestMicrophone)
                    permissionRow("辅助功能", allowed: model.accessibilityAllowed, action: model.onRequestAccessibility)
                    Text("快捷键为 Control + Option + 空格。按 Esc 取消录音或模型处理。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("连接", systemImage: "key.horizontal") }

            Form {
                Section("输入行为") {
                    Picker("工作模式", selection: $model.settings.mode) {
                        ForEach(DictationMode.allCases) { Text($0.title).tag($0) }
                    }
                    TextField("翻译目标语言", text: $model.settings.targetLanguage)
                    Toggle("听写和翻译结束后尝试写回原输入框", isOn: $model.settings.autoPaste)
                    Toggle("语音提问时允许引用选中的内容", isOn: $model.settings.useSelectionForAsk)
                }
                Section("个人词典和文风") {
                    TextField("人名、术语（每行一项）", text: vocabularyText, axis: .vertical)
                        .lineLimit(3...5)
                    TextField("文风说明（可选）", text: $model.settings.style, axis: .vertical)
                        .lineLimit(2...4)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("听写", systemImage: "waveform") }
        }
        .padding(10)
        .frame(width: 530, height: 510)
        .onChange(of: model.settings.provider) {
            key = ""
            model.credentialMessage = nil
        }
        .confirmationDialog("移除所选供应商在这台 Mac 上的密钥？", isPresented: $confirmKeyRemoval, titleVisibility: .visible) {
            Button("移除本机密钥", role: .destructive) { model.onRemoveKey(model.settings.provider) }
            Button("取消", role: .cancel) {}
        }
    }

    private var vocabularyText: Binding<String> {
        Binding(
            get: { model.settings.vocabulary.joined(separator: "\n") },
            set: { model.settings.vocabulary = Array($0.components(separatedBy: .newlines).prefix(100)) }
        )
    }

    private func saveKey() {
        if model.onSaveKey(key, model.settings.provider) { key = "" }
    }

    private func permissionRow(_ title: String, allowed: Bool, action: @escaping () -> Void) -> some View {
        LabeledContent(title) {
            if allowed { Text("已授权").foregroundStyle(.secondary) }
            else { Button("开启", action: action) }
        }
    }
}

public struct SessionPanelView: View {
    let snapshot: SessionSnapshot
    let onStop: () -> Void
    let onClose: () -> Void
    let onCopy: () -> Void
    let onReplace: () -> Void
    let onRetry: () -> Void

    public init(
        snapshot: SessionSnapshot, onStop: @escaping () -> Void, onClose: @escaping () -> Void,
        onCopy: @escaping () -> Void, onReplace: @escaping () -> Void, onRetry: @escaping () -> Void
    ) {
        self.snapshot = snapshot
        self.onStop = onStop
        self.onClose = onClose
        self.onCopy = onCopy
        self.onReplace = onReplace
        self.onRetry = onRetry
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 9) {
                indicator
                Text(snapshot.message)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if snapshot.phase != .delivering {
                    Button(action: onClose) { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("关闭")
                }
            }
            if let source = snapshot.sourceText {
                DisclosureGroup("查看原选区") {
                    ScrollView { Text(source).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 95)
                }
            }
            if let result = snapshot.result, snapshot.phase != .delivering {
                ScrollView {
                    Text(result)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 55, maxHeight: 170)
            }
            HStack {
                if snapshot.phase == .recording {
                    Button("停止", action: onStop).buttonStyle(.borderedProminent)
                }
                if snapshot.canRetry { Button("重试", action: onRetry).buttonStyle(.borderedProminent) }
                if snapshot.canReplace { Button("替换原选区", action: onReplace).buttonStyle(.borderedProminent) }
                if snapshot.result != nil && snapshot.phase != .delivering {
                    Button("复制", action: onCopy).buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .frame(width: 360)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
    }

    @ViewBuilder private var indicator: some View {
        if snapshot.phase == .processing || snapshot.phase == .delivering {
            ProgressView().controlSize(.small)
        } else {
            Image(systemName: snapshot.phase == .recording ? "mic.fill" : "waveform")
                .foregroundStyle(snapshot.phase == .recording ? .red : .accentColor)
        }
    }
}
