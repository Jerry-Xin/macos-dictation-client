import Foundation
import NaturalLanguage

public enum DictionaryCorrection {
    private static let namedPerson = try! NSRegularExpression(
        pattern: #"(?:名字(?:叫|是)|姓名(?:叫|是)?|名叫|全名(?:叫|是)|(?:朋友|同事|同学|搭档|老师|孩子|[他她])叫)[\p{Zs}]*[：:]?[\p{Zs}]*[「『《“\"]?([\p{Unified_Ideograph}]{2,4})(?=[\p{Zs}]*(?:$|[\p{P}\r\n]))"#
    )
    private static let standaloneHan = try! NSRegularExpression(pattern: #"\A[\p{Unified_Ideograph}]{2,4}\z"#)
    // A second dictation can append a short retry of a person's name.
    private static let repeatedName = try! NSRegularExpression(
        pattern: #"(?<=[。！？])\s*[\p{Unified_Ideograph}]{2,4}[。！？]?\s*\z"#
    )
    private static let boldWord = try! NSRegularExpression(pattern: #"(?<!\*)\*\*([\p{L}\p{M}]{1,96})\*\*(?!\*)"#)

    /// Returns the new term when the edit corrects one word or a short Chinese name.
    public static func learnedTerm(original rawOriginal: String, edited rawEdited: String) -> String? {
        let original = stripWordBold(rawOriginal)
        let edited = stripWordBold(rawEdited)
        guard !original.isEmpty, !edited.isEmpty, original != edited else { return nil }
        if let name = chineseNameCorrection(original: original, edited: edited) { return name }
        let withoutRetry = repeatedName.stringByReplacingMatches(
            in: original, range: NSRange(original.startIndex..., in: original), withTemplate: ""
        )
        if withoutRetry != original, let name = chineseNameCorrection(original: withoutRetry, edited: edited) {
            return name
        }
        let originalWords = wordRanges(in: original)
        let editedWords = wordRanges(in: edited)
        guard originalWords.count == editedWords.count else { return nil }

        var originalEnd = original.startIndex
        var editedEnd = edited.startIndex
        var correction: String?
        for (oldWord, newWord) in zip(originalWords, editedWords) {
            guard original[originalEnd..<oldWord.lowerBound] == edited[editedEnd..<newWord.lowerBound] else {
                return nil
            }
            if original[oldWord] != edited[newWord] {
                guard correction == nil,
                      isStandaloneTerm(oldWord, in: original),
                      isStandaloneTerm(newWord, in: edited) else { return nil }
                correction = String(edited[newWord])
            }
            originalEnd = oldWord.upperBound
            editedEnd = newWord.upperBound
        }

        guard original[originalEnd...] == edited[editedEnd...] else { return nil }
        return correction
    }

    private static func stripWordBold(_ value: String) -> String {
        boldWord.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "$1")
    }

    private static func chineseNameCorrection(original: String, edited: String) -> String? {
        let oldRange = NSRange(original.startIndex..., in: original)
        let newRange = NSRange(edited.startIndex..., in: edited)
        if standaloneHan.firstMatch(in: original, range: oldRange) != nil,
           standaloneHan.firstMatch(in: edited, range: newRange) != nil,
           differsByOneCharacter(original[...], edited[...]) {
            return edited
        }

        let oldNames = namedPerson.matches(in: original, range: oldRange)
        let newNames = namedPerson.matches(in: edited, range: newRange)
        guard oldNames.count == newNames.count else { return nil }
        for (oldMatch, newMatch) in zip(oldNames, newNames) {
            guard let oldName = Range(oldMatch.range(at: 1), in: original),
                  let newName = Range(newMatch.range(at: 1), in: edited),
                  original[..<oldName.lowerBound] == edited[..<newName.lowerBound],
                  original[oldName.upperBound...] == edited[newName.upperBound...],
                  original[oldName] != edited[newName]
            else { continue }
            return String(edited[newName])
        }
        return nil
    }

    private static func differsByOneCharacter(_ original: Substring, _ edited: Substring) -> Bool {
        original.count == edited.count && zip(original, edited).filter { $0 != $1 }.count == 1
    }

    private static func wordRanges(in text: String) -> [Range<String.Index>] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        return tokenizer.tokens(for: text.startIndex..<text.endIndex)
    }

    private static func isStandaloneTerm(_ range: Range<String.Index>, in text: String) -> Bool {
        guard !range.isEmpty, text[range].allSatisfy(\.isLetter) else { return false }
        let prefix = text[..<range.lowerBound].suffix(2)
        let suffix = text[range.upperBound...].prefix(2)
        return isWordBoundary(prefix.last, beyond: prefix.dropLast().last)
            && isWordBoundary(suffix.first, beyond: suffix.dropFirst().first)
    }

    private static func isWordBoundary(_ adjacent: Character?, beyond: Character?) -> Bool {
        guard let adjacent else { return true }
        // Tokenizers may split a compound identifier at punctuation. Avoid
        // learning just one component of a handle, URL, or technical name.
        if adjacent.isNumber || "_@#+".contains(adjacent) { return false }
        if "'’‐‑-/\\.".contains(adjacent), let beyond, beyond.isLetter || beyond.isNumber { return false }
        return true
    }
}
