import AppleProvider
import DictationContracts
import Foundation

/// Pure-Swift SentencePiece/BPE hotword tokenizer over `tokens.txt` for `sherpa-onnx` modified beam search.
public struct ZipformerHotwordCompiler: Sendable {
    public static let maxHotwords = 256
    public static let defaultBoostScore: Float = 3.5

    private let tokenIDs: [String: Int]

    public init(tokensText: String) {
        var map: [String: Int] = [:]
        map.reserveCapacity(5200)
        for line in tokensText.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count == 2, let id = Int(parts[1]) {
                map[String(parts[0])] = id
            }
        }
        self.tokenIDs = map
    }

    public init(tokensFileURL: URL) throws {
        let content = try String(contentsOf: tokensFileURL, encoding: .utf8)
        self.init(tokensText: content)
    }

    /// Encodes a single personal dictionary term into space-separated `tokens.txt` BPE pieces,
    /// returning `nil` if any character (such as a rare OOV kanji) cannot be represented by `tokens.txt`.
    public func encodeTerm(_ rawTerm: String) -> [String]? {
        guard let clean = DictionaryVocabulary.term(rawTerm), clean.count <= 48 else { return nil }
        var segments: [String] = []
        var asciiBuffer = ""

        for ch in clean {
            if Self.isCJKOrDigit(ch) {
                if !asciiBuffer.isEmpty {
                    segments.append(asciiBuffer)
                    asciiBuffer.removeAll(keepingCapacity: true)
                }
                segments.append(String(ch))
            } else if ch.isWhitespace || ch == "-" || ch == "_" || ch == "/" {
                if !asciiBuffer.isEmpty {
                    segments.append(asciiBuffer)
                    asciiBuffer.removeAll(keepingCapacity: true)
                }
            } else {
                asciiBuffer.append(ch)
            }
        }
        if !asciiBuffer.isEmpty {
            segments.append(asciiBuffer)
        }
        guard !segments.isEmpty else { return nil }

        var pieces: [String] = []
        for segment in segments {
            guard let subPieces = tokenizeWordSegment(segment) else { return nil }
            pieces.append(contentsOf: subPieces)
        }
        return pieces.isEmpty ? nil : pieces
    }

    /// Compiles up to `maxHotwords` recent valid dictionary terms into `sherpa-onnx` `hotwords_file` lines.
    public func compileHotwordsFileContent(
        vocabulary: [String],
        score: Float = ZipformerHotwordCompiler.defaultBoostScore
    ) -> (content: String, compiledCount: Int) {
        var seen = Set<String>()
        var lines: [String] = []
        let scoreStr = String(format: "%.1f", score)

        for raw in vocabulary.reversed() {
            guard let term = DictionaryVocabulary.term(raw),
                  term.count <= 48 else { continue }
            let key = DictionaryVocabulary.matchKey(term)
            guard !seen.contains(key),
                  let pieces = encodeTerm(term) else { continue }
            seen.insert(key)
            lines.append("\(pieces.joined(separator: " ")) :\(scoreStr)")
            if lines.count == Self.maxHotwords { break }
        }
        lines.reverse()
        return (lines.joined(separator: "\n"), lines.count)
    }

    private func tokenizeWordSegment(_ word: String) -> [String]? {
        if let exact = dpTokenize(word) {
            return exact
        }
        let lower = word.lowercased()
        if lower != word, let folded = dpTokenize(lower) {
            return folded
        }
        return nil
    }

    private func dpTokenize(_ word: String) -> [String]? {
        // SentencePiece prefixes every word/CJK token in X-ASR tokens.txt with "▁" (U+2581).
        // Dynamic programming minimizes (pieceCount * 100_000 + tokenID), preferring fewer and higher-rank pieces.
        let chars = Array("\u{2581}" + word)
        let n = chars.count
        var bestCost = Array(repeating: Int.max, count: n + 1)
        var bestPrev = Array(repeating: -1, count: n + 1)
        var bestPiece = Array(repeating: "", count: n + 1)
        bestCost[0] = 0

        for i in 0..<n where bestCost[i] < Int.max {
            let maxLen = min(16, n - i)
            for len in 1...maxLen {
                let candidate = String(chars[i..<(i + len)])
                if let id = tokenIDs[candidate] {
                    let cost = bestCost[i] + 100_000 + id
                    if cost < bestCost[i + len] {
                        bestCost[i + len] = cost
                        bestPrev[i + len] = i
                        bestPiece[i + len] = candidate
                    }
                }
            }
        }
        guard bestCost[n] < Int.max else { return nil }
        var out: [String] = []
        var cur = n
        while cur > 0 {
            out.append(bestPiece[cur])
            cur = bestPrev[cur]
        }
        return out.reversed()
    }

    private static func isCJKOrDigit(_ ch: Character) -> Bool {
        if ch.isASCII && ch.isNumber { return true }
        return ch.unicodeScalars.allSatisfy { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
    }
}

/// Deterministic zero-RAM post-processor tailored for bilingual Zipformer transcripts:
/// 1. Normalizes extra BPE spaces after CJK punctuation and merges BPE-spaced uppercase acronyms (`C E O` -> `CEO`, `I O S` -> `iOS`).
/// 2. Applies toneless Pinyin homophone replacement for personal dictionary Chinese names/terms (rescuing tone-sandhi
///    3+ char names like `招熙琳` and OOV-character names like `忻役` without corrupting everyday words).
/// 3. Applies English phonetic/casing/compound normalization (`Hi Type` -> `HeyType`) and `.dictate` filler cleanup.
public enum ZipformerPolish {
    private static let spacedAcronymRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(?:[A-Z]\s+){1,5}[A-Z](?![A-Za-z0-9])"#
    )
    private static let cjkPunctTrailingSpaceRegex = try! NSRegularExpression(
        pattern: #"([，。！？、；：])\s+"#
    )
    private static let commonAmbiguousTwoCharWords: Set<String> = [
        "会话", "受阻", "心意", "新意", "意义", "意思", "事情", "时间", "大家", "现在", "可以", "测试",
    ]
    private static let personContextPrefixCues: [String] = [
        "我叫", "我是", "名字叫", "名叫", "认识", "问一下", "问下", "找一下", "找", "联系", "叫",
    ]
    private static let personContextSuffixCues: [String] = [
        "是谁", "又是哪个", "是哪个", "女士", "先生", "同学", "老师", "总裁", "经理",
    ]

    public static func apply(
        _ rawTranscript: String,
        mode: DictationMode,
        vocabulary: [String],
        writingVariant: String? = nil
    ) -> AppleOfflinePolish.Output {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .init(text: "", changed: false) }

        var working = normalizeBPESpacingAndAcronyms(trimmed)
        working = applyChinesePinyinDictionary(working, vocabulary: vocabulary)
        working = applyEnglishPhoneticAliases(working, vocabulary: vocabulary)

        let applePass = AppleOfflinePolish.apply(
            working,
            mode: mode,
            vocabulary: vocabulary,
            writingVariant: writingVariant
        )
        let finalText = applePass.text
        return .init(text: finalText, changed: finalText != trimmed)
    }

    private static func normalizeBPESpacingAndAcronyms(_ input: String) -> String {
        var text = cjkPunctTrailingSpaceRegex.stringByReplacingMatches(
            in: input,
            options: [],
            range: NSRange(input.startIndex..<input.endIndex, in: input),
            withTemplate: "$1"
        )

        let matches = spacedAcronymRegex.matches(
            in: text,
            options: [],
            range: NSRange(text.startIndex..<text.endIndex, in: text)
        )
        for match in matches.reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let collapsed = text[range].replacingOccurrences(of: " ", with: "")
            let canonical: String
            switch collapsed.uppercased() {
            case "IOS": canonical = "iOS"
            case "MACOS": canonical = "macOS"
            default: canonical = collapsed
            }
            text.replaceSubrange(range, with: canonical)
        }
        return text
    }

    private static func applyChinesePinyinDictionary(_ input: String, vocabulary: [String]) -> String {
        guard !input.isEmpty, !vocabulary.isEmpty else { return input }
        var seen = Set<String>()
        var pinyinToTerm: [Int: [String: String]] = [:]

        for raw in vocabulary.reversed() {
            guard let term = DictionaryVocabulary.term(raw),
                  (2...6).contains(term.count),
                  term.allSatisfy(isHanCharacter),
                  seen.insert(term).inserted else { continue }
            if term.count == 2 && commonAmbiguousTwoCharWords.contains(term) {
                continue
            }
            let key = tonelessPinyin(term)
            guard !key.isEmpty else { continue }
            if pinyinToTerm[term.count]?[key] == nil {
                pinyinToTerm[term.count, default: [:]][key] = term
            }
        }
        guard !pinyinToTerm.isEmpty else { return input }

        let lengths = pinyinToTerm.keys.sorted(by: >)
        let chars = Array(input)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var index = 0

        while index < chars.count {
            var replaced = false
            for length in lengths where index + length <= chars.count {
                let slice = chars[index..<(index + length)]
                guard slice.allSatisfy(isHanCharacter) else { continue }
                let surface = String(slice)
                let key = tonelessPinyin(surface)
                guard let target = pinyinToTerm[length]?[key], target != surface else { continue }

                if length == 2 && commonAmbiguousTwoCharWords.contains(surface) {
                    let prefixWindow = String(chars[max(0, index - 4)..<index])
                    let suffixWindow = String(chars[(index + length)..<min(chars.count, index + length + 4)])
                    let hasNameContext = personContextPrefixCues.contains(where: { prefixWindow.hasSuffix($0) })
                        || personContextSuffixCues.contains(where: { suffixWindow.hasPrefix($0) })
                    if !hasNameContext { continue }
                }

                out.append(contentsOf: target)
                index += length
                replaced = true
                break
            }
            if !replaced {
                out.append(chars[index])
                index += 1
            }
        }
        return String(out)
    }

    private static func applyEnglishPhoneticAliases(_ input: String, vocabulary: [String]) -> String {
        var text = input
        if vocabulary.contains(where: { DictionaryVocabulary.matchKey($0) == "heytype" }) {
            text = text.replacingOccurrences(
                of: #"(?i)(?<![A-Za-z0-9])(?:hey|hi)\s*type(?![A-Za-z0-9])"#,
                with: "HeyType",
                options: .regularExpression
            )
        }
        return text
    }

    public static func tonelessPinyin(_ text: String) -> String {
        let latin = text.applyingTransform(.toLatin, reverse: false) ?? text
        let stripped = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
        return stripped.lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "'" })
            .joined(separator: " ")
    }

    private static func isHanCharacter(_ ch: Character) -> Bool {
        ch.unicodeScalars.allSatisfy { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
    }
}
