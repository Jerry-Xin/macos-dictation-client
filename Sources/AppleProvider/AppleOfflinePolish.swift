import DictationContracts
import Foundation

/// Zero-RAM, deterministic local post-processor for Apple on-device speech transcripts.
/// Handles spoken filler cleanup in `.dictate` mode, personal dictionary canonical casing/compound
/// normalization (e.g. `"hey type"` -> `"HeyType"`), and Simplified/Traditional `writingVariant`.
public enum AppleOfflinePolish {
    public struct Output: Equatable, Sendable {
        public let text: String
        public let changed: Bool

        public init(text: String, changed: Bool) {
            self.text = text
            self.changed = changed
        }
    }

    private static let leadingChineseFiller = try! NSRegularExpression(
        pattern: #"^(?:(?:嗯+|呃+|啊+|噢+|哦+|诶+|唉+)[，、,.\s]+)+"#
    )
    private static let clauseChineseFiller = try! NSRegularExpression(
        pattern: #"([。！？；.!?\n]\s*)(?:(?:嗯+|呃+|啊+|噢+|哦+|诶+)[，、,\s]+)+"#
    )
    private static let leadingConnectorFiller = try! NSRegularExpression(
        pattern: #"^(?:那个[，、,\s]+|就是说[，、,\s]+)+"#
    )
    private static let stutteredChineseWords = try! NSRegularExpression(
        pattern: #"(?<=^|[，。！？、\s])(那个|就是|然后|这个)[，、\s]*\1(?=[，、\s]|[\p{Han}])"#
    )
    private static let englishFiller = try! NSRegularExpression(
        pattern: #"(?i)(?:^|(?<=[\s,.;:!?]))(?:uh+|um+|erm+|hmm+)(?:[,\s]+|(?=$))"#
    )
    private static let duplicatePunctuation = try! NSRegularExpression(
        pattern: #"([，、,])[，、,\s]+|([。！？；])[，、]+|[，、]+([。！？；])"#
    )

    public static func apply(
        _ raw: String,
        mode: DictationMode,
        vocabulary: [String] = [],
        writingVariant: String? = nil
    ) -> Output {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Output(text: "", changed: false) }

        var working = trimmed
        if mode == .dictate {
            working = stripFillers(working)
            working = applyVocabulary(working, terms: vocabulary)
            working = collapsePunctuation(working)
        } else if mode == .verbatim {
            // Verbatim preserves fillers and spoken phrasing, but still normalizes exact dictionary casing.
            working = applyVocabulary(working, terms: vocabulary)
        }

        working = applyWritingVariant(working, variant: writingVariant)
        working = working.trimmingCharacters(in: .whitespacesAndNewlines)
        if working.isEmpty { working = trimmed }
        return Output(text: working, changed: working != trimmed)
    }

    private static func stripFillers(_ input: String) -> String {
        var text = input

        let afterLeading = replace(leadingChineseFiller, in: text, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !afterLeading.isEmpty { text = afterLeading }

        let afterConnector = replace(leadingConnectorFiller, in: text, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if afterConnector.count >= 2 { text = afterConnector }

        text = replace(clauseChineseFiller, in: text, with: "$1")
        text = replace(stutteredChineseWords, in: text, with: "$1")

        let afterEnglish = replace(englishFiller, in: text, with: "")
            .replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !afterEnglish.isEmpty { text = afterEnglish }

        return text
    }

    private static func collapsePunctuation(_ input: String) -> String {
        var text = input
        // Collapse `,，` / `，，` -> `，` and `，。` -> `。` while leaving `...` intact.
        text = text.replacingOccurrences(of: #"([，、])[，、]+"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"[，、]+([。！？；])"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"([。！？；])[，、]+"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"。。+"#, with: "。", options: .regularExpression)
        return text
    }

    /// Replaces case-insensitive and CamelCase-split occurrences of personal dictionary terms with
    /// the user's canonical spelling (e.g. `"heytype"` or `"hey type"` -> `"HeyType"`).
    public static func applyVocabulary(_ input: String, terms: [String]) -> String {
        guard !input.isEmpty, !terms.isEmpty else { return input }
        var seen = Set<String>()
        var valid: [String] = []
        for raw in terms.reversed() {
            guard let clean = DictionaryVocabulary.term(raw),
                  clean.contains(where: { $0.isASCII && $0.isLetter }),
                  seen.insert(DictionaryVocabulary.matchKey(clean)).inserted else { continue }
            valid.append(clean)
        }
        // Match longer multi-word terms before shorter sub-terms.
        valid.sort { $0.count > $1.count }

        var text = input
        for term in valid.prefix(256) {
            for pattern in matchingPatterns(for: term) {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
                let escaped = NSRegularExpression.escapedTemplate(for: term)
                text = replace(regex, in: text, with: escaped)
            }
        }
        return text
    }

    private static func matchingPatterns(for term: String) -> [String] {
        let startsASCIIWord = term.first.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
        let endsASCIIWord = term.last.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
        let left = startsASCIIWord ? #"(?<![A-Za-z0-9\-])(?<![A-Za-z0-9]\.)"# : ""
        let right = endsASCIIWord ? #"(?![A-Za-z0-9\-]|\.[A-Za-z0-9])"# : ""

        var patterns = [left + NSRegularExpression.escapedPattern(for: term) + right]

        // Single-token CamelCase/PascalCase terms (e.g. HeyType, GitHub, OpenAI, macOS) are frequently
        // split by on-device ASR into space-separated words ("hey type", "git hub", "open ai").
        if !term.contains(" "), let split = camelParts(term), split.count >= 2, split.count <= 4 {
            let joined = split.map(NSRegularExpression.escapedPattern(for:)).joined(separator: #"[\s\-]+"#)
            patterns.append(left + joined + right)
        }

        // Hyphenated dictionary terms (e.g. "cc-sandbox", "mininglamp-oss") are transcribed by ASR as space-separated tokens.
        if term.contains("-") {
            let parts = term.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
            if parts.count >= 2, parts.count <= 5 {
                let joined = parts.map(NSRegularExpression.escapedPattern(for:)).joined(separator: #"[\s\-]+"#)
                patterns.append(left + joined + right)
            }
        }

        // Dotted filenames/domains (e.g. "claude.md", "codex.mlamp.cn") spoken as "点" or "dot".
        if term.contains("."), let dotPattern = spokenDotPattern(for: term) {
            patterns.append(left + dotPattern + right)
        }
        return patterns
    }

    private static func spokenDotPattern(for term: String) -> String? {
        let parts = term.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts.count <= 5,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) }),
              parts.dropLast().enumerated().allSatisfy({ idx, seg in
                  (seg.last?.isLetter == true) && (parts[idx + 1].first?.isLetter == true)
              })
        else {
            return nil
        }
        return parts.map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: #"(?:\.|\s*(?:点|dot)\s*)"#)
    }

    private static func camelParts(_ term: String) -> [String]? {
        guard term.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
            return nil
        }
        let chars = Array(term)
        guard chars.count >= 3 else { return nil }
        var parts: [String] = []
        var current = String(chars[0])
        for i in 1..<chars.count {
            let prev = chars[i - 1], cur = chars[i]
            let nextLower = (i + 1 < chars.count) && chars[i + 1].isLowercase
            let boundary = (prev.isLowercase && cur.isUppercase)
                || (prev.isUppercase && cur.isUppercase && nextLower && current.count >= 2)
                || (prev.isLetter && cur.isNumber)
            if boundary {
                parts.append(current)
                current = String(cur)
            } else {
                current.append(cur)
            }
        }
        parts.append(current)
        return parts.count >= 2 && parts.allSatisfy({ $0.count >= 2 || $0.allSatisfy(\.isUppercase) || $0.allSatisfy(\.isNumber) })
            ? parts : nil
    }

    private static func applyWritingVariant(_ input: String, variant: String?) -> String {
        guard let tag = variant?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !tag.isEmpty else { return input }
        if tag.contains("hant") || tag == "zh-tw" || tag == "zh-hk" {
            return input.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? input
        }
        if tag.contains("hans") || tag == "zh-cn" || tag == "zh-sg" {
            return input.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? input
        }
        return input
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
