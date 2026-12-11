import NaturalLanguage

public enum DictionaryCorrection {
    /// Returns the new term when the edit replaces exactly one word.
    public static func learnedTerm(original: String, edited: String) -> String? {
        guard !original.isEmpty, !edited.isEmpty, original != edited else { return nil }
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
