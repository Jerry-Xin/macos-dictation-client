import DictationContracts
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

/// Mutate a settings snapshot, then publish it once so spellings and sources stay consistent.
enum TermEditor {
    enum Issue: Error {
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
}

@MainActor struct DictionaryView: View {
    @ObservedObject var model: PreferencesModel
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }
    private var terms: [String] { model.settings.vocabulary }
    @State private var query = ""
    @State private var filter: WordFilter = .all
    @State private var editing: String?
    @State private var feedback: Feedback?
    @State private var exporting = false
    @State private var exportDocument: DictionaryDocument?

    static func columnCount(width: CGFloat) -> Int {
        width >= 740 ? 4 : width >= 520 ? 3 : 2
    }

    var body: some View {
        let matches = filter.terms(model.settings, query: query)
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Text(l.text("词典", "Dictionary"))
                    .font(.system(size: 30, weight: .bold)).accessibilityAddTraits(.isHeader)
                HStack(spacing: 5) {
                    Text(verbatim: capacity.counter)
                        .monospacedDigit()
                    Image(systemName: "info.circle").accessibilityHidden(true)
                }
                .font(.system(size: 13)).foregroundStyle(HTTheme.muted)
                .help(capacity.explanation(l))
                .accessibilityElement(children: .combine)
                .accessibilityHint(capacity.explanation(l))
                Spacer()
                Button { editing = nil; model.addingTerm = true } label: {
                    Label(l.text("新词", "New word"), systemImage: "plus")
                }
                .buttonStyle(HTButtonStyle(primary: true))
                .keyboardShortcut("n", modifiers: .command)
                .disabled(capacity.isFull)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(l.text("Google 逐字转写最多参考最近添加的 \(DictionaryCapacity.transcribe) 个词条。",
                            "Google verbatim transcription uses up to the \(DictionaryCapacity.transcribe) most recently added terms."))
                if let notice = capacity.notice(l) {
                    Text(notice).foregroundStyle(HTTheme.accent)
                }
            }
            .font(.system(size: 12)).foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
            toolbar
            if matches.isEmpty {
                ContentUnavailableView(
                    terms.isEmpty ? l.text("还没有词条", "No words yet") : l.text("没有匹配的词条", "No matches"),
                    systemImage: terms.isEmpty ? "book.closed" : "magnifyingglass",
                    description: Text(terms.isEmpty
                        ? l.text("点击「新词」添加常用人名和术语，或导入 CSV。", "Use New word to add names and terms or import a CSV file.")
                        : l.text("试试其他搜索词或筛选条件。", "Try another search or filter."))
                )
            } else {
                GeometryReader { geometry in
                    let columns = Self.columnCount(width: geometry.size.width)
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 9), count: columns), spacing: 10) {
                            ForEach(matches, id: \.self) { term in
                                TermCell(term: term, language: l, source: model.settings.termSources[term],
                                         onEdit: { editing = term; model.addingTerm = true },
                                         onRemove: { remove(term) })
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
        .sheet(isPresented: $model.addingTerm, onDismiss: { editing = nil }) {
            TermSheet(model: model, original: editing) { imported in
                if editing == nil { query = ""; filter = .all }
                feedback = imported.map { Feedback(message: $0) }
                model.addingTerm = false
            }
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
    }

    private var capacity: DictionaryCapacity { DictionaryCapacity(count: terms.count) }

    private var toolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 0) {
                ForEach(WordFilter.allCases, id: \.self) { item in
                    Button { filter = item } label: {
                        HStack(spacing: 4) {
                            if let symbol = item.symbol {
                                Image(systemName: symbol)
                                    .foregroundStyle(item == .auto ? HTTheme.accent : HTTheme.muted)
                            }
                            Text(item.title(l))
                        }
                        .font(.system(size: 13, weight: filter == item ? .medium : .regular))
                        .foregroundStyle(filter == item ? HTTheme.ink : HTTheme.muted)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(HTTheme.paper.opacity(filter == item ? 1 : 0), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(filter == item ? .isSelected : [])
                }
            }
            .fixedSize()
            .padding(3)
            .background(HTTheme.rail, in: Capsule())
            Spacer(minLength: 0)
            BorderedEntry(prompt: l.text("搜索词条", "Search words"), text: $query, symbol: "magnifyingglass")
                .frame(maxWidth: 180)
            Menu {
                Button(l.text("导出 CSV", "Export CSV")) {
                    exportDocument = DictionaryDocument(data: DictionaryCSV.encode(terms))
                    exporting = true
                }
                .disabled(terms.isEmpty)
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

    private struct Feedback {
        let id = UUID()
        let message: String
        var removal: TermEditor.Removal?
    }

    private func remove(_ term: String) {
        var settings = model.settings
        guard let removal = TermEditor.remove(term, in: &settings) else { return }
        model.settings = settings
        feedback = Feedback(message: l.text("已删除“\(term)”", "Removed “\(term)”"), removal: removal)
    }

    private func restore(_ removal: TermEditor.Removal) {
        var settings = model.settings
        do {
            try removal.restore(&settings)
            model.settings = settings
            feedback = nil
        } catch {
            feedback = Feedback(message: (error as? TermEditor.Issue)?.message(l) ?? error.localizedDescription)
        }
    }
}

private struct TermCell: View {
    let term: String
    let language: InterfaceLanguage
    let source: String?
    let onEdit: () -> Void
    let onRemove: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        let origin = source.flatMap(WordFilter.init(rawValue:))
        HStack(spacing: 2) {
            Button(action: onEdit) {
                HStack(spacing: 8) {
                    if let symbol = origin?.symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 12))
                            .foregroundStyle(origin == .auto ? HTTheme.accent : HTTheme.muted)
                    }
                    Text(term).font(.system(size: 14)).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(height: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .help(term)
            .accessibilityLabel(term)
            .accessibilityValue(origin?.title(language) ?? "")
            .accessibilityAction(named: language.text("删除", "Delete"), onRemove)
            if hovered || focused {
                Button(action: onRemove) {
                    Image(systemName: "trash")
                        .frame(width: 23, height: 28)
                        .foregroundStyle(HTTheme.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(language.text("删除 \(term)", "Delete \(term)"))
            }
        }
        .padding(.horizontal, 11)
        .background(hovered ? HTTheme.rail : HTTheme.paper, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(focused ? HTTheme.accent : HTTheme.line)
                .allowsHitTesting(false)
        }
        .onHover { hovered = $0 }
        .contextMenu {
            Button(language.text("编辑", "Edit"), action: onEdit)
            Button(language.text("删除", "Delete"), role: .destructive, action: onRemove)
        }
    }
}

@MainActor private struct TermSheet: View {
    @ObservedObject var model: PreferencesModel
    let original: String?
    let onSaved: (String?) -> Void
    @State private var draft = ""
    @State private var issue: String?
    @State private var importing = false
    @State private var preview: DictionaryImport?
    @FocusState private var focused: Bool
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let preview {
                importPreview(preview)
            } else if original == nil, let notice = DictionaryCapacity(count: model.settings.vocabulary.count).notice(l) {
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
        .frame(width: 405)
        .background(HTTheme.paper)
        .onAppear { draft = original ?? ""; focused = true }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.commaSeparatedText, .plainText],
                      onCompletion: importTerms)
    }

    private func dateRow(_ label: String, _ date: Date?) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(date?.formatted(date: .numeric, time: .standard) ?? l.text("未知", "Unknown"))
                .monospacedDigit().textSelection(.enabled)
        }
    }

    @ViewBuilder private var editor: some View {
        Text(original == nil ? l.text("添加到词典", "Add to dictionary") : l.text("编辑词条", "Edit word"))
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
        if let original {
            let dates = model.settings.termTimestamps[original]
            VStack(spacing: 6) {
                dateRow(l.text("创建时间", "Created"), dates?.createdAt)
                dateRow(l.text("最后修改时间", "Last modified"), dates?.updatedAt)
            }
            .font(.system(size: 12))
            .foregroundStyle(HTTheme.muted)
        }
        if let issue { Text(issue).foregroundStyle(.red) }
        HStack {
            if original == nil {
                Button(l.text("导入 CSV", "Import CSV")) { importing = true }
                    .buttonStyle(.plain).foregroundStyle(HTTheme.accent)
            }
            Spacer()
            Button(l.text("取消", "Cancel")) { model.addingTerm = false }
                .buttonStyle(HTButtonStyle()).keyboardShortcut(.cancelAction)
            Button(original == nil ? l.text("添加", "Add") : l.text("保存", "Save"), action: save)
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

    private func commit(_ plan: DictionaryImport, allowPartial: Bool = false) {
        var settings = model.settings
        guard plan.apply(to: &settings, allowPartial: allowPartial) else {
            preview = DictionaryImport(plan.rows, current: settings.vocabulary)
            issue = l.text("词典有变化，已更新预览，请重新确认。", "The dictionary changed. Please review the updated preview.")
            return
        }
        if !plan.additions.isEmpty { model.settings = settings }
        onSaved(plan.summary(l))
    }

    private func save() {
        var settings = model.settings
        do {
            try TermEditor.save(draft, replacing: original, in: &settings)
            model.settings = settings
            onSaved(nil)
        } catch {
            issue = (error as? TermEditor.Issue)?.message(l) ?? error.localizedDescription
        }
    }

    private func importTerms(_ result: Result<URL, any Error>) {
        do {
            let imported = try DictionaryCSV.read(result.get())
            let plan = DictionaryImport(imported, current: model.settings.vocabulary)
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
