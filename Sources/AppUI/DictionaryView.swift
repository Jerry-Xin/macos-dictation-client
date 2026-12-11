import DictationContracts
import SwiftUI
import UniformTypeIdentifiers

public struct DictionaryView: View {
    @Binding private var terms: [String]
    @Binding private var learnsCorrections: Bool
    private let language: InterfaceLanguage
    @State private var draft = ""
    @State private var query = ""
    @State private var feedback: Feedback?
    @State private var importing = false
    @State private var exporting = false
    @State private var exportDocument: DictionaryDocument?

    public init(terms: Binding<[String]>, learnsCorrections: Binding<Bool>, language: InterfaceLanguage) {
        _terms = terms
        _learnsCorrections = learnsCorrections
        self.language = language
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(language.text(
                    "保存人名、产品名和专业术语，帮助听写识别这些词。",
                    "Save names, product names, and technical terms to improve recognition."
                ))
                .foregroundStyle(.secondary)
                Toggle(isOn: $learnsCorrections) {
                    Text(language.text("提交后学习手动纠正", "Learn corrections after submitting"))
                    Text(language.text(
                        "从刚写入的听写文字中识别你修改的词。入词典后会用于后续听写。",
                        "Learn words you correct in freshly dictated text. Added words are used in future dictation."
                    ))
                }
                editor
                toolbar
                termList
            }
            .frame(maxWidth: 760)
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: [.commaSeparatedText, .plainText],
            onCompletion: importTerms
        )
        .fileExporter(
            isPresented: $exporting,
            document: exportDocument,
            contentType: .commaSeparatedText,
            defaultFilename: "VoiceDraft Dictionary",
            onCompletion: finishExport
        )
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(language.text("添加词条", "Add a term"))
                .font(.headline)
            HStack(spacing: 10) {
                BorderedEntry(prompt: language.text("例如 PostgreSQL", "For example, PostgreSQL"), text: $draft)
                    .onSubmit(addTerm)
                Button(action: addTerm) {
                    Label(language.text("添加", "Add"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let feedback {
                Text(feedback.message)
                    .font(.footnote)
                    .foregroundStyle(feedback.isError ? Color.red : Color.secondary)
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            BorderedEntry(prompt: language.text("搜索词条", "Search terms"), text: $query, symbol: "magnifyingglass")
            Button {
                importing = true
            } label: {
                Label(language.text("导入 CSV", "Import CSV"), systemImage: "square.and.arrow.down")
            }
            Button {
                exportDocument = DictionaryDocument(data: DictionaryCSV.encode(terms))
                exporting = true
            } label: {
                Label(language.text("导出 CSV", "Export CSV"), systemImage: "square.and.arrow.up")
            }
            .disabled(terms.isEmpty)
        }
    }

    private var termList: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = terms.enumerated().filter { search.isEmpty || $0.element.localizedCaseInsensitiveContains(search) }

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.text("词条", "Terms")).font(.headline)
                Spacer()
                Text("\(matches.count) / \(DictionaryVocabulary.maxTerms)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(language.text(
                        "\(matches.count) 个结果，上限 \(DictionaryVocabulary.maxTerms)",
                        "\(matches.count) results, limit \(DictionaryVocabulary.maxTerms)"
                    ))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            if matches.isEmpty {
                Text(search.isEmpty
                     ? language.text("还没有词条。添加或导入词条后会显示在这里。", "Added or imported terms appear here.")
                     : language.text("没有匹配的词条。", "No matching terms."))
                    .foregroundStyle(.secondary)
                    .padding(16)
            } else {
                ForEach(matches, id: \.offset) { match in
                    HStack {
                        Text(match.element)
                            .lineLimit(2)
                        Spacer(minLength: 12)
                        Button(role: .destructive) {
                            if terms.indices.contains(match.offset), terms[match.offset] == match.element {
                                terms.remove(at: match.offset)
                                feedback = nil
                            }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help(language.text("删除词条", "Delete term"))
                        .accessibilityLabel(language.text("删除 \(match.element)", "Delete \(match.element)"))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    if match.offset != matches.last?.offset { Divider().padding(.leading, 16) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator) }
    }

    private func addTerm() {
        guard let term = DictionaryVocabulary.term(draft) else {
            feedback = .init(
                message: language.text("请输入 1 到 96 个字符的词条。", "Enter a term with 1 to 96 characters."),
                isError: true
            )
            return
        }
        let key = DictionaryVocabulary.matchKey(term)
        guard !terms.contains(where: { DictionaryVocabulary.term($0).map(DictionaryVocabulary.matchKey) == key }) else {
            feedback = .init(message: language.text("这个词条已存在。", "This term is already in your dictionary."), isError: true)
            return
        }
        guard terms.count < DictionaryVocabulary.maxTerms else {
            feedback = .init(
                message: language.text("词典已达 \(DictionaryVocabulary.maxTerms) 条上限。", "The dictionary is limited to \(DictionaryVocabulary.maxTerms) terms."),
                isError: true
            )
            return
        }
        terms.append(term)
        draft = ""
        query = ""
        feedback = nil
    }

    private func importTerms(_ result: Result<URL, any Error>) {
        do {
            let imported = try DictionaryCSV.read(result.get())
            var seen = Set(terms.compactMap(DictionaryVocabulary.term).map(DictionaryVocabulary.matchKey))
            var updated = terms
            for raw in imported {
                guard updated.count < DictionaryVocabulary.maxTerms else { break }
                guard let term = DictionaryVocabulary.term(raw), seen.insert(DictionaryVocabulary.matchKey(term)).inserted else { continue }
                updated.append(term)
            }
            let added = updated.count - terms.count
            if added > 0 {
                terms = updated
                query = ""
            }
            let skipped = imported.count - added
            let message = language.text(
                "已导入 \(added) 条，跳过 \(skipped) 条重复、无效或超出上限的词条。",
                "Imported \(added) terms. Skipped \(skipped) duplicate, invalid, or over-limit terms."
            )
            feedback = .init(message: message, isError: false)
        } catch {
            if (error as NSError).code == NSUserCancelledError { return }
            let message: String
            switch error {
            case DictionaryCSV.ImportError.fileTooLarge:
                message = language.text("请选择小于 1 MB 的 CSV 文件。", "Choose a CSV file under 1 MB.")
            case DictionaryCSV.ImportError.invalidEncoding:
                message = language.text("请使用 UTF-8 或带字节顺序标记的 UTF-16 文件。", "Use UTF-8 or UTF-16 with a byte-order mark.")
            case DictionaryCSV.ImportError.malformedCSV:
                message = language.text("CSV 中的引号格式有误。", "The CSV has a quoting error.")
            default:
                message = language.text("无法读取所选文件。", "The selected file could not be read.")
            }
            feedback = .init(message: message, isError: true)
        }
    }

    private func finishExport(_ result: Result<URL, any Error>) {
        exportDocument = nil
        switch result {
        case .success:
            feedback = .init(message: language.text("已导出词典。", "Dictionary exported."), isError: false)
        case .failure(let error):
            if (error as NSError).code == NSUserCancelledError { return }
            feedback = .init(message: language.text("无法保存词典文件。", "The dictionary file could not be saved."), isError: true)
        }
    }

    private struct Feedback {
        let message: String
        let isError: Bool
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
