import AppKit
import DictationContracts
import SwiftUI

public enum WorkspacePage: String, CaseIterable, Identifiable {
    case home, history, dictionary, connection, shortcuts, languages, audio, general, version
    public var id: Self { self }

    func title(_ language: InterfaceLanguage) -> String {
        switch self {
        case .home: language.text("首页", "Home")
        case .history: language.text("历史记录", "History")
        case .dictionary: language.text("词典", "Dictionary")
        case .connection: language.text("API 连接", "API Connection")
        case .shortcuts: language.text("快捷键", "Shortcuts")
        case .languages: language.text("语言", "Languages")
        case .audio: language.text("音频", "Audio")
        case .general: language.text("常规", "General")
        case .version: language.text("版本", "Version")
        }
    }

    var icon: String {
        switch self {
        case .home: "house"
        case .history: "clock.arrow.circlepath"
        case .dictionary: "book"
        case .connection: "key"
        case .shortcuts: "keyboard"
        case .languages: "character.bubble"
        case .audio: "mic"
        case .general: "gearshape"
        case .version: "info.circle"
        }
    }
}

@MainActor public struct PreferencesView: View {
    @ObservedObject private var model: PreferencesModel

    public init(model: PreferencesModel) { self.model = model }

    private var language: InterfaceLanguage { model.settings.interfaceLanguage }
    private var selection: Binding<WorkspacePage?> {
        Binding(get: { model.page }, set: { if let page = $0 { model.page = page } })
    }

    public var body: some View {
        NavigationSplitView {
            List(selection: selection) {
                Section {
                    ForEach([WorkspacePage.home, .history, .dictionary], content: navigationRow)
                }
                Section(language.text("设置", "Settings")) {
                    ForEach([WorkspacePage.connection, .shortcuts, .languages, .audio, .general, .version], content: navigationRow)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 155, ideal: 176, max: 215)
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                Text(model.page.title(language))
                    .font(.system(size: 27, weight: .semibold))
                    .padding(.horizontal, 24)
                    .padding(.vertical, 17)
                    .accessibilityAddTraits(.isHeader)
                Divider()
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 735, minHeight: 530)
    }

    private func navigationRow(_ page: WorkspacePage) -> some View {
        Label(page.title(language), systemImage: page.icon).tag(page)
    }

    @ViewBuilder private var detail: some View {
        switch model.page {
        case .home: home
        case .history: HistoryView(model: model)
        case .dictionary: DictionaryView(model: model)
        case .version: VersionView(language: language)
        default: SettingsPane(model: model)
        }
    }

    private var home: some View {
        Form {
            Section(language.text("语音模式", "Voice Modes")) {
                ForEach(DictationMode.allCases) { mode in
                    LabeledContent(mode.title(in: language)) {
                        let shortcuts = model.settings.shortcuts[mode, default: []]
                        if shortcuts.isEmpty {
                            Button(language.text("设置快捷键", "Set Shortcut")) { model.page = .shortcuts }
                        } else {
                            Text(shortcuts.map(\.label).joined(separator: "  /  "))
                                .font(.system(.callout, design: .monospaced))
                        }
                    }
                }
            }
            Section(language.text("使用统计", "Saved Activity")) {
                LabeledContent(language.text("成稿", "Results"), value: model.history.count.formatted())
                LabeledContent(language.text("录音时长", "Recorded Time"), value: duration)
                LabeledContent(language.text("文字数", "Characters"), value: model.history.reduce(0) { $0 + $1.text.count }.formatted())
            }
            Section(language.text("使用状态", "Setup")) {
                LabeledContent(model.settings.provider.title) {
                    if model.configuredProviders.contains(model.settings.provider) {
                        Label(language.text("密钥已加密保存", "Key encrypted and saved"), systemImage: "checkmark.circle")
                    } else {
                        Button(language.text("配置 API Key", "Configure API Key")) { model.page = .connection }
                    }
                }
                if !model.microphoneAllowed {
                    LabeledContent(language.text("麦克风", "Microphone")) {
                        Button(language.text("设置权限", "Set Permission")) { model.page = .audio }
                    }
                }
                if !model.accessibilityAllowed {
                    LabeledContent(language.text("辅助功能", "Accessibility")) {
                        Button(language.text("设置权限", "Set Permission")) { model.page = .general }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var duration: String {
        let seconds = model.history.reduce(0.0) { $0 + $1.audioDuration }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
}

private struct VersionView: View {
    let language: InterfaceLanguage
    private let app = AppVersion()
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable().frame(width: 68, height: 68)
                        .accessibilityHidden(true)
                    Text(AppVersion.productName).font(.title2.bold())
                }
            }
            Section {
                LabeledContent(language.text("当前版本", "Current Version"), value: app.version)
                LabeledContent(language.text("构建号", "Build"), value: app.build)
                Button {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(app.displayString, forType: .string)
                } label: {
                    Label(copied ? language.text("已复制", "Copied") : language.text("复制版本信息", "Copy Version Info"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    copied = false
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct HistoryView: View {
    @ObservedObject var model: PreferencesModel
    @State private var query = ""
    @State private var pendingDeletion: HistoryEntry?
    @State private var copiedID: UUID?
    private var language: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                BorderedEntry(prompt: language.text("搜索成稿、应用或模式", "Search results, apps, or modes"), text: $query)
                    .frame(maxWidth: 315)
                Spacer(minLength: 16)
                Picker(language.text("保留期限", "Keep History"), selection: $model.settings.historyRetention) {
                    ForEach(HistoryRetention.allCases, id: \.self) { retention in
                        Text(retention.title(language)).tag(retention)
                    }
                }
                .fixedSize()
            }
            Text(language.text("此 Mac 只保存成稿文字和使用记录。缩短保留期限会删除过期记录。", "This Mac stores result text and session details. A shorter retention period removes expired entries."))
                .font(.callout)
                .foregroundStyle(.secondary)
            if let error = model.historyError {
                Text(error).foregroundStyle(.red)
            }
            if filtered.isEmpty {
                ContentUnavailableView(
                    query.isEmpty ? language.text("暂无历史记录", "No History Yet") : language.text("没有匹配的记录", "No Matching Results"),
                    systemImage: "clock.arrow.circlepath"
                )
            } else {
                List(filtered) { entry in
                    VStack(alignment: .leading, spacing: 9) {
                        HStack(spacing: 10) {
                            Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                            Text(entry.mode.title(in: language))
                            if let appName = entry.appName { Text(appName) }
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(entry.text, forType: .string)
                                copiedID = entry.id
                            } label: {
                                Image(systemName: copiedID == entry.id ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(language.text("复制", "Copy"))
                            .help(language.text("复制", "Copy"))
                            Button { pendingDeletion = entry } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(language.text("删除", "Delete"))
                                .help(language.text("删除", "Delete"))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Text(entry.text)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 9)
                }
                .listStyle(.inset)
            }
        }
        .padding(24)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard PreferencesModel.closesWorkspace(event, owner: model.window) else { return }
            pendingDeletion = nil
        }
        .disabled(pendingDeletion != nil)
        .accessibilityHidden(pendingDeletion != nil)
        .overlay {
            if let entry = pendingDeletion {
                ConfirmationHUD(
                    title: language.text("删除这条历史记录？", "Delete this history entry?"),
                    actionTitle: language.text("删除", "Delete"), language: language,
                    onCancel: { pendingDeletion = nil },
                    onConfirm: {
                        pendingDeletion = nil
                        model.onDeleteHistory(entry.id)
                    }
                )
            }
        }
    }

    private var filtered: [HistoryEntry] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return model.history }
        return model.history.filter { entry in
            [entry.text, entry.appName ?? "", entry.mode.title(in: language), entry.provider.title]
                .contains { $0.localizedStandardContains(search) }
        }
    }
}

extension HistoryRetention {
    func title(_ language: InterfaceLanguage) -> String {
        switch self {
        case .forever: language.text("永久", "Forever")
        case .days30: language.text("30 天", "30 Days")
        case .days7: language.text("7 天", "7 Days")
        case .day1: language.text("24 小时", "24 Hours")
        case .disabled: language.text("不保存", "Do Not Save")
        }
    }
}

struct BorderedEntry: View {
    let prompt: String
    @Binding var text: String
    var symbol: String?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            if let symbol {
                Image(systemName: symbol).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(focused ? Color.accentColor : Color(nsColor: .secondaryLabelColor).opacity(0.65), lineWidth: focused ? 2 : 1)
                .allowsHitTesting(false)
        }
    }
}
