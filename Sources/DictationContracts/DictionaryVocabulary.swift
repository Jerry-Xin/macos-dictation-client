import Foundation

public enum DictionaryVocabulary {
    public static let maxTerms = 64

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
