import Foundation

public enum DictionaryVocabulary {
    public static let capacity = 5_000
    public static let transcribeLimit = 1_000

    /// Existing over-capacity dictionaries stay intact until the user removes terms.
    public static func remainingSlots(count: Int) -> Int {
        max(0, capacity - count)
    }

    public static func term(_ raw: String) -> String? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 96,
              clean.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return clean
    }

    public static func matchKey(_ term: String) -> String {
        term.precomposedStringWithCanonicalMapping.lowercased()
    }
}

/// Save just the affected word for undo, preserving unrelated dictionary edits.
public struct VocabularyChange: Sendable {
    public let term: String
    public let previous: String?

    public static func apply(_ candidate: String, to terms: inout [String]) -> Self? {
        guard let term = DictionaryVocabulary.term(candidate) else { return nil }
        let key = DictionaryVocabulary.matchKey(term)
        if let index = terms.firstIndex(where: { DictionaryVocabulary.term($0).map(DictionaryVocabulary.matchKey) == key }) {
            let previous = terms[index]
            guard term != previous else { return nil }
            terms[index] = term
            return Self(term: term, previous: previous)
        }
        guard DictionaryVocabulary.remainingSlots(count: terms.count) > 0 else { return nil }
        terms.append(term)
        return Self(term: term, previous: nil)
    }

    public func undo(in terms: inout [String]) {
        guard let index = terms.firstIndex(of: term) else { return }
        if let previous { terms[index] = previous }
        else { terms.remove(at: index) }
    }
}
