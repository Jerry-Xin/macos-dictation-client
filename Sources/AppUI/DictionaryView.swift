import DictationContracts
import Foundation
import HeyTypeCloud
import SwiftUI
import UniformTypeIdentifiers

enum WordFilter: String, CaseIterable {
    case all, auto, manual

    func title(_ language: InterfaceLanguage) -> String {
        switch self {
        case .all: language.text("全部", "All")
        case .auto: language.text("自动添加", "Automatic")
        case .manual: language.text("手动添加", "Manual")
        }
    }

    var symbol: String? {
        switch self {
        case .all: nil
        case .auto: "sparkle"
        case .manual: "pencil"
        }
    }

    func terms(_ settings: DictationSettings, query: String) -> [String] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return settings.vocabulary.filter {
            (self == .all || settings.termSources[$0] == rawValue) &&
                (search.isEmpty || $0.localizedCaseInsensitiveContains(search))
        }
    }
}

/// Source-kind filter in the V4 dictionary UI (Mac design 6.6).
public enum DictionarySourceFilter: String, CaseIterable, Sendable {
    case all, manual, auto, imported

    public func title(_ language: InterfaceLanguage) -> String {
        switch self {
        case .all: language.text("全部", "All")
        case .manual: language.text("手动", "Manual")
        case .auto: language.text("自动学习", "Auto-learned")
        case .imported: language.text("导入", "Imported")
        }
    }

    public var symbol: String? {
        switch self {
        case .all: nil
        case .manual: "pencil"
        case .auto: "sparkle"
        case .imported: "square.and.arrow.down"
        }
    }

    public func matches(_ entry: DictionaryEntry) -> Bool {
        switch self {
        case .all: true
        case .manual: entry.hasSource(.manual)
        case .auto: entry.hasSource(.auto)
        case .imported: entry.hasSource(.imported)
        }
    }
}

/// Source-device filter in the V4 dictionary UI (shown when signed in with >= 2 devices, Mac design 6.6).
public enum DictionaryDeviceFilter: Hashable, Sendable {
    case all
    case local
    case device(UUID)
    case shared

    public func matches(_ entry: DictionaryEntry, localDevice: UUID) -> Bool {
        switch self {
        case .all:
            return true
        case .local:
            return entry.isFrom(device: localDevice)
        case .device(let id):
            return entry.isFrom(device: id)
        case .shared:
            return Set(entry.sources.map(\.deviceID)).count >= 2
        }
    }
}

public enum DictionaryFiltering {
    public static func filter(
        _ entries: [DictionaryEntry],
        source: DictionarySourceFilter = .all,
        device: DictionaryDeviceFilter = .all,
        localDevice: UUID,
        query: String = ""
    ) -> [DictionaryEntry] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            source.matches(entry)
                && device.matches(entry, localDevice: localDevice)
                && (search.isEmpty
                    || entry.term.localizedCaseInsensitiveContains(search)
                    || entry.variants.contains { $0.localizedCaseInsensitiveContains(search) })
        }
    }
}

extension TermSourceKind {
    func title(_ l: InterfaceLanguage) -> String {
        switch self {
        case .manual: l.text("手动", "Manual")
        case .auto: l.text("自动学习", "Auto-learned")
        case .imported: l.text("导入", "Imported")
        }
    }

    var symbol: String {
        switch self {
        case .manual: "pencil"
        case .auto: "sparkle"
        case .imported: "square.and.arrow.down"
        }
    }
}

/// Mutate a settings snapshot or `DictionaryStore`, then publish it once so spellings and sources stay consistent.
enum TermEditor {
    enum Issue: Error, Equatable {
        case invalid, duplicate, stale, full

        func message(_ language: InterfaceLanguage) -> String {
            switch self {
            case .invalid: language.text("请输入 1 到 96 个字符的词条。", "Enter a term with 1 to 96 characters.")
            case .duplicate: language.text("这个词条已存在。", "This term is already in your dictionary.")
            case .stale: language.text("这个词条已改变，请重新选择。", "This term changed. Please select it again.")
            case .full: language.text("词典已满。删除部分词条后可继续添加。", "Dictionary full. Remove some terms before adding more.")
            }
        }
    }

    struct Removal {
        let term: String
        let origin: String?
        let dates: TermTimestamps?
        let index: Int

        func restore(_ settings: inout DictationSettings) throws {
            try TermEditor.save(term, in: &settings)
            settings.vocabulary.removeLast()
            settings.vocabulary.insert(term, at: min(index, settings.vocabulary.count))
            settings.termSources[term] = origin
            settings.termTimestamps[term] = dates
        }
    }

    struct StoreRemoval {
        let entry: DictionaryEntry

        func restore(in store: DictionaryStore, limit: Int = DictionaryVocabulary.capacity) throws {
            guard store.entry(term: entry.term) == nil else { throw Issue.duplicate }
            if entry.enabled, store.enabledCount >= limit { throw Issue.full }
            let primary = entry.sources.last { $0.deviceID == store.deviceID }?.kind
                ?? entry.sources.first?.kind ?? .manual
            guard let added = store.add(entry.term, source: primary, at: entry.createdAt ?? entry.updatedAt, limit: limit) else {
                throw Issue.full
            }
            if !entry.enabled {
                store.setEnabled(added.localID, false)
            }
        }
    }

    static func save(_ raw: String, replacing old: String? = nil, in settings: inout DictationSettings,
                     now: Date = Date()) throws {
        guard let term = DictionaryVocabulary.term(raw) else { throw Issue.invalid }
        let key = DictionaryVocabulary.matchKey(term)
        guard !settings.vocabulary.contains(where: {
            $0 != old && DictionaryVocabulary.term($0).map(DictionaryVocabulary.matchKey) == key
        }) else { throw Issue.duplicate }

        if let old {
            guard let index = settings.vocabulary.firstIndex(of: old) else { throw Issue.stale }
            settings.vocabulary[index] = term
            let source = settings.termSources.removeValue(forKey: old)
            settings.termSources[term] = source
        } else {
            guard DictionaryVocabulary.remainingSlots(count: settings.vocabulary.count) > 0 else { throw Issue.full }
            settings.vocabulary.append(term)
            settings.termSources[term] = WordFilter.manual.rawValue
        }
        settings.recordTermSave(term, replacing: old, at: now)
    }

    static func remove(_ term: String, in settings: inout DictationSettings) -> Removal? {
        guard let index = settings.vocabulary.firstIndex(of: term) else { return nil }
        settings.vocabulary.remove(at: index)
        return Removal(term: term, origin: settings.termSources.removeValue(forKey: term),
                       dates: settings.termTimestamps.removeValue(forKey: term), index: index)
    }

    /// Saves or renames a term through `DictionaryStore` (the single editing entry point, Mac design 6.2 & 6.4).
    static func save(_ raw: String, replacingID: UUID? = nil, in store: DictionaryStore,
                     limit: Int = DictionaryVocabulary.capacity, now: Date = Date()) throws {
        guard let term = DictionaryVocabulary.term(raw) else { throw Issue.invalid }
        if let replacingID {
            guard store.entry(replacingID) != nil else { throw Issue.stale }
            switch store.rename(replacingID, to: term) {
            case .renamed, .unchanged: return
            case .duplicate: throw Issue.duplicate
            case .invalid: throw Issue.invalid
            }
        } else {
            if store.entry(term: term) != nil { throw Issue.duplicate }
            guard store.enabledCount < limit else { throw Issue.full }
            guard store.add(term, source: .manual, at: now, limit: limit) != nil else { throw Issue.full }
        }
    }

    static func remove(_ id: UUID, in store: DictionaryStore) -> StoreRemoval? {
        guard let existing = store.entry(id) else { return nil }
        store.remove(id)
        return StoreRemoval(entry: existing)
    }
}

@MainActor struct DictionaryView: View {
    @ObservedObject var model: PreferencesModel
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    private var entries: [DictionaryEntry] { model.dictionaryEntries }
    @State private var query = ""
    @State private var sourceFilter: DictionarySourceFilter = .all
    @State private var deviceFilter: DictionaryDeviceFilter = .all
    @State private var editingID: UUID?
    @State private var pendingSyncedDelete: DictionaryEntry?
    @State private var feedback: Feedback?
    @State private var exporting = false
    @State private var exportDocument: DictionaryDocument?
    @State private var infoTriggerHovered = false
    @State private var infoCardHovered = false
    @State private var infoPinned = false
    @State private var infoCloseTask: Task<Void, Never>?

    private var showingCapacityInfo: Bool {
        infoTriggerHovered || infoCardHovered || infoPinned
    }

    static func columnCount(width: CGFloat) -> Int {
        width >= 740 ? 4 : width >= 520 ? 3 : 2
    }

    private var effectiveDeviceFilter: DictionaryDeviceFilter {
        guard model.cloud.hasSeveralDevices else { return .all }
        if case .device(let id) = deviceFilter,
           !model.cloud.activeDevices.contains(where: { UUID(uuidString: $0.id) == id }) {
            return .all
        }
        return deviceFilter
    }

    var body: some View {
        let matches = DictionaryFiltering.filter(
            entries,
            source: sourceFilter,
            device: effectiveDeviceFilter,
            localDevice: model.cloud.localDevice,
            query: query
        )
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Text(l.text("词典", "Dictionary"))
                    .font(.system(size: 30, weight: .bold)).accessibilityAddTraits(.isHeader)
                capacityInfoTrigger
                Spacer()
                Button { editingID = nil; model.addingTerm = true } label: {
                    Label(l.text("新词", "New word"), systemImage: "plus")
                }
                .buttonStyle(HTButtonStyle(primary: true))
                .keyboardShortcut("n", modifiers: .command)
                .disabled(capacity.isFull)
            }
            .zIndex(20)
            if let capacityNotice = capacity.notice(l) {
                Text(capacityNotice)
                    .font(.system(size: 12))
                    .foregroundStyle(HTTheme.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            toolbar
            if matches.isEmpty {
                ContentUnavailableView(
                    entries.isEmpty ? l.text("还没有词条", "No words yet") : l.text("没有匹配的词条", "No matches"),
                    systemImage: entries.isEmpty ? "book.closed" : "magnifyingglass",
                    description: Text(entries.isEmpty
                        ? l.text("点击「新词」添加常用人名和术语，或导入 CSV。", "Use New word to add names and terms or import a CSV file.")
                        : l.text("试试其他搜索词或筛选条件。", "Try another search or filter."))
                )
            } else {
                GeometryReader { geometry in
                    let columns = Self.columnCount(width: geometry.size.width)
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 9), count: columns), spacing: 10) {
                            ForEach(matches) { entry in
                                TermCell(
                                    entry: entry,
                                    language: l,
                                    showToggleEnabled: !entry.enabled || entries.count > DictionaryVocabulary.capacity,
                                    onEdit: { editingID = entry.localID; model.addingTerm = true },
                                    onToggleEnabled: { toggleEnabled(entry) },
                                    onRemove: { requestRemoval(entry) }
                                )
                            }
                        }
                        .padding(.bottom, feedback == nil ? 8 : 58)
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .bottom) {
            if let feedback {
                HStack(spacing: 12) {
                    Text(feedback.message).lineLimit(2)
                    if let removal = feedback.removal {
                        Button(l.text("撤销", "Undo")) { restore(removal) }
                            .buttonStyle(HTButtonStyle())
                    }
                    Button { self.feedback = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .accessibilityLabel(l.text("关闭", "Close"))
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(HTTheme.paper)
                .padding(.vertical, 9).padding(.horizontal, 15)
                .background(HTTheme.ink, in: RoundedRectangle(cornerRadius: 12))
                .padding(16)
                .task(id: feedback.id) {
                    do { try await Task.sleep(for: .seconds(8)) } catch { return }
                    if self.feedback?.id == feedback.id { self.feedback = nil }
                }
            }
        }
        .sheet(isPresented: $model.addingTerm, onDismiss: { editingID = nil }) {
            TermSheet(model: model, editingID: editingID) { imported in
                if editingID == nil { query = ""; sourceFilter = .all; deviceFilter = .all }
                feedback = imported.map { Feedback(message: $0) }
                model.addingTerm = false
            }
        }
        .alert(
            l.text("删除词条？", "Delete word?"),
            isPresented: Binding(
                get: { pendingSyncedDelete != nil },
                set: { if !$0 { pendingSyncedDelete = nil } }
            ),
            presenting: pendingSyncedDelete
        ) { entry in
            Button(l.text("取消", "Cancel"), role: .cancel) {}
            Button(l.text("删除", "Delete"), role: .destructive) {
                _ = TermEditor.remove(entry.localID, in: model.dictionary)
                model.syncDictionaryFromStore()
                feedback = Feedback(message: l.text("已删除“\(entry.term)”", "Removed “\(entry.term)”"))
            }
        } message: { entry in
            Text(l.text("“\(entry.term)”将从所有设备删除。",
                        "“\(entry.term)” will be removed from all your devices."))
        }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .commaSeparatedText,
                      defaultFilename: "HeyType Dictionary") { result in
            exportDocument = nil
            switch result {
            case .success:
                feedback = Feedback(message: l.text("已导出词典。", "Dictionary exported."))
            case .failure(let error):
                if (error as NSError).code == NSUserCancelledError { return }
                feedback = Feedback(message: l.text("无法保存词典文件。", "The dictionary file could not be saved."))
            }
        }
        .onAppear {
            if model.cloud.signedIn && model.cloud.vocabularyLimit == nil {
                model.cloud.onRefresh()
            }
        }
    }

    private var capacity: DictionaryCapacity {
        let enabledCount = entries.filter(\.enabled).count
        return DictionaryCapacity.current(
            count: enabledCount,
            totalCount: entries.count,
            settings: model.settings,
            cloudLimit: model.cloud.vocabularyLimit
        )
    }

    private var capacityInfoTrigger: some View {
        HStack(spacing: 5) {
            Text(verbatim: capacity.counter)
                .monospacedDigit()
                .font(.system(size: 13))
                .foregroundStyle(HTTheme.muted)
            Button {
                infoPinned.toggle()
            } label: {
                Image(systemName: showingCapacityInfo ? "info.circle.fill" : "info.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(showingCapacityInfo ? HTTheme.accent : HTTheme.muted)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(capacity.explanation(l))
            .accessibilityLabel(l.text("词典容量说明", "Dictionary limit details"))
            .accessibilityValue(capacity.explanation(l))
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onHover { hovering in
            updateInfoHover(trigger: hovering, card: infoCardHovered)
        }
        .overlay(alignment: .topLeading) {
            if showingCapacityInfo {
                capacityInfoCard
                    .offset(x: 0, y: 28)
            }
        }
    }

    private var capacityInfoCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "book.closed.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(HTTheme.accent)
                Text(capacity.serviceHeader(l))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HTTheme.ink)
                Spacer(minLength: 4)
                if infoPinned {
                    Button {
                        infoPinned = false
                        infoTriggerHovered = false
                        infoCardHovered = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(HTTheme.muted)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(l.text("关闭说明", "Close details"))
                }
            }
            ForEach(Array(capacity.infoLines(l).enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: 6) {
                    Text("•")
                        .foregroundStyle(HTTheme.accent)
                    Text(line)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 12))
                .foregroundStyle(HTTheme.ink.opacity(0.86))
            }
        }
        .padding(13)
        .frame(width: 340, alignment: .leading)
        .background(HTTheme.paper, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(HTTheme.line, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
        .fixedSize()
        .onHover { hovering in
            updateInfoHover(trigger: infoTriggerHovered, card: hovering)
        }
    }

    private func updateInfoHover(trigger: Bool, card: Bool) {
        infoCloseTask?.cancel()
        if trigger { infoTriggerHovered = true }
        if card { infoCardHovered = true }
        if !trigger && !card {
            infoCloseTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(130))
                guard !Task.isCancelled else { return }
                infoTriggerHovered = false
                infoCardHovered = false
            }
        } else {
            if !trigger { infoTriggerHovered = false }
            if !card { infoCardHovered = false }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                ForEach(DictionarySourceFilter.allCases, id: \.self) { item in
                    Button { sourceFilter = item } label: {
                        HStack(spacing: 4) {
                            if let symbol = item.symbol {
                                Image(systemName: symbol)
                                    .foregroundStyle(item == .auto ? HTTheme.accent : HTTheme.muted)
                            }
                            Text(item.title(l))
                        }
                        .font(.system(size: 13, weight: sourceFilter == item ? .medium : .regular))
                        .foregroundStyle(sourceFilter == item ? HTTheme.ink : HTTheme.muted)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(HTTheme.paper.opacity(sourceFilter == item ? 1 : 0), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(sourceFilter == item ? .isSelected : [])
                }
            }
            .fixedSize()
            .padding(3)
            .background(HTTheme.rail, in: Capsule())
            Spacer(minLength: 0)
            if model.cloud.hasSeveralDevices {
                deviceFilterMenu
            }
            BorderedEntry(prompt: l.text("搜索词条", "Search words"), text: $query, symbol: "magnifyingglass")
                .frame(maxWidth: 180)
            Menu {
                Button(l.text("导出 CSV", "Export CSV")) {
                    exportDocument = DictionaryDocument(data: DictionaryCSV.encode(entries.map(\.term)))
                    exporting = true
                }
                .disabled(entries.isEmpty)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 30, height: 30)
                    .background(HTTheme.rail, in: Circle())
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .frame(width: 31)
            .accessibilityLabel(l.text("更多操作", "More actions"))
        }
    }

    private var deviceFilterTitle: String {
        let raw: String = switch effectiveDeviceFilter {
        case .all: l.text("全部设备", "All devices")
        case .local: l.text("本机", "This Mac")
        case .device(let id): model.cloud.deviceName(id, l)
        case .shared: l.text("多台设备共有", "Shared")
        }
        return raw.count > 16 ? String(raw.prefix(15)) + "…" : raw
    }

    private var deviceFilterMenu: some View {
        let filtered = effectiveDeviceFilter != .all
        return Menu {
            deviceMenuItem(.all, l.text("全部设备", "All devices"))
            deviceMenuItem(.local, l.text("本机", "This Mac"))
            ForEach(model.cloud.activeDevices.filter { !model.cloud.isCurrentDevice($0) }) { device in
                if let uuid = UUID(uuidString: device.id) {
                    deviceMenuItem(.device(uuid), device.name)
                }
            }
            deviceMenuItem(.shared, l.text("多台设备共有", "Shared by multiple devices"))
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

    @ViewBuilder private func deviceMenuItem(_ item: DictionaryDeviceFilter, _ title: String) -> some View {
        Button { deviceFilter = item } label: {
            if effectiveDeviceFilter == item {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private struct Feedback {
        let id = UUID()
        let message: String
        var removal: TermEditor.StoreRemoval?
    }

    private func toggleEnabled(_ entry: DictionaryEntry) {
        if !entry.enabled && entries.filter(\.enabled).count >= capacity.providerLimit {
            feedback = Feedback(message: l.text("已启用词条已达 \(capacity.limitText) 上限，请先停用或删除部分词条。",
                                                "\(capacity.limitText) terms are already active. Disable or remove some terms first."))
            return
        }
        if model.dictionary.setEnabled(entry.localID, !entry.enabled) {
            model.syncDictionaryFromStore()
        } else if !entry.enabled {
            feedback = Feedback(message: l.text("已启用词条已达 \(capacity.limitText) 上限，请先停用或删除部分词条。",
                                                "\(capacity.limitText) terms are already active. Disable or remove some terms first."))
        }
    }

    private func requestRemoval(_ entry: DictionaryEntry) {
        if model.cloud.dictionarySyncActive {
            pendingSyncedDelete = entry
            return
        }
        guard let removal = TermEditor.remove(entry.localID, in: model.dictionary) else { return }
        model.syncDictionaryFromStore()
        feedback = Feedback(message: l.text("已删除“\(entry.term)”", "Removed “\(entry.term)”"), removal: removal)
    }

    private func restore(_ removal: TermEditor.StoreRemoval) {
        do {
            try removal.restore(in: model.dictionary, limit: capacity.providerLimit)
            model.syncDictionaryFromStore()
            feedback = nil
        } catch {
            feedback = Feedback(message: (error as? TermEditor.Issue)?.message(l) ?? error.localizedDescription)
        }
    }
}

private struct TermCell: View {
    let entry: DictionaryEntry
    let language: InterfaceLanguage
    let showToggleEnabled: Bool
    let onEdit: () -> Void
    let onToggleEnabled: () -> Void
    let onRemove: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool

    private var primaryKind: TermSourceKind {
        if entry.hasSource(.manual) { return .manual }
        if entry.hasSource(.imported) { return .imported }
        return .auto
    }

    var body: some View {
        HStack(spacing: 2) {
            Button(action: onEdit) {
                HStack(spacing: 8) {
                    Image(systemName: primaryKind.symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(!entry.enabled ? HTTheme.muted.opacity(0.6) : (primaryKind == .auto ? HTTheme.accent : HTTheme.muted))
                    Text(entry.term)
                        .font(.system(size: 14))
                        .foregroundStyle(entry.enabled ? HTTheme.ink : HTTheme.muted)
                        .lineLimit(1)
                    if !entry.enabled {
                        Text(language.text("未启用", "Off"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(HTTheme.muted)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(HTTheme.rail, in: Capsule())
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .help(entry.enabled ? entry.term : language.text("\(entry.term)（未启用）", "\(entry.term) (Disabled)"))
            .accessibilityLabel(entry.term)
            .accessibilityValue(primaryKind.title(language))
            .accessibilityAction(named: language.text("删除", "Delete"), onRemove)

            if !entry.enabled && (hovered || focused) {
                Button(language.text("启用", "Enable"), action: onToggleEnabled)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(HTTheme.accent)
                    .padding(.horizontal, 4)
            }
            if hovered || focused {
                Button(action: onRemove) {
                    Image(systemName: "trash")
                        .frame(width: 23, height: 28)
                        .foregroundStyle(HTTheme.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(language.text("删除 \(entry.term)", "Delete \(entry.term)"))
            }
        }
        .padding(.horizontal, 11)
        .background(hovered ? HTTheme.rail : (entry.enabled ? HTTheme.paper : HTTheme.rail.opacity(0.45)),
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(focused ? HTTheme.accent : HTTheme.line)
                .allowsHitTesting(false)
        }
        .opacity(entry.enabled ? 1.0 : 0.72)
        .onHover { hovered = $0 }
        .contextMenu {
            Button(language.text("编辑", "Edit"), action: onEdit)
            if showToggleEnabled {
                Button(entry.enabled ? language.text("停用", "Disable") : language.text("启用", "Enable"),
                       action: onToggleEnabled)
            }
            Button(language.text("删除", "Delete"), role: .destructive, action: onRemove)
        }
    }
}

@MainActor private struct TermSheet: View {
    @ObservedObject var model: PreferencesModel
    let editingID: UUID?
    let onSaved: (String?) -> Void
    @State private var draft = ""
    @State private var issue: String?
    @State private var importing = false
    @State private var preview: DictionaryImport?
    @FocusState private var focused: Bool
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    private var currentEntry: DictionaryEntry? {
        guard let editingID else { return nil }
        return model.dictionaryEntries.first { $0.localID == editingID }
    }

    var body: some View {
        let capacity = DictionaryCapacity.current(
            count: model.dictionaryEntries.filter(\.enabled).count,
            totalCount: model.dictionaryEntries.count,
            settings: model.settings,
            cloudLimit: model.cloud.vocabularyLimit
        )
        VStack(alignment: .leading, spacing: 16) {
            if let preview {
                importPreview(preview)
            } else if editingID == nil, capacity.isFull, let notice = TermEditor.Issue.full.message(l) as String? {
                Text(l.text("添加到词典", "Add to dictionary")).font(.title2.bold())
                Text(notice).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(l.text("关闭", "Close")) { model.addingTerm = false }
                        .buttonStyle(HTButtonStyle(primary: true)).keyboardShortcut(.cancelAction)
                }
            } else {
                editor
            }
        }
        .padding(24)
        .frame(width: 430)
        .background(HTTheme.paper)
        .onAppear {
            draft = currentEntry?.term ?? ""
            focused = true
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.commaSeparatedText, .plainText],
                      onCompletion: importTerms)
    }

    private func dateText(_ date: Date?) -> String {
        date?.formatted(date: .numeric, time: .standard) ?? l.text("未知", "Unknown")
    }

    private func dateRow(_ label: String, _ date: Date?) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(dateText(date))
                .monospacedDigit().textSelection(.enabled)
        }
    }

    @ViewBuilder private var editor: some View {
        Text(editingID == nil ? l.text("添加到词典", "Add to dictionary") : l.text("编辑词条", "Edit word"))
            .font(.system(size: 21, weight: .semibold))
        TextField(l.text("输入新词", "Enter a word"), text: $draft)
            .font(.system(size: 15)).textFieldStyle(.plain)
            .focused($focused)
            .padding(11)
            .overlay {
                RoundedRectangle(cornerRadius: 9).strokeBorder(focused ? HTTheme.accent : HTTheme.line, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
            .onChange(of: draft) { issue = nil }
            .onSubmit(save)

        if let entry = currentEntry {
            let activeLimit = DictionaryCapacity.effectiveLimit(for: model.settings, cloudLimit: model.cloud.vocabularyLimit)
            let limitLabel = activeLimit.formatted(.number.locale(Locale(identifier: "en_US")))
            if !entry.enabled || model.dictionaryEntries.count > activeLimit {
                Toggle(l.text("启用此词条", "Enable this word"), isOn: Binding(
                    get: { entry.enabled },
                    set: { wantEnabled in
                        if wantEnabled && model.dictionaryEntries.filter(\.enabled).count >= activeLimit {
                            issue = l.text("已启用词条已达 \(limitLabel) 上限。", "\(limitLabel) terms are already active.")
                        } else if model.dictionary.setEnabled(entry.localID, wantEnabled) {
                            model.syncDictionaryFromStore()
                            issue = nil
                        } else if wantEnabled {
                            issue = l.text("已启用词条已达 \(limitLabel) 上限。", "\(limitLabel) terms are already active.")
                        }
                    }
                ))
                .font(.system(size: 13))
            }

            VStack(spacing: 6) {
                dateRow(l.text("创建时间", "Created"), entry.createdAt)
                dateRow(l.text("最后修改时间", "Last modified"), entry.updatedAt)
            }
            .font(.system(size: 12))
            .foregroundStyle(HTTheme.muted)

            if !entry.variants.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(l.text("其他写法", "Other spellings"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HTTheme.muted)
                    Text(entry.variants.joined(separator: "、"))
                        .font(.system(size: 12))
                        .foregroundStyle(HTTheme.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(l.text("来源", "Sources"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HTTheme.muted)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(entry.sources.enumerated()), id: \.offset) { _, source in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(model.cloud.deviceName(source.deviceID, l))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(HTTheme.ink)
                                    Spacer()
                                    Label(source.kind.title(l), systemImage: source.kind.symbol)
                                        .font(.system(size: 11))
                                        .foregroundStyle(HTTheme.muted)
                                }
                                Text(l.text("首次加入：\(dateText(source.firstAddedAt)) · 最近：\(dateText(source.lastAddedAt))",
                                            "First: \(dateText(source.firstAddedAt)) · Last: \(dateText(source.lastAddedAt))"))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(HTTheme.muted)
                            }
                            .padding(8)
                            .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxHeight: 130)
            }
        }

        if let issue { Text(issue).foregroundStyle(.red).font(.callout) }
        HStack {
            if editingID == nil {
                Button(l.text("导入 CSV", "Import CSV")) { importing = true }
                    .buttonStyle(.plain).foregroundStyle(HTTheme.accent)
            }
            Spacer()
            Button(l.text("取消", "Cancel")) { model.addingTerm = false }
                .buttonStyle(HTButtonStyle()).keyboardShortcut(.cancelAction)
            Button(editingID == nil ? l.text("添加", "Add") : l.text("保存", "Save"), action: save)
                .buttonStyle(HTButtonStyle(primary: true))
                .keyboardShortcut(.defaultAction)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @ViewBuilder private func importPreview(_ plan: DictionaryImport) -> some View {
        Text(l.text("导入 CSV", "Import CSV")).font(.system(size: 21, weight: .semibold))
        Text(l.text("按文件顺序导入可容纳的词条，现有词条保持不变。",
                    "Terms will be added in file order. Existing terms will be preserved."))
            .fixedSize(horizontal: false, vertical: true)
        VStack(spacing: 10) {
            LabeledContent(l.text("可添加", "Can add"), value: String(plan.additions.count))
            LabeledContent(l.text("重复", "Duplicates"), value: String(plan.duplicates))
            LabeledContent(l.text("无效", "Invalid"), value: String(plan.invalid))
            LabeledContent(l.text("超出容量", "Over the limit"), value: String(plan.overflow))
        }
        .monospacedDigit().padding(14)
        .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 10))
        if let issue { Text(issue).foregroundStyle(HTTheme.accent).fixedSize(horizontal: false, vertical: true) }
        HStack {
            Spacer()
            Button(l.text("取消", "Cancel")) { model.addingTerm = false }
                .buttonStyle(HTButtonStyle()).keyboardShortcut(.cancelAction)
            Button(l.text("导入 \(plan.additions.count) 条", "Import \(plan.additions.count)")) {
                commit(plan, allowPartial: true)
            }
            .buttonStyle(HTButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
            .disabled(plan.additions.isEmpty)
        }
    }

    private var activeLimit: Int {
        DictionaryCapacity.effectiveLimit(for: model.settings, cloudLimit: model.cloud.vocabularyLimit)
    }

    private func commit(_ plan: DictionaryImport, allowPartial: Bool = false) {
        guard plan.apply(to: model.dictionary, allowPartial: allowPartial) else {
            preview = DictionaryImport(plan.rows, store: model.dictionary, limit: activeLimit)
            issue = l.text("词典有变化，已更新预览，请重新确认。", "The dictionary changed. Please review the updated preview.")
            return
        }
        if !plan.additions.isEmpty { model.syncDictionaryFromStore() }
        onSaved(plan.summary(l))
    }

    private func save() {
        do {
            try TermEditor.save(draft, replacingID: editingID, in: model.dictionary, limit: activeLimit)
            model.syncDictionaryFromStore()
            onSaved(nil)
        } catch {
            issue = (error as? TermEditor.Issue)?.message(l) ?? error.localizedDescription
        }
    }

    private func importTerms(_ result: Result<URL, any Error>) {
        do {
            let imported = try DictionaryCSV.read(result.get())
            let plan = DictionaryImport(imported, store: model.dictionary, limit: activeLimit)
            issue = nil
            if plan.overflow > 0 { preview = plan }
            else { commit(plan) }
        } catch {
            if (error as NSError).code == NSUserCancelledError { return }
            switch error {
            case DictionaryCSV.ImportError.fileTooLarge:
                issue = l.text("请选择不超过 1 MiB 的 CSV 文件。", "Choose a CSV file up to 1 MiB.")
            case DictionaryCSV.ImportError.invalidEncoding:
                issue = l.text("请使用 UTF-8 或带字节顺序标记的 UTF-16 文件。", "Use UTF-8 or UTF-16 with a byte-order mark.")
            case DictionaryCSV.ImportError.malformedCSV:
                issue = l.text("CSV 中的引号格式有误。", "The CSV has a quoting error.")
            default:
                issue = l.text("无法读取所选文件。", "The selected file could not be read.")
            }
        }
    }
}

private struct DictionaryDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
