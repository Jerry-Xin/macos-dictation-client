import Foundation

enum DictionaryCSV {
    private static let maximumBytes = 1_048_576
    private static let literalColumn = "voice_draft_literal"
    private static let wordHeaders: Set<String> = [
        "word", "words", "term", "terms", "phrase", "phrases", "vocabulary",
        "词语", "词条", "术语", "词汇", "单词", "詞條", "詞彙"
    ]

    enum ImportError: Error {
        case fileTooLarge, invalidEncoding, malformedCSV
    }

    static func read(_ url: URL) throws -> [String] {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try decode(file.read(upToCount: maximumBytes + 1) ?? Data())
    }

    static func decode(_ data: Data) throws -> [String] {
        guard data.count <= maximumBytes else { throw ImportError.fileTooLarge }
        let text: String?
        if data.starts(with: [0xFF, 0xFE]) {
            text = String(data: Data(data.dropFirst(2)), encoding: .utf16LittleEndian)
        } else if data.starts(with: [0xFE, 0xFF]) {
            text = String(data: Data(data.dropFirst(2)), encoding: .utf16BigEndian)
        } else {
            text = String(data: data, encoding: .utf8)
        }
        guard var text else { throw ImportError.invalidEncoding }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        let rows = try parse(text)
        guard let first = rows.first else { return [] }
        let headers = first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let wordHeader = headers.firstIndex(where: wordHeaders.contains)
        let literalIndex = wordHeader == nil ? nil : headers.firstIndex(of: literalColumn)
        let wordIndex = wordHeader ?? 0

        return rows.dropFirst(wordHeader == nil ? 0 : 1).map { row in
            // Count missing values as invalid rows in the import summary.
            guard row.indices.contains(wordIndex) else { return "" }
            let word = row[wordIndex]
            if let literalIndex, row.indices.contains(literalIndex),
               row[literalIndex] == "1", word.first == "'" {
                return String(word.dropFirst())
            }
            return word
        }
    }

    static func encode(_ terms: [String]) -> Data {
        var csv = "\u{FEFF}word,\(literalColumn)\r\n"
        for term in terms {
            let first = term.trimmingCharacters(in: .whitespacesAndNewlines).first
            let needsLiteral = first.map { "=+-@＝＋－＠".contains($0) } ?? false
            let word = needsLiteral ? "'" + term : term
            let quoted = word.replacingOccurrences(of: "\"", with: "\"\"")
            csv += "\"\(quoted)\",\(needsLiteral ? "1" : "")\r\n"
        }
        return Data(csv.utf8)
    }

    private enum FieldState {
        case start, unquoted, quoted, closingQuote
    }

    private static func parse(_ text: String) throws -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var state = FieldState.start
        var skipLF = false

        func finishField() {
            row.append(field)
            field = ""
            state = .start
        }

        func finishRow() {
            finishField()
            // Ignore leading empty lines so header detection still works.
            if !rows.isEmpty || row.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                rows.append(row)
            }
            row.removeAll(keepingCapacity: true)
        }

        for scalar in text.unicodeScalars {
            if skipLF {
                skipLF = false
                if scalar == "\n" { continue }
            }
            if state == .quoted {
                if scalar == "\"" { state = .closingQuote }
                else { field.unicodeScalars.append(scalar) }
                continue
            }
            switch scalar {
            case ",":
                finishField()
            case "\r", "\n":
                finishRow()
                skipLF = scalar == "\r"
            case "\"":
                switch state {
                case .start:
                    state = .quoted
                case .closingQuote:
                    field.append("\"")
                    state = .quoted
                case .unquoted, .quoted:
                    throw ImportError.malformedCSV
                }
            default:
                if state == .closingQuote { throw ImportError.malformedCSV }
                field.unicodeScalars.append(scalar)
                state = .unquoted
            }
        }
        guard state != .quoted else { throw ImportError.malformedCSV }
        if state != .start || !row.isEmpty { finishRow() }
        return rows
    }
}
