import DictationContracts
import SwiftUI

@MainActor struct CorrectionSettingsView: View {
    @ObservedObject var model: PreferencesModel
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    private var engine: CorrectionEngine { model.settings.correction.engine }

    var body: some View {
        HTSettingsGroup(l.text("个人文风", "Writing style")) {
            Text(l.text("给整理后的听写一些写作指示", "Give polished dictation writing instructions"))
                .foregroundStyle(HTTheme.muted)
            TextEditor(text: $model.settings.style)
                .font(.system(size: 14))
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(minHeight: 72)
                .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(HTTheme.selected).allowsHitTesting(false) }
                .accessibilityLabel(l.text("个人文风", "Writing style"))
        }

        HTSettingsGroup(l.text("词典学习", "Dictionary learning")) {
            Toggle(l.text("提交后学习手动纠正", "Learn corrections after submitting"),
                   isOn: $model.settings.learnDictionaryCorrections)
            if model.settings.learnDictionaryCorrections {
                Picker(l.text("学习方式", "Learning mode"), selection: $model.settings.followsProvider) {
                    Text(l.text("跟随听写供应商", "Follow dictation provider")).tag(true)
                    Text(l.text("仅本地", "Local only")).tag(false)
                }
                if let provider = engine.provider {
                    LabeledContent(l.text("当前学习模型", "Current model"), value: model.settings.correction.model)
                    if !model.configuredProviders.contains(provider) {
                        Button(l.text("前往模型服务配置密钥", "Add a key in Providers")) {
                            model.settingsPage = .connection
                        }
                    }
                    Text(l.text(
                        "仅在修改并提交时将改动前后的听写片段（各最多 512 字）发送给 \(provider.title)。请求失败时改用本地识别。",
                        "Only submitted edits send the before and after excerpts (up to 512 characters each) to \(provider.title). Requests that fail fall back to this Mac."
                    ))
                    .foregroundStyle(HTTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(l.text("在此 Mac 上识别改词。", "Identify corrected words on this Mac."))
                        .foregroundStyle(HTTheme.muted)
                }
                if let status = model.correctionStatus {
                    Text(status).font(.callout).textSelection(.enabled)
                }
            }
        }

        DisclosureGroup(l.text("高级", "Advanced")) {
            VStack(alignment: .leading, spacing: 14) {
                Picker(l.text("写回后观察时长", "Observe after insertion"), selection: $model.settings.observationSeconds) {
                    ForEach([45, 60], id: \.self) { seconds in
                        Text(l.text("\(seconds) 秒", "\(seconds) seconds")).tag(seconds)
                    }
                }
                Text(l.text(
                    "从下次写回开始生效。只在学习纠正或记录最终文字时观察，提交后立即核验。",
                    "Applies from the next insertion. Enabled only for learning or saving submitted text. Submission is checked immediately."
                )).font(.callout).foregroundStyle(HTTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if engine.provider != nil && model.settings.learnDictionaryCorrections {
                    HStack(spacing: 10) {
                        Text(l.text("词典模型 ID", "Dictionary model ID"))
                        BorderedEntry(prompt: engine.defaultModel, text: $model.settings.correction.model)
                            .accessibilityLabel(l.text("词典模型 ID", "Dictionary model ID"))
                            .id(engine)
                        Button(l.text("恢复默认", "Reset")) {
                            model.settings.correction.model = engine.defaultModel
                        }.disabled(model.settings.correction.model == engine.defaultModel)
                    }
                    if !model.settings.correction.isValid {
                        Text(l.text("请输入有效的模型 ID，或恢复默认值。", "Enter a valid model ID or reset to the default."))
                            .font(.callout).foregroundStyle(.red)
                    }
                }
            }
            .padding(.vertical, 12)
        }
    }
}
