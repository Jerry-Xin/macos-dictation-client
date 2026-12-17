import DictationContracts
import Foundation

public struct DictionarySyncReport: Sendable, Equatable {
    public var pushed = 0
    public var pulled = 0
    /// Spellings the server refused because another term already uses them ("该写法已存在").
    public var conflicts: [String] = []
    /// Terms the server keeps disabled because more than 5,000 are enabled.
    public var overCapacity = 0
    public var rejected = 0
    /// Local work left for later (held auto-learned terms).
    public var deferred = 0

    public init() {}
}

/// Pushes local dictionary changes, then pulls and merges the account dictionary (Mac design 6.5).
public struct DictionarySync: Sendable {
    public static let batchSize = 200
    public static let pageSize = 500

    let client: CloudClient
    let store: DictionaryStore
    let state: SyncStateStore
    let now: @Sendable () -> Date

    public init(client: CloudClient, store: DictionaryStore, state: SyncStateStore,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.store = store
        self.state = state
        self.now = now
    }

    @discardableResult
    public func run() async throws -> DictionarySyncReport {
        var report = DictionarySyncReport()
        try await push(&report)
        do {
            try await pull(&report, rebuild: false)
        } catch CloudClientError.api(let error) where error.code == "cursor_expired" {
            state.update { $0.dictionaryCursor = 0 }
            try await pull(&report, rebuild: true)
        }
        return report
    }

    // MARK: Push

    /// The operations that bring the server up to date with this device.
    func pendingOperations(_ report: inout DictionarySyncReport) -> [(DictionaryOperation, UUID?)] {
        let entries = store.entries
        let current = state.state
        let present = Set(entries.map(\.localID))
        let date = now()
        var ops: [(DictionaryOperation, UUID?)] = []
        for (localID, link) in current.links where !present.contains(localID) {
            ops.append((.delete(link.termID, at: date), localID))
        }
        for entry in entries {
            if let hold = entry.holdUntil, hold > date { report.deferred += 1; continue }
            guard let link = current.links[entry.localID] else {
                if current.rejected[entry.localID] == entry.term { continue }
                let mine = entry.sources.last { $0.deviceID == store.deviceID } ?? entry.sources.first
                ops.append((.add(ref: entry.localID, term: entry.term, source: mine?.kind ?? .manual,
                                 at: mine?.lastAddedAt ?? entry.updatedAt), entry.localID))
                continue
            }
            if link.term != entry.term { ops.append((.rename(link.termID, to: entry.term, at: entry.updatedAt), entry.localID)) }
            if link.enabled != entry.enabled {
                ops.append((.setEnabled(link.termID, entry.enabled, at: entry.updatedAt), entry.localID))
            }
        }
        return ops
    }

    func push(_ report: inout DictionarySyncReport) async throws {
        let ops = pendingOperations(&report)
        var start = 0
        while start < ops.count {
            let batch = Array(ops[start..<min(start + Self.batchSize, ops.count)])
            start += Self.batchSize
            let response = try await client.push("dictionary", batch.map(\.0), result: DictionaryPushResult.self)
            guard response.results.count == batch.count else { throw CloudClientError.invalidResponse }
            for ((op, localID), result) in zip(batch, response.results) {
                apply(result, of: op, localID: localID, &report)
            }
            report.pushed += batch.count
        }
    }

    private func apply(_ result: DictionaryPushResult, of op: DictionaryOperation, localID: UUID?,
                       _ report: inout DictionarySyncReport) {
        guard let localID else { return }
        switch (op.op, result.status) {
        case ("delete", _):
            state.update { $0.links[localID] = nil }
        case (_, "rejected"):
            if op.op == "add", let term = op.term { state.update { $0.rejected[localID] = term } }
        case ("add", "ignored_deleted"):
            store.mutate { $0.removeAll { $0.localID == localID } }
        case (_, "conflict"):
            if let term = op.term { report.conflicts.append(term) }
            if let server = result.term { adopt(server, into: localID) }
        default:
            if result.status == "over_capacity" { report.overCapacity += 1 }
            if let server = result.term { adopt(server, into: localID) }
        }
    }

    /// Links a local entry to the server term and takes over the server's state.
    /// A second local entry already linked to the same term (both devices added it) is merged away.
    private func adopt(_ server: RemoteTerm, into localID: UUID) {
        if server.deleted {
            store.mutate { $0.removeAll { $0.localID == localID } }
            state.update { $0.links[localID] = nil }
            return
        }
        let duplicate = state.state.localID(forTerm: server.termId).flatMap { $0 == localID ? nil : $0 }
        store.mutate { entries in
            if let duplicate { entries.removeAll { $0.localID == duplicate } }
            guard let index = entries.firstIndex(where: { $0.localID == localID }) else { return }
            Self.merge(server, into: &entries[index])
        }
        state.update {
            if let duplicate { $0.links[duplicate] = nil }
            $0.links[localID] = .init(termID: server.termId, term: server.term, enabled: server.enabled)
            $0.rejected[localID] = nil
        }
    }

    static func merge(_ server: RemoteTerm, into entry: inout DictionaryEntry) {
        entry.term = server.term
        entry.matchKey = server.matchKey ?? DictionaryVocabulary.matchKey(server.term)
        entry.enabled = server.enabled
        if let created = server.createdAt { entry.createdAt = Date(cloudMillis: created) }
        if let updated = server.updatedAt { entry.updatedAt = Date(cloudMillis: updated) }
        let sources = (server.sources ?? []).compactMap { source -> TermSource? in
            guard let device = UUID(uuidString: source.deviceId), let kind = TermSourceKind(rawValue: source.source) else { return nil }
            return TermSource(deviceID: device, kind: kind, firstAddedAt: source.firstAddedAt.map(Date.init(cloudMillis:)),
                              lastAddedAt: source.lastAddedAt.map(Date.init(cloudMillis:)))
        }
        if !sources.isEmpty { entry.sources = sources }
        entry.variants = (server.variants ?? []).map(\.spelling).filter { $0 != server.term }
        entry.holdUntil = nil
    }

    // MARK: Pull

    func pull(_ report: inout DictionarySyncReport, rebuild: Bool) async throws {
        var cursor = state.state.dictionaryCursor
        var seen = Set<String>()
        while true {
            let page = try await client.pull("dictionary", cursor: cursor, limit: Self.pageSize, as: RemoteTerm.self)
            let incoming = page.changes.sorted { ($0.createdAt ?? 0, $0.seq ?? 0) < ($1.createdAt ?? 0, $1.seq ?? 0) }
            let ordered = page.changes.filter(\.deleted) + incoming.filter { !$0.deleted }
            for change in ordered {
                seen.insert(change.termId)
                applyPulled(change)
            }
            report.pulled += page.changes.count
            cursor = page.cursor
            state.update { $0.dictionaryCursor = cursor }
            if !page.hasMore || page.changes.isEmpty { break }
        }
        if rebuild {
            // Terms linked here but absent from the full server state no longer exist.
            let gone = state.state.links.filter { !seen.contains($0.value.termID) }.map(\.key)
            store.mutate { $0.removeAll { gone.contains($0.localID) } }
            state.update { s in gone.forEach { s.links[$0] = nil } }
        }
    }

    private func applyPulled(_ server: RemoteTerm) {
        let linked = state.state.localID(forTerm: server.termId)
        if server.deleted {
            guard let linked else { return }
            store.mutate { $0.removeAll { $0.localID == linked } }
            state.update { $0.links[linked] = nil }
            return
        }
        if let linked, store.entry(linked) != nil {
            adopt(server, into: linked)
            return
        }
        // Same key, not linked yet: the local entry is the same term.
        let key = server.matchKey ?? DictionaryVocabulary.matchKey(server.term)
        let links = state.state.links
        if let local = store.entries.first(where: { $0.matchKey == key && links[$0.localID] == nil }) {
            adopt(server, into: local.localID)
            return
        }
        var entry = DictionaryEntry(term: server.term, createdAt: nil, updatedAt: now(), sources: [])
        Self.merge(server, into: &entry)
        if entry.sources.isEmpty {
            entry.sources = [TermSource(deviceID: store.deviceID, kind: .manual, firstAddedAt: nil, lastAddedAt: nil)]
        }
        let localID = entry.localID
        store.mutate { $0.append(entry) }
        state.update { $0.links[localID] = .init(termID: server.termId, term: server.term, enabled: server.enabled) }
    }
}
