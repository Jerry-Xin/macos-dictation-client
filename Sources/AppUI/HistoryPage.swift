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
    private func applyRetention(_ value: HistoryRetention) {
        model.settings.historyRetention = value
        if value == .disabled && model.cloud.signedIn && model.cloud.historySyncOn {
            model.cloud.confirmRetentionOff = true
        }
    }

    var body: some View {
        Menu {
            ForEach([HistoryRetention.days30, .days7, .day1, .forever, .disabled], id: \.self) { value in
                Button {
                    if Self.removedCount(model.historyIndex, value) > 0 { pending = value }
                    else { applyRetention(value) }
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
            Button(l.text("确认删除", "Delete"), role: .destructive) { applyRetention(value) }
        } message: { value in
            let count = Self.removedCount(model.historyIndex, value)
            Text(l.text("将删除 \(count) 条历史及其录音和关联稿件。此操作无法撤销。",
                        "This permanently removes \(count) records, audio and associated drafts."))
        }
    }
}

public struct HistoryEntryPermissions: Equatable, Sendable {
    public let isRemote: Bool
    public let deviceName: String
    public let canPlay: Bool
    public let canDownload: Bool
    public let canRetry: Bool
    public let canDelete: Bool
    public let audioHelp: String
    public let deleteHelp: String

    public init(entry: HistoryEntry, localDevice: UUID?, deviceName: String,
                retrying: Bool = false, language l: InterfaceLanguage) {
        let remote = entry.isRemote(localDevice: localDevice)
        self.isRemote = remote
        self.deviceName = deviceName
        self.canPlay = !remote && entry.hasAudio
        self.canDownload = !remote && entry.hasAudio
        self.canRetry = !remote && entry.hasAudio && !retrying && entry.status != .processing
        self.canDelete = !remote
        if remote {
            self.audioHelp = l.text("录音保存在 \(deviceName) 上", "Recording is stored on \(deviceName)")
            self.deleteHelp = l.text("只能在 \(deviceName) 上删除这条记录", "This record can only be deleted on \(deviceName)")
        } else if !entry.hasAudio {
            self.audioHelp = l.text("无可用录音", "No recording available")
            self.deleteHelp = l.text("删除转录", "Delete transcript")
        } else {
            self.audioHelp = l.text("播放音频", "Play audio")
            self.deleteHelp = l.text("删除转录", "Delete transcript")
        }
    }
}

public enum HistoryFilter: CaseIterable, Sendable {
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
    @State private var deviceFilter = HistoryDeviceFilter.saved()
    @State private var query = ""
    @State private var showSearch = false
    @FocusState private var searching: Bool
    @State private var details: HistoryEntry?
    @State private var retry: HistoryEntry?
    @State private var removing: HistoryEntry?
    @State private var confirmRebuild = false
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    private var showDeviceFilter: Bool {
        model.cloud.signedIn && model.cloud.historySyncOn && model.cloud.hasSeveralDevices
    }

    private var effectiveDeviceFilter: HistoryDeviceFilter {
        guard showDeviceFilter else { return .local }
        if case .device(let id) = deviceFilter,
           !model.cloud.activeDevices.contains(where: { UUID(uuidString: $0.id) == id }) {
            return .local
        }
        return deviceFilter
    }

    private var currentQuery: HistoryQuery {
        HistoryQuery(filter: filter, text: query, device: effectiveDeviceFilter)
    }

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
            Text(model.cloud.historySyncOn
                 ? l.text("录音仅保存在此 Mac；此 Mac 的历史文字同步已开启，按本机期限自动清理。",
                          "Recordings stay on this Mac; text history sync is on for this Mac.")
                 : l.text("录音和文字仅保存在此 Mac，按所选期限自动清理。",
                          "Recordings and text stay on this Mac until they expire."))
                .foregroundStyle(HTTheme.muted).font(.callout)
            HStack(spacing: 10) {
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
                Spacer(minLength: 0)
                if showDeviceFilter {
                    deviceFilterMenu
                }
            }
            if let error = model.historyError {
                HStack(alignment: .center, spacing: 12) {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                    if model.historyIndex.isEmpty {
                        Button(model.cloud.canRestoreHistoryFromCloud
                               ? l.text("重建并从云端恢复…", "Rebuild & Restore from Cloud…")
                               : l.text("重建本机历史库…", "Rebuild Local History…")) {
                            confirmRebuild = true
                        }
                        .buttonStyle(HTButtonStyle(primary: true))
                        .disabled(model.loadingHistory)
                    }
                }
            }
            records
        }
        .padding(.horizontal, 24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $details) { item in
            HistoryDetails(id: item.id, model: model, player: player)
        }
        .sheet(item: $retry) { item in
            RetryView(entry: item, model: model)
        }
        .disabled(confirmRebuild)
        .accessibilityHidden(confirmRebuild)
        .overlay {
            if confirmRebuild {
                ConfirmationHUD(
                    title: model.cloud.canRestoreHistoryFromCloud
                        ? l.text("重建无法解密的本机历史归档，并从云端自动恢复已同步的历史文字记录？词典保持不变。",
                                 "Rebuild the unreadable local history archive and automatically restore your cloud-synced text history? Your dictionary will be kept.")
                        : l.text("清理本机无法解密的旧历史归档并用当前设备密钥重新初始化？词典保持不变。",
                                 "Clear the unreadable local history archive and reinitialize it with a new device key? Your dictionary will be kept."),
                    actionTitle: model.cloud.canRestoreHistoryFromCloud
                        ? l.text("重建并恢复", "Rebuild & Restore")
                        : l.text("重建历史库", "Rebuild Archive"),
                    language: l,
                    onCancel: { confirmRebuild = false },
                    onConfirm: {
                        confirmRebuild = false
                        model.onRebuildHistory()
                    }
                )
            }
        }
        .alert(l.text("删除这条转录？", "Delete transcript?"),
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { item in
            Button(l.text("取消", "Cancel"), role: .cancel) {}
            Button(l.text("删除转录", "Delete"), role: .destructive) { model.onDeleteHistory(item.id) }
        } message: { _ in
            Text(model.cloud.historySyncOn
                 ? l.text("同时删除录音、重试版本、关联终稿及云端副本。",
                          "Also removes audio, retries, linked final text and cloud copies.")
                 : l.text("同时删除录音、重试版本与关联终稿。",
                          "Also removes audio, retries and linked final text."))
        }
        .task(id: currentQuery) {
            if !query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            model.onBrowseHistory(currentQuery)
        }
        .onChange(of: model.cloud.signedIn) { _, signedIn in
            if !signedIn { deviceFilter = .local }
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

    private var deviceFilterTitle: String {
        let raw: String = switch effectiveDeviceFilter {
        case .local: l.text("本机", "This Mac")
        case .all: l.text("全部设备", "All devices")
        case .device(let id): model.cloud.deviceName(id, l)
        }
        return raw.count > 16 ? String(raw.prefix(15)) + "…" : raw
    }

    private var deviceFilterMenu: some View {
        let filtered = effectiveDeviceFilter != .local
        return Menu {
            deviceMenuItem(.local, l.text("本机", "This Mac"))
            deviceMenuItem(.all, l.text("全部设备", "All devices"))
            ForEach(model.cloud.activeDevices.filter { !model.cloud.isCurrentDevice($0) }) { device in
                if let uuid = UUID(uuidString: device.id) {
                    deviceMenuItem(.device(uuid), device.name)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 12))
                    .foregroundStyle(filtered ? HTTheme.accent : HTTheme.muted)
                Text(deviceFilterTitle)
                    .font(.system(size: 13, weight: filtered ? .medium : .regular))
                    .foregroundStyle(filtered ? HTTheme.accent : HTTheme.ink)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(filtered ? HTTheme.accent : HTTheme.muted)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(filtered ? HTTheme.mint : HTTheme.paper, in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(filtered ? HTTheme.accent.opacity(0.45) : HTTheme.muted.opacity(0.45), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(l.text("来源设备：\(deviceFilterTitle)", "Source device: \(deviceFilterTitle)"))
    }

    @ViewBuilder private func deviceMenuItem(_ choice: HistoryDeviceFilter, _ title: String) -> some View {
        Button {
            deviceFilter = choice
            choice.save()
        } label: {
            if effectiveDeviceFilter == choice {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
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
            .id(currentQuery)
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

    private var permissions: HistoryEntryPermissions {
        HistoryEntryPermissions(
            entry: entry,
            localDevice: model.cloud.localDevice,
            deviceName: model.cloud.deviceName(entry.deviceID, l),
            retrying: model.retrying.contains(entry.id),
            language: l
        )
    }

    var body: some View {
        let perms = permissions
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(entry.date, format: .dateTime.hour().minute())
                    .font(.callout.monospacedDigit()).foregroundStyle(HTTheme.muted)
                if perms.isRemote {
                    Text(perms.deviceName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HTTheme.muted)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(HTTheme.rail, in: Capsule())
                        .help(perms.audioHelp)
                }
                Button { expanded.toggle() } label: {
                    Text(entry.line(l)).font(.system(size: 14)).lineSpacing(4)
                        .foregroundStyle(entry.status == .success ? HTTheme.ink : HTTheme.muted)
                        .lineLimit(expanded ? nil : 3).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).focused($focused, equals: "line")
                if model.retrying.contains(entry.id) {
                    ProgressView().controlSize(.small)
                } else if entry.status != .success && perms.canRetry {
                    Button(l.text("重试", "Retry"), action: retry).buttonStyle(HTButtonStyle())
                }
                actions(perms)
            }
            if player.current == entry.id { PlaybackStrip(id: entry.id, player: player, model: model) }
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .background(hovering ? HTTheme.rail.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 9))
        .contentShape(Rectangle()).onHover { hovering = $0 }
        .accessibilityAction(named: Text(l.text("查看全部内容", "View details")), details)
    }

    private func actions(_ perms: HistoryEntryPermissions) -> some View {
        HStack(spacing: 5) {
            if !entry.text.isEmpty { icon("square.on.square", l.text("复制", "Copy")) { copyHistoryText(entry.text) } }
            ZStack {
                icon(player.current == entry.id && player.playing ? "pause" : "play", perms.audioHelp) {
                    player.toggle(entry.id, model: model)
                }
                .disabled(!perms.canPlay)
            }
            .help(perms.audioHelp)

            if perms.isRemote {
                ZStack {
                    Image(systemName: "trash")
                        .frame(width: 20, height: 22)
                        .foregroundStyle(HTTheme.muted.opacity(0.4))
                }
                .help(perms.deleteHelp)
                .accessibilityLabel(perms.deleteHelp)
            } else {
                icon(entry.flagged ? "flag.fill" : "flag", l.text("标记或取消标记", "Toggle flag")) { model.onFlag(entry.id) }
                    .foregroundStyle(entry.flagged ? HTTheme.accent : HTTheme.muted)
            }

            Menu {
                Button(l.text("查看全部内容", "View details"), action: details)
                Divider()
                Button(l.text("重试", "Retry"), action: retry)
                    .disabled(!perms.canRetry)
                Button(l.text("下载音频", "Download audio")) { download() }
                    .disabled(!perms.canDownload)
                if !perms.canPlay { Text(perms.audioHelp) }
                Divider()
                Button(l.text("删除转录", "Delete transcript"), role: .destructive, action: remove)
                    .disabled(!perms.canDelete)
                if perms.isRemote { Text(perms.deleteHelp) }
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
