import Foundation

public enum DictionaryVocabulary {
    public static let capacity = 5_000
    public static let transcribeLimit = 1_000
    public static let qwenHotwordLimit = 2_000
    public static let defaultCloudLimit = 1_000
    /// Terms injected per request into Apple on-device recognition (`contextualStrings` / custom LM).
    public static let appleOfflineInjectedLimit = 128

    public static func providerLimit(_ provider: ProviderID) -> Int {
        switch provider {
        case .openAI: capacity
        case .qwen: qwenHotwordLimit
        case .google: transcribeLimit
        }
    }

    public static func effectiveLimit(route: ServiceRoute, provider: ProviderID, cloudLimit: Int? = nil) -> Int {
        switch route {
        case .cloud:
            if let cloudLimit, cloudLimit > 0 { return min(cloudLimit, capacity) }
            return defaultCloudLimit
        case .byok:
            return providerLimit(provider)
        case .offline:
            return capacity
        }
    }

    /// Existing over-capacity dictionaries stay intact until the user removes terms.
    public static func remainingSlots(count: Int, limit: Int = capacity) -> Int {
        max(0, limit - count)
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

public struct TermTimestamps: Codable, Equatable, Sendable {
    public let createdAt: Date?
    public let updatedAt: Date
}

extension DictationSettings {
    /// Called only after a validated insertion or rename. A legacy rename has no known creation date.
    public mutating func recordTermSave(_ term: String, replacing old: String? = nil, at now: Date) {
        guard old != term else { return }
        let createdAt: Date?
        if let old { createdAt = termTimestamps.removeValue(forKey: old)?.createdAt }
        else { createdAt = now }
        termTimestamps[term] = TermTimestamps(createdAt: createdAt, updatedAt: now)
    }
}

public struct LearnedTermChange: Sendable {
    private let change: VocabularyChange
    private let previousSource: String?
    private let previousDates: TermTimestamps?
    private let savedAt: Date

    public var term: String { change.term }
    public var previous: String? { change.previous }

    public static func apply(_ candidate: String, to settings: inout DictationSettings, now: Date = Date()) -> Self? {
        guard let change = VocabularyChange.apply(candidate, to: &settings.vocabulary) else { return nil }
        let source = change.previous.flatMap { settings.termSources.removeValue(forKey: $0) }
        let dates = change.previous.flatMap { settings.termTimestamps[$0] }
        settings.termSources[change.term] = "auto"
        settings.recordTermSave(change.term, replacing: change.previous, at: now)
        return Self(change: change, previousSource: source, previousDates: dates, savedAt: now)
    }

    public func undo(in settings: inout DictationSettings) -> Bool {
        // An edit or re-add while the toast is visible supersedes this undo.
        guard settings.termSources[term] == "auto", settings.termTimestamps[term]?.updatedAt == savedAt,
              settings.vocabulary.contains(term) else { return false }
        change.undo(in: &settings.vocabulary)
        settings.termSources[term] = nil
        settings.termTimestamps[term] = nil
        if let previous {
            settings.termSources[previous] = previousSource
            settings.termTimestamps[previous] = previousDates
        }
        return true
    }
}
