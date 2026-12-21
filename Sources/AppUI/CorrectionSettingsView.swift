import DictationContracts
import SwiftUI

@MainActor struct CorrectionSettingsView: View {
    @ObservedObject var model: PreferencesModel
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    private var engine: CorrectionEngine { model.settings.correction.engine }
    private var isOfflineRoute: Bool { model.settings.serviceRoute == .offline }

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
                if isOfflineRoute {
                    LabeledContent(
                        l.text("学习方式", "Learning mode"),
                        value: l.text("仅本机（离线模式）", "Local only (Offline mode)")
                    )
                    Text(l.text(
                        "当前使用本机离线识别，手动改词全程在此 Mac 本地对比提炼，不会向任何云端或第三方供应商发送文本。",
                        "On-device offline recognition is active. Manual word corrections are identified locally on this Mac without sending text to any server."
                    ))
                    .foregroundStyle(HTTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    Picker(l.text("学习方式", "Learning mode"), selection: $model.settings.followsProvider) {
                        Text(l.text("跟随听写供应商", "Follow dictation provider")).tag(true)
                        Text(l.text("仅本地", "Local only")).tag(false)
                    }
                    if model.settings.serviceRoute == .cloud && model.cloud.signedIn && model.settings.followsProvider {
                        LabeledContent(l.text("词典学习模型", "Dictionary model"), value: l.text("HeyType 云端", "HeyType Cloud"))
                        Text(l.text(
                            "仅在修改并提交时将改动前后的听写片段（各最多 512 字）发送给 HeyType 云端，不计入每周额度。请求失败时改用本地识别。",
                            "Only submitted edits send the before and after excerpts (up to 512 characters each) to HeyType Cloud, without counting against weekly quota. Requests that fail fall back to this Mac."
                        ))
                        .foregroundStyle(HTTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    } else if let provider = engine.provider {
                        if provider == .google {
                            Picker(l.text("词典学习模型", "Dictionary model"), selection: $model.settings.correction.model) {
                                ForEach(GoogleFlashModel.allCases, id: \.self) { option in
                                    Text(option.title).tag(option.modelID)
                                }
                            }
                        } else {
                            LabeledContent(l.text("词典学习模型", "Dictionary model"), value: provider == .qwen ? "Qwen3.8 Flash" : "GPT-6 Luna")
                        }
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
                }
                if let status = model.correctionStatus {
                    Text(status).font(.callout).textSelection(.enabled)
                }
            }
        }

        DisclosureGroup(l.text("高级", "Advanced")) {
            VStack(alignment: .leading, spacing: 14) {
                if !isOfflineRoute && model.settings.learnDictionaryCorrections && engine.provider != nil {
                    Picker(l.text("纠错请求超时", "Correction timeout"), selection: $model.settings.correction.timeoutSeconds) {
                        ForEach(CorrectionSettings.timeoutOptions, id: \.self) { seconds in
                            Text(l.text("\(seconds) 秒", "\(seconds) seconds")).tag(seconds)
                        }
                    }
                    Text(l.text("每次纠错请求的等待时间。超时或临时故障时，后台最多重试一次，可能产生额外费用。不会影响听写。",
                                "Applies per correction request. A timeout or temporary failure may trigger one background retry and extra charges. Dictation is unaffected."))
                        .font(.callout).foregroundStyle(HTTheme.muted).fixedSize(horizontal: false, vertical: true)
                }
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
            }
            .padding(.vertical, 12)
        }
    }
}
