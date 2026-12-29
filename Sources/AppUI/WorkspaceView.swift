import AppKit
import DictationContracts
import MacIntegration
import SwiftUI

public enum WorkspacePage: String, CaseIterable, Identifiable {
    case home, history, dictionary, account, connection, shortcuts, languages, audio, general, version, personalization, privacy
    public var id: Self { self }

    public static let mainPages: [Self] = [.home, .history, .dictionary]
    public static let settingsPages: [Self] = [.account, .general, .shortcuts, .languages, .audio, .personalization, .connection, .privacy, .version]

    func title(_ language: InterfaceLanguage) -> String {
        switch self {
        case .home: language.text("首页", "Home")
        case .history: language.text("历史记录", "History")
        case .dictionary: language.text("词典", "Dictionary")
        case .account: language.text("账号", "Account")
        case .connection: language.text("模型服务", "Providers")
        case .shortcuts: language.text("快捷键", "Shortcuts")
        case .languages: language.text("语言", "Languages")
        case .audio: language.text("音频", "Audio")
        case .general: language.text("常规", "General")
        case .version: language.text("关于", "About")
        case .personalization: language.text("个性化", "Personalization")
        case .privacy: language.text("隐私与数据", "Privacy & Data")
        }
    }

    var icon: String {
        switch self {
        case .home: "house"
        case .history: "clock.arrow.circlepath"
        case .dictionary: "book.closed"
        case .account: "person.crop.circle"
        case .connection: "cpu"
        case .shortcuts: "keyboard"
        case .languages: "globe"
        case .audio: "mic"
        case .general: "gearshape"
        case .version: "info.circle"
        case .personalization: "wand.and.stars"
        case .privacy: "lock"
        }
    }
}

enum HTTheme {
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat(rgb >> 8 & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let ink = adaptive(0x1A1F26, 0xF1F4F5)
    static let muted = adaptive(0x626A70, 0xACB4BC)
    static let line = adaptive(0xE8EBEB, 0x363B41)
    static let paper = adaptive(0xFFFFFF, 0x1B1F24)
    static let rail = adaptive(0xF7F8F8, 0x24292F)
    static let selected = adaptive(0xE6E8E8, 0x383F47)
    static let accent = adaptive(0x247D6D, 0x96E0CF)
    static let mint = adaptive(0xE1F5F0, 0x233E3D)
    static let repository = URL(string: "https://github.com/Jerry-Xin/macos-dictation-client")!
}

struct HTButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .foregroundStyle(primary ? HTTheme.paper : HTTheme.ink)
            .background(primary ? HTTheme.ink : HTTheme.rail, in: Capsule())
            .contentShape(Capsule())
            .opacity(!enabled ? 0.42 : configuration.isPressed ? 0.7 : 1)
    }
}

struct HTNavigationRow: View {
    let page: WorkspacePage
    let language: InterfaceLanguage
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: page.icon).frame(width: 18)
                Text(page.title(language))
                Spacer(minLength: 0)
            }
            .font(.system(size: 14, weight: selected ? .medium : .regular))
            .foregroundStyle(selected ? HTTheme.ink : HTTheme.ink.opacity(0.8))
            .padding(.horizontal, 11)
            .frame(minHeight: 37)
            .background(HTTheme.selected.opacity(selected ? 1 : hovering ? 0.5 : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering = $0 }
    }
}

@MainActor public struct PreferencesView: View {
    @ObservedObject private var model: PreferencesModel
    @ObservedObject private var cloud: CloudAccountModel
    @State private var previousSettingsPage: WorkspacePage = .general
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    public init(model: PreferencesModel) {
        self.model = model
        self.cloud = model.cloud
    }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar.disabled(model.addingTerm)
            switch model.page {
            case .history: HistoryPage(model: model)
            case .dictionary: DictionaryView(model: model)
            default: HomePage(model: model)
            }
        }
        .frame(minWidth: 735, maxWidth: .infinity, minHeight: 530, maxHeight: .infinity)
        .background(HTTheme.paper)
        .disabled(model.settingsPage != nil)
        .accessibilityHidden(model.settingsPage != nil)
        .overlay {
            if model.settingsPage != nil {
                Color.black.opacity(0.32)
                SettingsPane(model: model)
                    .frame(maxWidth: 850, maxHeight: 650)
                    .background(HTTheme.paper)
                    .clipShape(RoundedRectangle(cornerRadius: 17))
                    .shadow(color: .black.opacity(0.14), radius: 20, y: 10)
                    .padding(20)
                    .accessibilityAddTraits(.isModal)
            }
        }
        .sheet(isPresented: $model.exporting) { HistoryExportView(model: model) }
        .sheet(item: $cloud.consent) { prompt in
            LegalConsentSheet(model: model, prompt: prompt, readOnly: false)
        }
        .sheet(item: $cloud.viewingLegal) { prompt in
            LegalConsentSheet(model: model, prompt: prompt, readOnly: true)
        }
        .sheet(isPresented: $cloud.showMergeWizard) {
            FirstLoginMergeWizardSheet(model: model)
        }
        .sheet(isPresented: $cloud.showUsageSheet) {
            UsageReportSheet(model: model)
        }
        .alert(l.text("词典超出启用上限", "Dictionary exceeds active limit"),
               isPresented: Binding(
                   get: { cloud.overCapacityCount != nil },
                   set: { if !$0 { cloud.overCapacityCount = nil } }
               ),
               presenting: cloud.overCapacityCount) { _ in
            Button(l.text("只启用最近加入的 5,000 条", "Enable Newest 5,000 Only")) {
                cloud.onResolveOverCapacity(true)
            }
            Button(l.text("保持当前状态", "Keep Current State"), role: .cancel) {
                cloud.onResolveOverCapacity(false)
            }
        } message: { over in
            Text(l.text("合并后词典超出上限 \(over) 条（最多同时启用 5,000 条）。未启用词条会保留并以灰色显示。",
                        "Your merged dictionary exceeds the 5,000 active limit by \(over) terms. Disabled terms remain saved and appear in gray."))
        }
        .alert(l.text("同时删除这台 Mac 上传到云端的历史？", "Also delete this Mac's cloud history?"),
               isPresented: $cloud.confirmRetentionOff) {
            Button(l.text("同时删除云端历史", "Also Delete Cloud History"), role: .destructive) {
                model.cloud.onRetentionOff(true)
            }
            Button(l.text("仅清空本机", "Clear This Mac Only"), role: .cancel) {
                model.cloud.onRetentionOff(false)
            }
        } message: {
            Text(l.text("确认后将关闭此 Mac 的历史同步，服务端随即删除这台 Mac 已上传的历史。",
                        "Confirming turns off history sync on this Mac and deletes its uploaded history from the server."))
        }
        .alert(AppVersion.productName, isPresented: Binding(
            get: { model.notice != nil || model.cloud.notice != nil },
            set: {
                if !$0 {
                    model.notice = nil
                    model.cloud.notice = nil
                }
            }
        )) {
            Button(l.text("知道了", "OK")) {
                model.notice = nil
                model.cloud.notice = nil
            }
        } message: {
            Text(model.notice ?? model.cloud.notice ?? "")
        }
        .tint(HTTheme.accent)
        .foregroundStyle(HTTheme.ink)
        .environment(\.locale, Locale(identifier: l.usesChinese ? "zh_CN" : "en_US"))
        .onChange(of: model.settingsPage, initial: true) {
            if let page = model.settingsPage { previousSettingsPage = page }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard PreferencesModel.closesWorkspace(event, owner: model.window) else { return }
            model.addingTerm = false
            model.exporting = false
            model.notice = nil
            model.settingsPage = nil
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 36, height: 36).accessibilityHidden(true)
                Text(AppVersion.productName)
                    .font(.system(size: 21, weight: .bold, design: .rounded))
            }
            .padding(.leading, 5)
            .padding(.vertical, 16)

            ForEach(WorkspacePage.mainPages) { page in
                HTNavigationRow(page: page, language: l, selected: model.page == page) { model.page = page }
            }
            Spacer()
            Button { model.settingsPage = .account } label: {
                HStack(spacing: 8) {
                    Image(systemName: model.cloud.signedIn ? "person.crop.circle.fill" : "person.crop.circle")
                        .foregroundStyle(model.cloud.signedIn ? HTTheme.accent : HTTheme.muted)
                    Text(model.cloud.account?.email ?? l.text("登录", "Sign In"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 13))
                .foregroundStyle(HTTheme.muted)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            HStack {
                Button { model.settingsPage = previousSettingsPage } label: {
                    Label(l.text("设置", "Settings"), systemImage: "gearshape")
                }
                Spacer()
                Link(destination: HTTheme.repository.appendingPathComponent("blob/main/README.md")) {
                    Image(systemName: "questionmark.circle")
                }
                .accessibilityLabel(l.text("使用帮助", "Help"))
                .help(l.text("使用帮助", "Help"))
            }
            .font(.system(size: 14))
            .buttonStyle(.plain)
            .foregroundStyle(HTTheme.muted)
            .padding(12)
        }
        .padding(11)
        .frame(width: 181)
        .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 16))
        .padding([.top, .leading, .bottom], 8)
    }
}

struct HomeActivity: Equatable {
    let days: Int
    let count: Int
    let characters: Int
    let duration: TimeInterval

    init?(history: [HistoryEntry], retention: HistoryRetention, now: Date = Date(), calendar: Calendar = .current) {
        self.init(index: history.map(HistorySummary.init), retention: retention, now: now, calendar: calendar)
    }

    init?(index: [HistorySummary], retention: HistoryRetention, now: Date = Date(), calendar: Calendar = .current) {
        guard retention != .disabled else { return nil }
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        var seen = Set<UUID>()
        let records = index.filter {
            $0.date >= start && $0.date <= now && now.timeIntervalSince($0.date) <= retention.seconds &&
                $0.status == .success && seen.insert($0.id).inserted
        }
        let firstDay = records.map(\.date).min().map(calendar.startOfDay(for:)) ?? today
        days = (calendar.dateComponents([.day], from: firstDay, to: today).day ?? 0) + 1
        count = records.count
        characters = records.reduce(0) { $0 + $1.characters }
        duration = records.reduce(0) { $0 + max(0, $1.audioDuration) }
    }

    func time(_ language: InterfaceLanguage) -> String {
        let seconds = Int(duration.rounded())
        if seconds < 60 { return language.text("\(seconds) 秒", "\(seconds)s") }
        if seconds < 3600 { return language.text("\(seconds / 60) 分 \(seconds % 60) 秒", "\(seconds / 60)m \(seconds % 60)s") }
        return language.text("\(seconds / 3600) 时 \(seconds / 60 % 60) 分", "\(seconds / 3600)h \(seconds / 60 % 60)m")
    }
}

struct HomeAction {
    let mode: DictationMode
    let icon: String
    let subtitle: String

    static func rows(in l: InterfaceLanguage) -> [Self] {
        [
            Self(mode: .dictate, icon: "waveform", subtitle: l.text("把口述整理成清晰文字", "Turn your thoughts into polished text")),
            Self(mode: .translate, icon: "globe", subtitle: l.text("说出想法，直接得到译文", "Speak in one language, write in another")),
            Self(mode: .ask, icon: "bubble.left", subtitle: l.text("用语音提问、构思和编辑", "Ask, brainstorm, and edit with your voice")),
            Self(mode: .verbatim, icon: "text.quote", subtitle: l.text("保留口述原貌", "Keep the words as spoken")),
            Self(mode: .rewrite, icon: "pencil", subtitle: l.text("按口述指令修改选中的文字", "Revise selected text by voice")),
        ]
    }
}

@MainActor private struct HomePage: View {
    @ObservedObject var model: PreferencesModel
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(l.text("说出来，写下来。", "Speak your mind."))
                    .font(.system(size: 30, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                if let warning = setup {
                    Button { model.settingsPage = warning.page } label: {
                        HStack {
                            Image(systemName: "exclamationmark.circle")
                            Text(warning.label)
                            Spacer()
                            Image(systemName: "chevron.right")
                        }
                        .padding(12)
                        .background(HTTheme.mint, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
                if FeishuConflictDetector.isFeishuInstalledOrRunning()
                    && FeishuConflictDetector.usesPlainFn(model.settings.shortcuts) {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(l.text("检测到飞书（143+ 默认占用「按住 fn 说话」），建议一键避让：",
                                    "Feishu detected (uses Hold Fn by default). Quick rebind:"))
                            .font(.callout)
                        Spacer()
                        Button(l.text("改为右 Option", "Use Right Option")) {
                            var next = model.settings.shortcuts
                            for mode in DictationMode.allCases {
                                guard var list = next[mode] else { continue }
                                for i in list.indices where list[i].matches(FunctionShortcutGesture.fnOnly) {
                                    list[i] = FunctionShortcutGesture.rightOption
                                }
                                next[mode] = list
                            }
                            model.settings.shortcuts = next
                        }
                        .buttonStyle(HTButtonStyle(primary: true))
                        Button(l.text("更多…", "More…")) {
                            model.settingsPage = .shortcuts
                        }
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                }
                VStack(spacing: 0) {
                    ForEach(HomeAction.rows(in: l), id: \.mode) { row in
                        if row.mode != .dictate { Divider().padding(.leading, 67) }
                        action(row.mode, row.icon, row.subtitle)
                    }
                    Divider().padding(.leading, 67)
                    commandBarRow
                }
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(HTTheme.line).allowsHitTesting(false) }

                if let data = HomeActivity(index: model.historyIndex, retention: model.settings.historyRetention) {
                    statistics(data)
                }
            }
            .frame(maxWidth: 850, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }

    private var setup: (page: WorkspacePage, label: String)? {
        if model.settings.serviceRoute == .cloud {
            if !model.cloud.signedIn {
                return (.account, l.text("登录 HeyType 或配置 API Key 开始听写", "Sign in to HeyType or add an API key to begin"))
            }
            if model.cloud.upgradeRequired {
                return (.version, DictationError.upgradeRequired.description(in: l))
            }
        } else if model.settings.serviceRoute == .byok, !model.configuredProviders.contains(model.settings.provider) {
            return (.connection, l.text("配置 \(model.settings.provider.title) API Key 开始听写", "Add your \(model.settings.provider.title) API key to begin"))
        }
        if !model.microphoneAllowed { return (.audio, l.text("允许麦克风访问以开始听写", "Allow microphone access to dictate")) }
        if !model.accessibilityAllowed { return (.general, l.text("开启辅助功能以使用快捷键和自动写回", "Enable Accessibility for shortcuts and text insertion")) }
        return nil
    }

    private func action(_ mode: DictationMode, _ icon: String, _ subtitle: String) -> some View {
        let title = mode == .ask ? l.text("随便问", "Ask") : mode.title(in: l)
        let keys = model.settings.shortcuts[mode, default: []]
        return HStack(spacing: 10) {
            Button { model.onStartMode(mode) } label: {
                HStack(spacing: 13) {
                    Image(systemName: icon)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(HTTheme.accent)
                        .frame(width: 38, height: 38)
                        .background(HTTheme.mint, in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(HTTheme.ink)
                        Text(subtitle).font(.system(size: 13)).foregroundStyle(HTTheme.muted)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(l.text("开始\(title)", "Start \(title)"))
            .help(l.text("开始\(title)", "Start \(title)"))
            Button { model.settingsPage = .shortcuts } label: {
                VStack(alignment: .trailing, spacing: 5) {
                    if keys.isEmpty { Text(l.text("设置快捷键", "Set Shortcut")) }
                    ForEach(keys, id: \.self) { binding in
                        HStack(spacing: 4) {
                            ForEach(Array(binding.label.components(separatedBy: " + ").enumerated()), id: \.offset) { _, key in
                                Text(key).padding(.horizontal, 8).frame(minHeight: 25)
                                    .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 6))
                                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(HTTheme.line) }
                            }
                        }
                    }
                }
                .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .help(l.text("编辑快捷键", "Edit shortcuts"))
        }
        .padding(16)
    }

    private var commandBarRow: some View {
        let title = l.text("文字指令浮条", "Command Bar")
        let subtitle = l.text("无需开口，静默改写选区、翻译、提问或输入 / 展开常用语", "Silently rewrite selections, translate, ask, or expand /snippets")
        let binding = model.settings.commandBarShortcut ?? MacHotkeyMonitor.defaultCommandBarShortcut
        return HStack(spacing: 10) {
            Button { model.onOpenCommandBar() } label: {
                HStack(spacing: 13) {
                    Image(systemName: "command.square")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(HTTheme.accent)
                        .frame(width: 38, height: 38)
                        .background(HTTheme.mint, in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(HTTheme.ink)
                        Text(subtitle).font(.system(size: 13)).foregroundStyle(HTTheme.muted)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(l.text("打开文字指令浮条", "Open Command Bar"))
            .help(l.text("打开文字指令浮条", "Open Command Bar"))
            Button { model.settingsPage = .shortcuts } label: {
                HStack(spacing: 4) {
                    ForEach(Array(binding.label.components(separatedBy: " + ").enumerated()), id: \.offset) { _, key in
                        Text(key).padding(.horizontal, 8).frame(minHeight: 25)
                            .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 6))
                            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(HTTheme.line) }
                    }
                }
                .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .help(l.text("编辑快捷键", "Edit shortcuts"))
        }
        .padding(16)
    }

    private func statistics(_ data: HomeActivity) -> some View {
        let interval = data.days == 1 ? l.text("今天", "Today") : l.text("最近 \(data.days) 天", "Last \(data.days) days")
        return VStack(alignment: .leading, spacing: 14) {
            Text(interval).font(.system(size: 17, weight: .semibold))
            HStack(spacing: 16) {
                metric(l.text("听写次数", "Recordings"), data.count.formatted())
                metric(l.text("录音时长", "Recorded time"), data.time(l))
                metric(l.text("生成字数", "Characters"), data.characters.formatted())
            }
        }
        .padding(.top, 6)
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(value).font(.system(size: 21, weight: .semibold, design: .rounded)).monospacedDigit()
            Text(label).font(.system(size: 13)).foregroundStyle(HTTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension HistoryRetention {
    func title(_ language: InterfaceLanguage) -> String {
        switch self {
        case .forever: language.text("永久", "Forever")
        case .days30: language.text("30 天", "30 Days")
        case .days7: language.text("7 天", "7 Days")
        case .day1: language.text("1 天", "1 Day")
        case .disabled: language.text("不保存", "Do Not Save")
        }
    }
}

struct BorderedEntry: View {
    let prompt: String
    @Binding var text: String
    var symbol: String?
    var autofocus = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            if let symbol {
                Image(systemName: symbol).foregroundStyle(HTTheme.muted).accessibilityHidden(true)
            }
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(HTTheme.paper, in: RoundedRectangle(cornerRadius: 9))
        .contentShape(RoundedRectangle(cornerRadius: 9))
        .onTapGesture { focused = true }
        .onAppear {
            if autofocus {
                DispatchQueue.main.async { focused = true }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(focused ? HTTheme.accent : HTTheme.muted.opacity(0.45), lineWidth: focused ? 2 : 1)
                .allowsHitTesting(false)
        }
    }
}
