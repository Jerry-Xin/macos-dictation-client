import DictationContracts
import Foundation

public enum TermSourceKind: String, Codable, CaseIterable, Sendable {
    case manual, auto
    case imported = "import"

    /// The two values older versions understand in `termSources`.
    var legacyValue: String { self == .auto ? "auto" : "manual" }
}

/// One device that added a term, and how.
public struct TermSource: Codable, Sendable, Equatable {
    public var deviceID: UUID
    public var kind: TermSourceKind
    public var firstAddedAt: Date?
    public var lastAddedAt: Date?

    public init(deviceID: UUID, kind: TermSourceKind, firstAddedAt: Date?, lastAddedAt: Date?) {
        self.deviceID = deviceID
        self.kind = kind
        self.firstAddedAt = firstAddedAt
        self.lastAddedAt = lastAddedAt
    }
}

public struct DictionaryEntry: Codable, Sendable, Equatable, Identifiable {
    public var localID: UUID
    public var term: String
    public var matchKey: String
    public var enabled: Bool
    /// Unknown for terms that predate term timestamps.
    public var createdAt: Date?
    public var updatedAt: Date
    /// At least one item.
    public var sources: [TermSource]
    /// Other spellings seen for this term.
    public var variants: [String]
    /// Auto-learned terms wait out the undo notice before upload (at most 10 seconds).
    public var holdUntil: Date?

    public var id: UUID { localID }

    public init(localID: UUID = UUID(), term: String, enabled: Bool = true, createdAt: Date?, updatedAt: Date,
                sources: [TermSource], variants: [String] = [], holdUntil: Date? = nil) {
        self.localID = localID
        self.term = term
        matchKey = DictionaryVocabulary.matchKey(term)
        self.enabled = enabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sources = sources
        self.variants = variants
        self.holdUntil = holdUntil
    }

    /// `manual` when any source is manual or imported, else `auto` (what older UIs understand).
    public var legacySource: String {
        sources.contains { $0.kind != .auto } ? "manual" : "auto"
    }

    public func hasSource(_ kind: TermSourceKind) -> Bool { sources.contains { $0.kind == kind } }
    public func isFrom(device: UUID) -> Bool { sources.contains { $0.deviceID == device } }
}

/// Undo record of one `add`.
public struct DictionaryAddition: Sendable, Equatable {
    public let localID: UUID
    public let term: String
    public let created: Bool
    fileprivate let previous: DictionaryEntry?
}

/// The only editing entry point for the dictionary. Every change is projected back into
/// `DictationSettings` (`vocabulary`, `termSources`, `termTimestamps`) so older versions and all
/// existing readers of `settings.vocabulary` keep working unchanged.
public final class DictionaryStore: @unchecked Sendable {
    public static let currentVersion = 1

    private struct File: Codable {
        var version: Int
        var entries: [DictionaryEntry]
        /// The last vocabulary written to settings; detects edits made by an older version.
        var lastProjection: [String]
    }

    public let url: URL
    public let deviceID: UUID
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var file: File
    private var observers: [UUID: @Sendable () -> Void] = [:]

    public init(url: URL, deviceID: UUID, now: @escaping @Sendable () -> Date = { Date() }) {
        self.url = url
        self.deviceID = deviceID
        self.now = now
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        file = PrivateFile.read(File.self, from: url, decoder: decoder) ?? File(version: 0, entries: [], lastProjection: [])
    }

    public var entries: [DictionaryEntry] { lock.withLock { file.entries } }
    public var isMigrated: Bool { lock.withLock { file.version >= Self.currentVersion } }
    public var enabledCount: Int { lock.withLock { file.entries.filter(\.enabled).count } }

    public func entry(_ id: UUID) -> DictionaryEntry? { lock.withLock { file.entries.first { $0.localID == id } } }
    public func entry(term: String) -> DictionaryEntry? {
        let key = DictionaryVocabulary.matchKey(term)
        return lock.withLock { file.entries.first { $0.matchKey == key } }
    }

    @discardableResult
    public func observe(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return id
    }

    // MARK: Migration

    /// First launch: builds entries from the settings dictionary. Later launches: applies edits an
    /// older version made after a downgrade (added words are added, missing words were deleted).
    /// Returns whether the store changed.
    @discardableResult
    public func migrate(from settings: DictationSettings) -> Bool {
        let changed: Bool = lock.withLock {
            if file.version < Self.currentVersion {
                file.entries = []
                var seen = Set<String>()
                for raw in settings.vocabulary {
                    guard let term = DictionaryVocabulary.term(raw) else { continue }
                    let key = DictionaryVocabulary.matchKey(term)
                    guard seen.insert(key).inserted else { continue }
                    file.entries.append(legacyEntry(term, settings))
                }
                file.version = Self.currentVersion
                file.lastProjection = settings.vocabulary
                return true
            }
            guard settings.vocabulary != file.lastProjection else { return false }
            let before = Set(file.lastProjection), after = Set(settings.vocabulary)
            let removedKeys = Set(before.subtracting(after).map(DictionaryVocabulary.matchKey))
            file.entries.removeAll { removedKeys.contains($0.matchKey) && $0.enabled }
            var keys = Set(file.entries.map(\.matchKey))
            for raw in settings.vocabulary where !before.contains(raw) {
                guard let term = DictionaryVocabulary.term(raw) else { continue }
                let key = DictionaryVocabulary.matchKey(term)
                if let index = file.entries.firstIndex(where: { $0.matchKey == key }) {
                    file.entries[index].term = term
                    file.entries[index].enabled = true
                    continue
                }
                guard keys.insert(key).inserted else { continue }
                file.entries.append(legacyEntry(term, settings))
            }
            file.lastProjection = settings.vocabulary
            return true
        }
        if changed { save() }
        return changed
    }

    private func legacyEntry(_ term: String, _ settings: DictationSettings) -> DictionaryEntry {
        let kind: TermSourceKind = settings.termSources[term] == "auto" ? .auto : .manual
        let dates = settings.termTimestamps[term]
        let updated = dates?.updatedAt ?? now()
        return DictionaryEntry(term: term, createdAt: dates?.createdAt, updatedAt: updated,
                               sources: [TermSource(deviceID: deviceID, kind: kind, firstAddedAt: dates?.createdAt,
                                                    lastAddedAt: dates?.updatedAt)])
    }

    // MARK: Projection

    /// Writes the compatible projection into the settings.
    public func project(into settings: inout DictationSettings) {
        let entries = lock.withLock { file.entries }
        let enabled = entries.filter(\.enabled)
        settings.vocabulary = enabled.map(\.term)
        settings.termSources = Dictionary(enabled.map { ($0.term, $0.legacySource) }, uniquingKeysWith: { first, _ in first })
        settings.termTimestamps = Dictionary(enabled.map { ($0.term, TermTimestamps.make(createdAt: $0.createdAt, updatedAt: $0.updatedAt)) },
                                             uniquingKeysWith: { first, _ in first })
        lock.withLock { file.lastProjection = settings.vocabulary }
        save(notify: false)
    }

    // MARK: Editing

    /// Adds a term, or adds this device's source to an existing term with the same match key
    /// (a different spelling replaces the current one, as the dictionary editor always did).
    /// Returns `nil` when the term is invalid, unchanged, or the dictionary is full.
    @discardableResult
    public func add(_ raw: String, source: TermSourceKind, at date: Date? = nil, hold: TimeInterval? = nil,
                    limit: Int = DictionaryVocabulary.capacity) -> DictionaryAddition? {
        guard let term = DictionaryVocabulary.term(raw) else { return nil }
        let at = date ?? now()
        let key = DictionaryVocabulary.matchKey(term)
        let result: DictionaryAddition? = lock.withLock {
            if let index = file.entries.firstIndex(where: { $0.matchKey == key }) {
                let previous = file.entries[index]
                // Learning a term that is already in the dictionary changes nothing (as before).
                if source == .auto, previous.term == term { return nil }
                var entry = previous
                if let s = entry.sources.firstIndex(where: { $0.deviceID == deviceID && $0.kind == source }) {
                    entry.sources[s].lastAddedAt = at
                } else {
                    entry.sources.append(TermSource(deviceID: deviceID, kind: source, firstAddedAt: at, lastAddedAt: at))
                }
                if entry.term != term {
                    if !entry.variants.contains(entry.term) { entry.variants.append(entry.term) }
                    entry.term = term
                }
                entry.updatedAt = at
                if let hold, source == .auto { entry.holdUntil = at.addingTimeInterval(min(hold, 10)) }
                file.entries[index] = entry
                return DictionaryAddition(localID: entry.localID, term: term, created: false, previous: previous)
            }
            let effectiveCap = min(max(0, limit), DictionaryVocabulary.capacity)
            guard file.entries.filter(\.enabled).count < effectiveCap else { return nil }
            let entry = DictionaryEntry(term: term, createdAt: at, updatedAt: at,
                                        sources: [TermSource(deviceID: deviceID, kind: source, firstAddedAt: at, lastAddedAt: at)],
                                        holdUntil: hold.map { at.addingTimeInterval(min($0, 10)) })
            file.entries.append(entry)
            return DictionaryAddition(localID: entry.localID, term: term, created: true, previous: nil)
        }
        if result != nil { save() }
        return result
    }

    /// Undo of a just-learned term: removes the added source (the term too, if it was the only one).
    public func undo(_ addition: DictionaryAddition) {
        lock.withLock {
            guard let index = file.entries.firstIndex(where: { $0.localID == addition.localID }) else { return }
            if addition.created { file.entries.remove(at: index) }
            else if let previous = addition.previous { file.entries[index] = previous }
        }
        save()
    }

    /// Releases the upload hold early (the undo notice was dismissed).
    public func releaseHold(_ id: UUID) {
        lock.withLock {
            guard let index = file.entries.firstIndex(where: { $0.localID == id }) else { return }
            file.entries[index].holdUntil = nil
        }
        save(notify: false)
    }

    public enum RenameResult: Equatable, Sendable { case renamed, unchanged, invalid, duplicate }

    @discardableResult
    public func rename(_ id: UUID, to raw: String) -> RenameResult {
        guard let term = DictionaryVocabulary.term(raw) else { return .invalid }
        let key = DictionaryVocabulary.matchKey(term)
        let result: RenameResult = lock.withLock {
            guard let index = file.entries.firstIndex(where: { $0.localID == id }) else { return .invalid }
            guard file.entries[index].term != term else { return .unchanged }
            if file.entries.contains(where: { $0.matchKey == key && $0.localID != id }) { return .duplicate }
            file.entries[index].term = term
            file.entries[index].matchKey = key
            file.entries[index].updatedAt = now()
            return .renamed
        }
        if result == .renamed { save() }
        return result
    }

    public func remove(_ id: UUID) {
        let removed = lock.withLock { () -> Bool in
            let count = file.entries.count
            file.entries.removeAll { $0.localID == id }
            return file.entries.count != count
        }
        if removed { save() }
    }

    public func remove(term: String) {
        guard let entry = entry(term: term) else { return }
        remove(entry.localID)
    }

    /// Enables or disables a term. Enabling fails when 5,000 terms are already enabled.
    @discardableResult
    public func setEnabled(_ id: UUID, _ enabled: Bool) -> Bool {
        let changed: Bool = lock.withLock {
            guard let index = file.entries.firstIndex(where: { $0.localID == id }),
                  file.entries[index].enabled != enabled else { return false }
            if enabled, file.entries.filter(\.enabled).count >= DictionaryVocabulary.capacity { return false }
            file.entries[index].enabled = enabled
            file.entries[index].updatedAt = now()
            return true
        }
        if changed { save() }
        return changed
    }

    // MARK: Sync (module-internal)

    /// Applies a batch of changes atomically, then saves and notifies once.
    func mutate(_ body: (inout [DictionaryEntry]) -> Void) {
        lock.withLock { body(&file.entries) }
        save()
    }

    // MARK: Persistence

    private func save(notify: Bool = true) {
        let (snapshot, handlers) = lock.withLock { (file, Array(observers.values)) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        if let data = try? encoder.encode(snapshot) { try? PrivateFile.write(data, to: url) }
        if notify { handlers.forEach { $0() } }
    }
}
