import AppKit
import DictationContracts
import HeyTypeCloud
import SwiftUI

@MainActor struct CorrectionSettingsView: View {
    @ObservedObject var model: PreferencesModel
    @State private var triggerDraft = ""
    @State private var contentDraft = ""
    @State private var editingSnippetID: UUID?
    @State private var snippetError: String?
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    private var engine: CorrectionEngine { model.settings.correction.engine }
    private var isOfflineRoute: Bool { model.settings.activeRoute == .offline }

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

        HTSettingsGroup(l.text("常用语（快捷短语）", "Snippets")) {
            Text(l.text(
                "配置短触发码（1–32 位小写英文字母 a-z），可在文字指令浮条（Fn + /）输入 /触发码 一键展开，也可在菜单栏直接插入。",
                "Define short trigger codes (1–32 lowercase ASCII letters a-z). Type /trigger in the Command Bar (Fn + /) or pick from the menu bar."
            ))
            .foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    BorderedEntry(
                        prompt: l.text("触发码（如 dz、email）", "Trigger (e.g. addr, email)"),
                        text: $triggerDraft,
                        symbol: "slash.circle"
                    )
                    .frame(width: 185)
                    BorderedEntry(
                        prompt: l.text("展开内容（最多 2,000 字）", "Expanded text (up to 2,000 chars)"),
                        text: $contentDraft
                    )
                    Button(editingSnippetID == nil ? l.text("添加", "Add") : l.text("保存", "Save")) {
                        saveSnippet()
                    }
                    .buttonStyle(HTButtonStyle(primary: true))
                    if editingSnippetID != nil {
                        Button(l.text("取消", "Cancel")) {
                            resetSnippetDraft()
                        }
                    }
                }
                if let snippetError {
                    Text(snippetError).font(.caption).foregroundStyle(.red)
                }
            }

            if !model.snippetEntries.isEmpty {
                VStack(spacing: 6) {
                    ForEach(model.snippetEntries) { item in
                        HStack(spacing: 10) {
                            Text("/\(item.triggerCode)")
                                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(HTTheme.accent)
                                .frame(width: 96, alignment: .leading)
                            Text(item.content.replacingOccurrences(of: "\n", with: " "))
                                .lineLimit(1)
                                .foregroundStyle(HTTheme.ink)
                            Spacer(minLength: 4)
                            Button(l.text("复制", "Copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(item.content, forType: .string)
                            }
                            .controlSize(.small)
                            Button(l.text("编辑", "Edit")) {
                                editingSnippetID = item.id
                                triggerDraft = item.triggerCode
                                contentDraft = item.content
                                snippetError = nil
                            }
                            .controlSize(.small)
                            Button(role: .destructive) {
                                _ = model.snippets.remove(item.id)
                                model.syncSnippetsFromStore()
                                if editingSnippetID == item.id { resetSnippetDraft() }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.red)
                        }
                        .padding(.vertical, 4)
                    }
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

    private func resetSnippetDraft() {
        editingSnippetID = nil
        triggerDraft = ""
        contentDraft = ""
        snippetError = nil
    }

    private func saveSnippet() {
        guard let code = SnippetEntry.cleanTriggerCode(triggerDraft) else {
            snippetError = l.text("触发码需为 1–32 位小写英文字母（a-z）。", "Trigger code must be 1–32 lowercase letters (a-z).")
            return
        }
        guard let content = SnippetEntry.cleanContent(contentDraft) else {
            snippetError = l.text("常用语内容不能为空，且不超过 2,000 字。", "Snippet content cannot be empty (max 2,000 characters).")
            return
        }
        if model.snippetEntries.contains(where: { $0.triggerCode == code && $0.id != editingSnippetID }) {
            snippetError = l.text("该触发码已存在。", "This trigger code already exists.")
            return
        }
        if let id = editingSnippetID {
            _ = model.snippets.update(id: id, triggerCode: code, content: content)
        } else {
            guard model.snippets.add(triggerCode: code, content: content) != nil else {
                snippetError = l.text("常用语数量已达上限（500 条）。", "Maximum 500 snippets reached.")
                return
            }
        }
        model.syncSnippetsFromStore()
        resetSnippetDraft()
    }
}
