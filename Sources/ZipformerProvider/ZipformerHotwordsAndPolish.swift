import AppleProvider
import DictationContracts
import Foundation

/// Pure-Swift SentencePiece/BPE hotword tokenizer over `tokens.txt` for `sherpa-onnx` modified beam search.
public struct ZipformerHotwordCompiler: Sendable {
    public static let maxHotwords = 256
    public static let defaultBoostScore: Float = 4.0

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

    /// Compiles up to `maxHotwords` recent valid dictionary terms (plus lowercase/mixed-case BPE variants
    /// for capitalized English terms so beam search matches regardless of BPE subword casing) into `hotwords_file` lines.
    public func compileHotwordsFileContent(
        vocabulary: [String],
        score: Float = ZipformerHotwordCompiler.defaultBoostScore
    ) -> (content: String, compiledCount: Int) {
        var seenTerms = Set<String>()
        var seenPieceLines = Set<String>()
        var primaryEntries: [(term: String, line: String)] = []
        let scoreStr = String(format: "%.1f", score)

        for raw in vocabulary.reversed() {
            guard let term = DictionaryVocabulary.term(raw),
                  term.count <= 48 else { continue }
            let key = DictionaryVocabulary.matchKey(term)
            guard !seenTerms.contains(key),
                  let pieces = encodeTerm(term) else { continue }
            seenTerms.insert(key)
            let joined = pieces.joined(separator: " ")
            if seenPieceLines.insert(joined).inserted {
                primaryEntries.append((term, "\(joined) :\(scoreStr)"))
            }
            if primaryEntries.count == Self.maxHotwords { break }
        }
        primaryEntries.reverse()

        var lines = primaryEntries.map(\.line)
        // Add lowercase & sentence-initial BPE subword paths for capitalized English terms when budget allows.
        for (term, _) in primaryEntries {
            guard lines.count < Self.maxHotwords else { break }
            guard term.contains(where: { $0.isASCII && $0.isUppercase }) else { continue }
            for variant in Self.englishCaseVariants(for: term) {
                guard lines.count < Self.maxHotwords else { break }
                guard let varPieces = encodeTerm(variant) else { continue }
                let joined = varPieces.joined(separator: " ")
                if seenPieceLines.insert(joined).inserted {
                    lines.append("\(joined) :\(scoreStr)")
                }
            }
        }
        return (lines.joined(separator: "\n"), primaryEntries.count)
    }

    private static func englishCaseVariants(for term: String) -> [String] {
        var variants: [String] = []
        let lower = term.lowercased()
        if lower != term {
            variants.append(lower)
        }
        let words = term.split(separator: " ", omittingEmptySubsequences: true)
        if words.count >= 2 {
            let firstKeptRestLower = ([String(words[0])] + words.dropFirst().map { $0.lowercased() })
                .joined(separator: " ")
            if firstKeptRestLower != term && firstKeptRestLower != lower {
                variants.append(firstKeptRestLower)
            }
        }
        return variants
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
        working = applyEnglishPhoneticDictionary(working, vocabulary: vocabulary)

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

    // MARK: - English Phonetic Skeleton & Near-Homophone Dictionary Matching

    private static let englishWordTokenRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z0-9]+(?:\.[A-Za-z0-9]+)*"#
    )

    /// Common everyday English single words that must NOT be overwritten when appearing alone,
    /// while still participating freely in 2+ word phrases, dotted filenames, or compound joins
    /// (e.g. `"Cloud Code"` -> `"Claude Code"`, `"cloud 点 md"` -> `"claude.md"`, `"Open Cloud"` -> `"Openclaw"`,
    /// while `"HeyType Cloud"` stays `"HeyType Cloud"`).
    private static let protectedStandaloneEnglishWords: Set<String> = [
        "cloud", "queen", "quinn", "code", "open", "type", "less", "auto", "ok", "okay",
        "oct", "new", "one", "two", "for", "and", "the", "use", "app", "pro", "air", "max",
        "mini", "plus", "git", "doc", "web", "net", "api", "key", "box", "log", "tag", "map",
        "set", "run", "try", "can", "may", "now", "out", "all", "see", "saw", "raw", "low",
        "flow", "claw", "play", "plan", "ploy", "skill", "vibe", "line", "time", "file", "mode",
    ]

    private struct EnglishDictPhrase {
        let canonical: String
        let words: [String]
    }

    private struct DottedEnglishTerm {
        let canonical: String
        let parts: [String]
    }

    private static func applyEnglishPhoneticDictionary(_ input: String, vocabulary: [String]) -> String {
        guard !input.isEmpty, !vocabulary.isEmpty else { return input }

        var seenKeys = Set<String>()
        var multiWordPhrases: [EnglishDictPhrase] = []
        var compoundSingleWords: [String] = []
        var singleWords: [String] = []
        var dottedTerms: [DottedEnglishTerm] = []

        for raw in vocabulary.reversed() {
            guard let term = DictionaryVocabulary.term(raw),
                  term.count >= 3, term.count <= 48 else { continue }
            let key = DictionaryVocabulary.matchKey(term)
            guard seenKeys.insert(key).inserted else { continue }

            // Dotted technical terms / filenames (e.g. "claude.md", "codex.mlamp.cn")
            if term.contains("."), !term.contains(" "),
               term.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) {
                let parts = term.split(separator: ".").map(String.init)
                if parts.count >= 2, parts[0].allSatisfy(\.isLetter) {
                    dottedTerms.append(DottedEnglishTerm(canonical: term, parts: parts))
                }
                continue
            }

            let words = term.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard !words.isEmpty,
                  words.allSatisfy({ w in w.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") } }),
                  words.contains(where: { w in w.contains(where: \.isLetter) }) else {
                continue
            }

            if (2...3).contains(words.count) {
                multiWordPhrases.append(EnglishDictPhrase(canonical: term, words: words))
            } else if words.count == 1 {
                let w = words[0]
                guard w.allSatisfy(\.isLetter), w.count >= 4 else { continue }
                singleWords.append(w)
                if w.count >= 6 {
                    compoundSingleWords.append(w)
                }
            }
        }

        var text = input

        // 1. Dotted terms spoken with ".", "点", or "dot" where the stem is a near-homophone (e.g. "cloud 点 md" -> "claude.md").
        if !dottedTerms.isEmpty {
            text = replaceSpokenDottedHomophones(in: text, dottedTerms: dottedTerms)
        }

        // 2. Token-window scan for multi-word phrases ("Cloud Code" -> "Claude Code"),
        //    2-word split compounds ("Hi Type" -> "HeyType", "Open Cloud" -> "Openclaw"),
        //    and non-protected single-word near-homophones ("Claud" -> "Claude", "Orka" -> "Orca").
        guard !multiWordPhrases.isEmpty || !compoundSingleWords.isEmpty || !singleWords.isEmpty else {
            return text
        }

        struct WordSpan {
            let text: String
            let range: Range<String.Index>
        }

        let nsMatches = englishWordTokenRegex.matches(
            in: text,
            options: [],
            range: NSRange(text.startIndex..<text.endIndex, in: text)
        )
        let spans: [WordSpan] = nsMatches.compactMap { m in
            guard let r = Range(m.range, in: text) else { return nil }
            return WordSpan(text: String(text[r]), range: r)
        }
        guard !spans.isEmpty else { return text }

        func isPureWhitespaceBetween(_ a: WordSpan, _ b: WordSpan) -> Bool {
            let between = text[a.range.upperBound..<b.range.lowerBound]
            return !between.isEmpty && between.allSatisfy { $0 == " " }
        }

        var replacements: [(range: Range<String.Index>, replacement: String)] = []
        var idx = 0
        while idx < spans.count {
            var matched = false

            // 2a. 3-word and 2-word dictionary phrases
            for phraseLen in [3, 2] where idx + phraseLen <= spans.count {
                var contiguous = true
                for k in 0..<(phraseLen - 1) where !isPureWhitespaceBetween(spans[idx + k], spans[idx + k + 1]) {
                    contiguous = false
                    break
                }
                guard contiguous else { continue }
                let windowWords = (0..<phraseLen).map { spans[idx + $0].text }

                if let hit = multiWordPhrases.first(where: { phrase in
                    phrase.words.count == phraseLen && phraseMatches(spoken: windowWords, target: phrase.words)
                }) {
                    let fullRange = spans[idx].range.lowerBound..<spans[idx + phraseLen - 1].range.upperBound
                    if String(text[fullRange]) != hit.canonical {
                        replacements.append((fullRange, hit.canonical))
                    }
                    idx += phraseLen
                    matched = true
                    break
                }
            }
            if matched { continue }

            // 2b. 2-word spoken split -> 1-word compound dictionary term ("Hi Type" -> "HeyType", "Open Cloud" -> "Openclaw")
            if idx + 2 <= spans.count, isPureWhitespaceBetween(spans[idx], spans[idx + 1]) {
                let w1 = spans[idx].text
                let w2 = spans[idx + 1].text
                if w1.count >= 2, w2.count >= 2,
                   w1.allSatisfy(\.isLetter), w2.allSatisfy(\.isLetter),
                   let compoundHit = compoundSingleWords.first(where: { compoundMatches(w1: w1, w2: w2, target: $0) }) {
                    let fullRange = spans[idx].range.lowerBound..<spans[idx + 1].range.upperBound
                    replacements.append((fullRange, compoundHit))
                    idx += 2
                    continue
                }
            }

            // 2c. Single-word rare proper noun match (strictly skips protected everyday English words)
            let single = spans[idx].text
            if single.count >= 4, single.allSatisfy(\.isLetter) {
                if let exactCI = singleWords.first(where: { $0.lowercased() == single.lowercased() }) {
                    if single != exactCI {
                        replacements.append((spans[idx].range, exactCI))
                    }
                } else if !protectedStandaloneEnglishWords.contains(single.lowercased()),
                          let hit = singleWords.first(where: {
                              wordsPhoneticallyMatch(spoken: single, target: $0, allowProtectedCommonWord: false)
                          }) {
                    replacements.append((spans[idx].range, hit))
                }
            }
            idx += 1
        }

        for (range, replacement) in replacements.reversed() {
            text.replaceSubrange(range, with: replacement)
        }
        return text
    }

    private static func replaceSpokenDottedHomophones(in input: String, dottedTerms: [DottedEnglishTerm]) -> String {
        var text = input
        for term in dottedTerms where term.parts.count == 2 {
            let targetStem = term.parts[0]
            let targetExt = NSRegularExpression.escapedPattern(for: term.parts[1])
            let pattern = #"(?i)(?<![A-Za-z0-9])([A-Za-z]{3,16})(?:\.|\s*(?:点|dot)\s*)"# + targetExt + #"(?![A-Za-z0-9])"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let matches = regex.matches(in: text, options: [], range: NSRange(text.startIndex..<text.endIndex, in: text))
            for match in matches.reversed() {
                guard let fullRange = Range(match.range, in: text),
                      let stemRange = Range(match.range(at: 1), in: text) else { continue }
                let spokenStem = String(text[stemRange])
                if wordsPhoneticallyMatch(spoken: spokenStem, target: targetStem, allowProtectedCommonWord: true) {
                    text.replaceSubrange(fullRange, with: term.canonical)
                }
            }
        }
        return text
    }

    private static func phraseMatches(spoken: [String], target: [String]) -> Bool {
        guard spoken.count == target.count else { return false }
        var totalDistance = 0
        var anchorCount = 0
        for (s, t) in zip(spoken, target) {
            if s.lowercased() == t.lowercased() {
                anchorCount += 1
                continue
            }
            guard wordsPhoneticallyMatch(spoken: s, target: t, allowProtectedCommonWord: true) else {
                return false
            }
            totalDistance += editDistance(s.lowercased(), t.lowercased())
        }
        // Require at least one exact word anchor OR very tight total edit distance across the multi-word phrase.
        return anchorCount >= 1 || totalDistance <= spoken.count + 1
    }

    private static func compoundMatches(w1: String, w2: String, target: String) -> Bool {
        let joined = (w1 + w2).lowercased()
        let lowerTarget = target.lowercased()
        if joined == lowerTarget { return true }
        if wordsPhoneticallyMatch(spoken: joined, target: lowerTarget, allowProtectedCommonWord: true) {
            return true
        }
        let sharedPrefix = zip(joined, lowerTarget).prefix { $0 == $1 }.count
        let dist = editDistance(joined, lowerTarget)
        if (sharedPrefix >= 5 && dist <= 2) || (sharedPrefix >= 6 && dist <= 3) {
            return true
        }
        return false
    }

    private static func wordsPhoneticallyMatch(
        spoken: String,
        target: String,
        allowProtectedCommonWord: Bool
    ) -> Bool {
        let s = spoken.lowercased()
        let t = target.lowercased()
        if s == t { return true }
        if !allowProtectedCommonWord && protectedStandaloneEnglishWords.contains(s) {
            return false
        }
        guard s.count >= 2, t.count >= 2,
              s.allSatisfy(\.isLetter), t.allSatisfy(\.isLetter) else {
            return false
        }
        let skelS = englishPhoneticSkeleton(s)
        let skelT = englishPhoneticSkeleton(t)
        guard !skelS.isEmpty, skelS.first == skelT.first else { return false }

        let dist = editDistance(s, t)
        if skelS == skelT {
            let maxAllowed = skelT.count >= 5 ? max(3, t.count / 2) : max(2, t.count / 3)
            return dist <= maxAllowed
        }
        if t.count >= 5, s.prefix(2) == t.prefix(2) {
            return dist <= (t.count >= 7 ? 2 : 1)
        }
        return false
    }

    public static func englishPhoneticSkeleton(_ rawWord: String) -> String {
        var chars = Array(rawWord.lowercased())
        guard !chars.isEmpty else { return "" }

        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        // Drop trailing silent 'e' on words >= 4 chars when preceded by a consonant ("claude" -> "claud", "code" -> "cod").
        if chars.count >= 4, chars.last == "e", !vowels.contains(chars[chars.count - 2]) {
            chars.removeLast()
        }

        var rawOut: [Character] = []
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil

            if vowels.contains(c) {
                if rawOut.last != "*" {
                    rawOut.append("*")
                }
                i += 1
                continue
            }
            if c == "q" {
                rawOut.append("k")
                if next == "u" {
                    rawOut.append("w")
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if c == "p" && next == "h" {
                rawOut.append("f")
                i += 2
                continue
            }
            if c == "c" {
                if next == "k" {
                    rawOut.append("k")
                    i += 2
                } else if let next, ["e", "i", "y"].contains(next) {
                    rawOut.append("s")
                    i += 1
                } else {
                    rawOut.append("k")
                    i += 1
                }
                continue
            }
            if i == 0 && c == "k" && next == "n" {
                rawOut.append("n")
                i += 2
                continue
            }
            if i == 0 && c == "w" && (next == "r" || next == "h") {
                rawOut.append(next == "r" ? "r" : "w")
                i += 2
                continue
            }
            if i > 0 && c == "g" && next == "h" {
                i += 2
                continue
            }
            if c == "x" {
                rawOut.append("k")
                rawOut.append("s")
                i += 1
                continue
            }
            rawOut.append(c)
            i += 1
        }

        // Collapse adjacent duplicate consonants ("quinn" -> "kw*n", "ll" -> "l").
        var deduped: [Character] = []
        for ch in rawOut where deduped.last != ch {
            deduped.append(ch)
        }
        return String(deduped)
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        let s = Array(a), t = Array(b)
        if s.isEmpty { return t.count }
        if t.isEmpty { return s.count }
        var prev = Array(0...t.count)
        var curr = Array(repeating: 0, count: t.count + 1)
        for i in 1...s.count {
            curr[0] = i
            for j in 1...t.count {
                let cost = (s[i - 1] == t[j - 1]) ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[t.count]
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
