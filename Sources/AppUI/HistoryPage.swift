import AppKit
import AVFoundation
import DictationContracts
import SwiftUI
import UniformTypeIdentifiers

struct HistoryRetentionPicker: View {
    @ObservedObject var model: PreferencesModel
    @State private var pending: HistoryRetention?
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    static func removed(_ history: [HistoryEntry], _ value: HistoryRetention, now: Date = Date()) -> Int {
        removedCount(history.map(HistorySummary.init), value, now: now)
    }
    static func removedCount(_ index: [HistorySummary], _ value: HistoryRetention, now: Date = Date()) -> Int {
        index.filter { value == .disabled || now.timeIntervalSince($0.date) > value.seconds }.count
    }
    var body: some View {
        Menu {
            ForEach([HistoryRetention.days30, .days7, .day1, .forever, .disabled], id: \.self) { value in
                Button {
                    if Self.removedCount(model.historyIndex, value) > 0 { pending = value }
                    else { model.settings.historyRetention = value }
                } label: {
                    if model.settings.historyRetention == value {
                        Label(value.title(l), systemImage: "checkmark")
                    } else { Text(value.title(l)) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                Text(model.settings.historyRetention.title(l))
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(l.text("保留期限", "Keep history"))
        .accessibilityValue(model.settings.historyRetention.title(l))
        .alert(l.text("更改保留期限？", "Change retention?"),
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { value in
            Button(l.text("取消", "Cancel"), role: .cancel) {}
            Button(l.text("确认删除", "Delete"), role: .destructive) { model.settings.historyRetention = value }
        } message: { value in
            let count = Self.removedCount(model.historyIndex, value)
            Text(l.text("将删除 \(count) 条历史及其录音和关联稿件。此操作无法撤销。",
                        "This permanently removes \(count) records, audio and associated drafts."))
        }
    }
}

enum HistoryFilter: CaseIterable, Sendable {
    case all, speech, translate, rewrite, ask, failures
    func title(_ l: InterfaceLanguage) -> String {
        switch self {
        case .all: return l.text("全部", "All")
        case .speech: return l.text("听写", "Dictation")
        case .translate: return l.text("翻译", "Translation")
        case .rewrite: return l.text("改写", "Rewrite")
        case .ask: return l.text("随便问", "Ask")
        case .failures: return l.text("失败", "Failed")
        }
    }
    func matches(_ entry: HistoryEntry, query: String) -> Bool {
        if !query.isEmpty && !entry.text.localizedCaseInsensitiveContains(query) &&
            entry.submission?.text.localizedCaseInsensitiveContains(query) != true { return false }
        return includes(entry.mode, entry.status)
    }
    func includes(_ mode: DictationMode, _ status: HistoryStatus) -> Bool {
        switch self {
        case .all: return true
        case .speech: return [.verbatim, .dictate].contains(mode)
        case .translate: return mode == .translate
        case .rewrite: return mode == .rewrite
        case .ask: return mode == .ask
        case .failures: return [.empty, .failed, .silent].contains(status)
        }
    }
    func sections(_ entries: [HistoryEntry], query: String, calendar: Calendar = .current) -> [(day: Date, rows: [HistoryEntry])] {
        let filtered = entries.filter { matches($0, query: query) }.sorted {
            $0.date == $1.date ? $0.id.uuidString > $1.id.uuidString : $0.date > $1.date
        }
        let groups = Dictionary(grouping: filtered) { calendar.startOfDay(for: $0.date) }
        return groups.keys.sorted(by: >).map { ($0, groups[$0] ?? []) }
    }
}

extension HistoryEntry {
    func line(_ l: InterfaceLanguage) -> String {
        switch status {
        case .success: return text
        case .processing: return l.text("正在识别…", "Processing…")
        case .silent: return l.text("音频无声。", "Silent audio.")
        case .empty: return l.text("未识别到文字。", "No transcript.")
        case .failed: return attempts.last?.error ?? l.text("识别中断。", "Recognition interrupted.")
        case .cancelled: return l.text("已取消", "Cancelled")
        }
    }
}

@MainActor final class HistoryPlayer: ObservableObject {
    @Published var current: UUID?
    @Published var elapsed = 0.0
    @Published var playing = false
    @Published var duration = 0.0
    private var player: AVAudioPlayer?
    private var loading: Task<Void, Never>?
    private var clock: Task<Void, Never>?

    func toggle(_ id: UUID, model: PreferencesModel) {
        if current == id, let player {
            if playing { player.pause(); playing = false }
            else { playing = player.play() }
            return
        }
        stop()
        current = id
        loading = Task { [weak self] in
            do {
                let data = try await model.audioData(id)
                try Task.checkCancellation()
                guard let self, current == id else { return }
                let audio = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
                guard audio.play() else { throw DictationError.audioUnavailable }
                player = audio
                duration = audio.duration
                playing = true
                clock = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                        guard let self, let player else { return }
                        elapsed = player.currentTime
                        if playing && !player.isPlaying { stop(); return }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.stop()
                model.notice = model.settings.interfaceLanguage.text("无法播放此录音。", "Audio unavailable.")
            }
        }
    }

    func seek(_ value: Double) { elapsed = value; player?.currentTime = value }
    func stop() {
        loading?.cancel(); clock?.cancel()
        player?.stop(); player = nil
        playing = false; current = nil; elapsed = 0; duration = 0
    }
}

struct PlaybackStrip: View {
    let id: UUID
    @ObservedObject var player: HistoryPlayer
    @ObservedObject var model: PreferencesModel
    var body: some View {
        let l = model.settings.interfaceLanguage
        HStack(spacing: 12) {
            Button { player.toggle(id, model: model) } label: {
                Image(systemName: player.playing ? "pause.fill" : "play.fill")
            }.buttonStyle(.plain).accessibilityLabel(player.playing ? l.text("暂停", "Pause") : l.text("播放", "Play"))
            Slider(value: Binding(get: { player.elapsed }, set: { player.seek($0) }),
                   in: 0...max(0.1, player.duration)).accessibilityLabel(l.text("播放进度", "Position"))
            Text("\(time(player.elapsed)) / \(time(player.duration))").monospacedDigit().font(.caption)
        }
        .foregroundStyle(HTTheme.accent).padding(10).background(HTTheme.mint, in: RoundedRectangle(cornerRadius: 9))
    }
    private func time(_ value: Double) -> String { String(format: "%02d:%02d", Int(value)/60, Int(value)%60) }
}

struct HistoryPage: View {
    @ObservedObject var model: PreferencesModel
    @StateObject private var player = HistoryPlayer()
    @State private var filter = HistoryFilter.all
    @State private var query = ""
    @State private var showSearch = false
    @FocusState private var searching: Bool
    @State private var details: HistoryEntry?
    @State private var retry: HistoryEntry?
    @State private var removing: HistoryEntry?
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(l.text("历史记录", "History")).font(.system(size: 30, weight: .bold)).fixedSize()
                Spacer()
                if showSearch {
                    TextField(l.text("搜索原文或终稿", "Search drafts"), text: $query)
                        .textFieldStyle(.roundedBorder).focused($searching).frame(maxWidth: 190)
                        .onExitCommand { query = ""; showSearch = false }
                }
                Button {
                    showSearch.toggle()
                    if showSearch { searching = true } else { query = "" }
                } label: {
                    Image(systemName: showSearch ? "xmark" : "magnifyingglass").frame(width: 30, height: 30)
                        .background(HTTheme.rail, in: Circle())
                }.buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel(l.text("搜索", "Search"))
                HistoryRetentionPicker(model: model)
            }
            .padding(.top, 22)
            Text(l.text("录音和文字仅保存在此 Mac，按所选期限自动清理。", "Recordings and text stay on this Mac until they expire."))
                .foregroundStyle(HTTheme.muted).font(.callout)
            HStack(spacing: 2) {
                ForEach(HistoryFilter.allCases, id: \.self) { item in
                    Button { filter = item } label: {
                        Text(item.title(l)).padding(.horizontal, 10).frame(height: 29)
                            .foregroundStyle(item == filter ? HTTheme.ink : HTTheme.muted)
                            .background(item == filter ? HTTheme.paper : Color.clear, in: Capsule())
                            .contentShape(Capsule())
                    }.buttonStyle(.plain).accessibilityAddTraits(item == filter ? .isSelected : [])
                }
            }.padding(4).background(HTTheme.rail, in: Capsule())
            if let error = model.historyError { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            records
        }
        .padding(.horizontal, 24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $details) { item in
            HistoryDetails(id: item.id, model: model, player: player)
        }
        .sheet(item: $retry) { item in
            RetryView(entry: item, model: model)
        }
        .alert(l.text("删除这条转录？", "Delete transcript?"),
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { item in
            Button(l.text("取消", "Cancel"), role: .cancel) {}
            Button(l.text("删除转录", "Delete"), role: .destructive) { model.onDeleteHistory(item.id) }
        } message: { _ in Text(l.text("同时删除录音、重试版本与关联终稿。", "Also removes audio, retries and linked final text.")) }
        .task(id: HistoryQuery(filter: filter, text: query)) {
            if !query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            model.onBrowseHistory(HistoryQuery(filter: filter, text: query))
        }
        .onDisappear {
            player.stop()
            model.onBrowseHistory(nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) {
            if PreferencesModel.closesWorkspace($0, owner: model.window) { player.stop() }
        }
        .onChange(of: model.history.map(\.id)) {
            if let current = player.current, !model.history.contains(where: { $0.id == current }) { player.stop() }
        }
    }

    @ViewBuilder private var records: some View {
        let groups = filter.sections(model.history, query: query)
        if groups.isEmpty && model.loadingHistory {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if groups.isEmpty {
            ContentUnavailableView(model.settings.historyRetention == .disabled ? l.text("已关闭历史记录", "History is off") :
                (query.isEmpty ? l.text("暂无记录", "No records yet") : l.text("没有匹配结果", "No results")),
                systemImage: "clock.arrow.circlepath")
        } else {
            // Keep days and rows in one lazy stack so appending to a long day
            // does not shift the viewport or bring the next page into view.
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups, id: \.day) { section in
                        Text(dayTitle(section.day)).font(.callout).foregroundStyle(HTTheme.muted)
                            .padding(.vertical, 13)
                        ForEach(section.rows) { entry in
                            let top: CGFloat = section.rows.first?.id == entry.id ? 11 : 0
                            let bottom: CGFloat = section.rows.last?.id == entry.id ? 11 : 0
                            HistoryLine(entry: entry, model: model, player: player,
                                        details: { details = entry }, retry: { retry = entry }, remove: { removing = entry })
                                .overlay(UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                                               bottomTrailingRadius: bottom, topTrailingRadius: top)
                                    .strokeBorder(HTTheme.line, lineWidth: 0.5).allowsHitTesting(false))
                                .onAppear {
                                    if entry.id == model.history.last?.id { model.onMoreHistory() }
                                }
                        }
                    }
                    if model.hasMoreHistory {
                        Button(l.text("加载更多", "Load more"), action: model.onMoreHistory)
                            .buttonStyle(.plain).foregroundStyle(HTTheme.accent)
                            .disabled(model.loadingHistory)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                    }
                }.padding(.horizontal, 1).padding(.bottom, 24)
            }
            .id(HistoryQuery(filter: filter, text: query))
        }
    }
    private func dayTitle(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return l.text("今天", "Today") }
        if Calendar.current.isDateInYesterday(day) { return l.text("昨天", "Yesterday") }
        return day.formatted(.dateTime.year().month().day().locale(Locale(identifier: l.usesChinese ? "zh_CN" : "en_US")))
    }
}

@MainActor func copyHistoryText(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

private struct HistoryLine: View {
    let entry: HistoryEntry
    @ObservedObject var model: PreferencesModel
    @ObservedObject var player: HistoryPlayer
    let details: () -> Void
    let retry: () -> Void
    let remove: () -> Void
    @State private var hovering = false
    @State private var expanded = false
    @FocusState private var focused: String?
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    private var toolsVisible: Bool { hovering || focused != nil || voiceOver || player.current == entry.id || entry.status != .success }

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(entry.date, format: .dateTime.hour().minute())
                    .font(.callout.monospacedDigit()).foregroundStyle(HTTheme.muted)
                Button { expanded.toggle() } label: {
                    Text(entry.line(l)).font(.system(size: 14)).lineSpacing(4)
                        .foregroundStyle(entry.status == .success ? HTTheme.ink : HTTheme.muted)
                        .lineLimit(expanded ? nil : 3).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).focused($focused, equals: "line")
                if model.retrying.contains(entry.id) {
                    ProgressView().controlSize(.small)
                } else if entry.status != .success && entry.hasAudio && entry.status != .processing {
                    Button(l.text("重试", "Retry"), action: retry).buttonStyle(HTButtonStyle())
                }
                actions
            }
            if player.current == entry.id { PlaybackStrip(id: entry.id, player: player, model: model) }
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .background(hovering ? HTTheme.rail.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle()).onHover { hovering = $0 }
        .accessibilityAction(named: Text(l.text("查看全部内容", "View details")), details)
    }

    private var actions: some View {
        HStack(spacing: 5) {
            if !entry.text.isEmpty { icon("square.on.square", l.text("复制", "Copy")) { copyHistoryText(entry.text) } }
            icon(player.current == entry.id && player.playing ? "pause" : "play", l.text("播放音频", "Play audio")) {
                player.toggle(entry.id, model: model)
            }.disabled(!entry.hasAudio)
            icon(entry.flagged ? "flag.fill" : "flag", l.text("标记或取消标记", "Toggle flag")) { model.onFlag(entry.id) }
                .foregroundStyle(entry.flagged ? HTTheme.accent : HTTheme.muted)
            Menu {
                Button(l.text("查看全部内容", "View details"), action: details)
                Divider()
                Button(l.text("重试", "Retry"), action: retry)
                    .disabled(!entry.hasAudio || model.retrying.contains(entry.id) || entry.status == .processing)
                Button(l.text("下载音频", "Download audio")) { download() }.disabled(!entry.hasAudio)
                if !entry.hasAudio { Text(l.text("无可用录音", "No recording available")) }
                Divider()
                Button(l.text("删除转录", "Delete transcript"), role: .destructive, action: remove)
            } label: {
                Image(systemName: "ellipsis").frame(width: 24, height: 24).contentShape(Rectangle())
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(l.text("更多", "More")).focused($focused, equals: "more")
        }.foregroundStyle(HTTheme.muted)
        .opacity(toolsVisible || entry.flagged ? 1 : 0.011)
        .focusSection()
    }
    private func icon(_ name: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).frame(width: 20, height: 22).contentShape(Rectangle()) }
            .buttonStyle(.plain).accessibilityLabel(label).help(label).focused($focused, equals: label)
    }
    private func download() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = "HeyType-\(entry.id.uuidString.prefix(8)).wav"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let data = try await model.audioData(entry.id)
                try data.write(to: url, options: .atomic)
            } catch { model.notice = l.text("下载失败，请检查录音与目标目录。", "Unable to save the recording.") }
        }
    }
}
