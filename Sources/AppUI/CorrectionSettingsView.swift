import AppKit
import DictationContracts
import SwiftUI

@MainActor struct CorrectionSettingsView: View {
    @ObservedObject var model: PreferencesModel
    private var language: InterfaceLanguage { model.settings.interfaceLanguage }
    private var engine: CorrectionEngine { model.settings.correction.engine }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(language.text("提交后学习手动纠正", "Learn corrections after submitting"),
                   isOn: $model.settings.learnDictionaryCorrections)
                .toggleStyle(.switch)
                .font(.headline)
            if model.settings.learnDictionaryCorrections {
                Divider()
                LabeledContent(language.text("词典识别模型", "Dictionary model")) {
                    Picker(language.text("词典识别模型", "Dictionary model"),
                           selection: $model.settings.followsProvider) {
                        Text(language.text("跟随听写供应商", "Follow dictation provider")).tag(true)
                        Text(language.text("仅本地", "Local only")).tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 300)
                }
                if let provider = engine.provider {
                    LabeledContent(language.text("当前供应商", "Current provider"), value: provider.title)
                    modelField
                    if !model.configuredProviders.contains(provider) {
                        Button(language.text("前往 API 连接设置密钥", "Set up key in API Connection")) {
                            model.page = .connection
                        }
                    }
                }
                Text(language.text(
                    "本地模式在这台 Mac 上识别改词。选择云端模型后，仅在修改并提交时发送修改前后的听写片段（各最多 512 个字符），调用失败时改用本地识别。可为两家供应商分别设置模型 ID。",
                    "Local mode detects corrections on this Mac. Cloud models receive the original and edited excerpts (up to 512 characters each) only after you submit an edit. If the request fails, detection runs locally. Each provider remembers its own model ID."
                ))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if let status = model.correctionStatus {
                    Text(status).font(.callout).textSelection(.enabled)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator).allowsHitTesting(false) }
    }

    @ViewBuilder private var modelField: some View {
        HStack(spacing: 10) {
            Text(language.text("模型 ID", "Model ID"))
            BorderedEntry(prompt: engine.defaultModel, text: $model.settings.correction.model)
                .accessibilityLabel(language.text("词典识别模型 ID", "Dictionary model ID"))
                .id(engine)
            Button(language.text("恢复默认", "Reset")) {
                model.settings.correction.model = engine.defaultModel
            }
            .disabled(model.settings.correction.model == engine.defaultModel)
        }
        if !model.settings.correction.isValid {
            Text(language.text("请输入有效的模型 ID，或恢复默认值。", "Enter a valid model ID or reset to the default."))
                .font(.callout)
                .foregroundStyle(.red)
        }
    }
}
