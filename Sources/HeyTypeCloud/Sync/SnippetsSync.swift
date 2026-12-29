import DictationContracts
import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

public struct SnippetEntry: Codable, Sendable, Equatable, Identifiable {
    public static let capacity = 500
    public static let maxTriggerLength = 32
    public static let maxContentScalars = 2_000
    public static let maxSortOrder = 1_000_000

    public var id: UUID
    public var triggerCode: String
    public var content: String
    public var sortOrder: Int
    public var deviceID: UUID?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        triggerCode: String,
        content: String,
        sortOrder: Int = 0,
        deviceID: UUID? = nil,
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.triggerCode = triggerCode
        self.content = content
        self.sortOrder = sortOrder
        self.deviceID = deviceID
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// `trigger_code`: 1–32 lowercase ASCII `a-z`.
    public static func cleanTriggerCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (1...maxTriggerLength).contains(trimmed.utf8.count),
              trimmed.utf8.allSatisfy({ (97...122).contains($0) }) else {
            return nil
        }
        return trimmed
    }

    /// `content`: 1–2000 Unicode scalars and not all whitespace.
    public static func cleanContent(_ raw: String) -> String? {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...maxContentScalars).contains(raw.unicodeScalars.count) else {
            return nil
        }
        return raw
    }

    public static func cleanSortOrder(_ value: Int) -> Int {
        min(maxSortOrder, max(0, value))
    }
}

/// Persisted local store for custom snippets (`snippets.json`), shared by Mac and iOS.
public final class SnippetsStore: @unchecked Sendable {
    private struct File: Codable {
        var version: Int = 1
        var entries: [SnippetEntry] = []
        /// Deleted tombstones `(id → deletedAtMillis)` kept locally so stale updates cannot resurrect deleted items.
        var tombstones: [UUID: Int64] = [:]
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
        self.file = PrivateFile.read(File.self, from: url, decoder: decoder) ?? File()
    }

    public var entries: [SnippetEntry] {
        lock.withLock {
            file.entries.sorted { a, b in
                if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
                if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
                return a.id.uuidString < b.id.uuidString
            }
        }
    }

    public func entry(_ id: UUID) -> SnippetEntry? {
        lock.withLock { file.entries.first { $0.id == id } }
    }

    /// Finds snippets matching a typed trigger code prefix or exact trigger code, ordered by `sortOrder`.
    public func matching(trigger raw: String, exact: Bool = false) -> [SnippetEntry] {
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !code.isEmpty else { return entries }
        return entries.filter { exact ? $0.triggerCode == code : $0.triggerCode.hasPrefix(code) }
    }

    @discardableResult
    public func observe(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.withLock { observers[id] = nil }
    }

    @discardableResult
    public func add(triggerCode rawTrigger: String, content rawContent: String, sortOrder: Int? = nil, at date: Date? = nil) -> SnippetEntry? {
        guard let code = SnippetEntry.cleanTriggerCode(rawTrigger),
              let content = SnippetEntry.cleanContent(rawContent) else {
            return nil
        }
        let stamp = date ?? now()
        let added: SnippetEntry? = lock.withLock {
            guard file.entries.count < SnippetEntry.capacity else { return nil }
            let nextOrder = sortOrder.map(SnippetEntry.cleanSortOrder)
                ?? min(SnippetEntry.maxSortOrder, (file.entries.map(\.sortOrder).max() ?? -1) + 1)
            let entry = SnippetEntry(
                triggerCode: code,
                content: content,
                sortOrder: nextOrder,
                deviceID: deviceID,
                createdAt: stamp,
                updatedAt: stamp
            )
            file.entries.append(entry)
            file.tombstones[entry.id] = nil
            return entry
        }
        if added != nil { save() }
        return added
    }

    @discardableResult
    public func update(id: UUID, triggerCode rawTrigger: String, content rawContent: String, sortOrder: Int? = nil, at date: Date? = nil) -> SnippetEntry? {
        guard let code = SnippetEntry.cleanTriggerCode(rawTrigger),
              let content = SnippetEntry.cleanContent(rawContent) else {
            return nil
        }
        let stamp = date ?? now()
        let updated: SnippetEntry? = lock.withLock {
            guard let idx = file.entries.firstIndex(where: { $0.id == id }) else { return nil }
            var current = file.entries[idx]
            let order = sortOrder.map(SnippetEntry.cleanSortOrder) ?? current.sortOrder
            guard current.triggerCode != code || current.content != content || current.sortOrder != order else {
                return current
            }
            // Ensure monotonic local timestamp so an immediate edit always wins LWW over the prior version.
            let nextMillis = max(stamp.cloudMillis, current.updatedAt.cloudMillis + 1)
            current.triggerCode = code
            current.content = content
            current.sortOrder = order
            current.deviceID = deviceID
            current.updatedAt = Date(cloudMillis: nextMillis)
            file.entries[idx] = current
            file.tombstones[id] = nil
            return current
        }
        if updated != nil { save() }
        return updated
    }

    /// Removes a snippet locally and returns the deletion timestamp (Unix ms) to record for sync push.
    @discardableResult
    public func remove(_ id: UUID, at date: Date? = nil) -> Int64? {
        let stamp = date ?? now()
        let deletedAt: Int64? = lock.withLock {
            guard let idx = file.entries.firstIndex(where: { $0.id == id }) else { return nil }
            let prev = file.entries.remove(at: idx)
            let millis = max(stamp.cloudMillis, prev.updatedAt.cloudMillis + 1)
            file.tombstones[id] = millis
            return millis
        }
        if deletedAt != nil { save() }
        return deletedAt
    }

    // MARK: Sync merge (LWW per server-wire.md §1)

    func applyServer(_ remote: RemoteSnippetEntry) -> Bool {
        guard let id = UUID(uuidString: remote.id) else { return false }
        let changed: Bool = lock.withLock {
            let isDeleted = remote.deleted == true || remote.deletedAt != nil
            if isDeleted {
                let delAt = remote.deletedAt ?? remote.updatedAt
                if let idx = file.entries.firstIndex(where: { $0.id == id }) {
                    // Delete compares `at` against existing `updated_at`; smaller `at` is ignored.
                    guard delAt >= file.entries[idx].updatedAt.cloudMillis else { return false }
                    file.entries.remove(at: idx)
                    file.tombstones[id] = max(file.tombstones[id] ?? 0, delAt)
                    return true
                }
                let prevTomb = file.tombstones[id] ?? 0
                if delAt > prevTomb { file.tombstones[id] = delAt }
                return false
            }

            guard let code = SnippetEntry.cleanTriggerCode(remote.triggerCode),
                  let content = SnippetEntry.cleanContent(remote.content) else {
                return false
            }
            // Deleted entries only revive when `updated_at > deleted_at`.
            if let tomb = file.tombstones[id], remote.updatedAt <= tomb {
                return false
            }
            let remoteDevice = remote.deviceId.flatMap(UUID.init(uuidString:))
            let candidate = SnippetEntry(
                id: id,
                triggerCode: code,
                content: content,
                sortOrder: SnippetEntry.cleanSortOrder(remote.sortOrder),
                deviceID: remoteDevice,
                createdAt: Date(cloudMillis: remote.createdAt),
                updatedAt: Date(cloudMillis: remote.updatedAt)
            )
            if let idx = file.entries.firstIndex(where: { $0.id == id }) {
                let local = file.entries[idx]
                let localMillis = local.updatedAt.cloudMillis
                if remote.updatedAt < localMillis {
                    return false
                }
                if remote.updatedAt == localMillis {
                    let localDev = (local.deviceID ?? deviceID).uuidString.lowercased()
                    let remoteDev = (remote.deviceId ?? "").lowercased()
                    // Tie-breaker: larger device_id wins; same device -> server authoritative version wins.
                    if !remoteDev.isEmpty && remoteDev < localDev {
                        return false
                    }
                }
                guard local != candidate else { return false }
                file.entries[idx] = candidate
                file.tombstones[id] = nil
                return true
            }
            file.entries.append(candidate)
            file.tombstones[id] = nil
            return true
        }
        if changed { save() }
        return changed
    }

    func forceOverwriteWithServer(_ remote: RemoteSnippetEntry) {
        guard let id = UUID(uuidString: remote.id) else { return }
        let changed: Bool = lock.withLock {
            if remote.deleted == true || remote.deletedAt != nil {
                let count = file.entries.count
                file.entries.removeAll { $0.id == id }
                file.tombstones[id] = remote.deletedAt ?? remote.updatedAt
                return file.entries.count != count
            }
            guard let code = SnippetEntry.cleanTriggerCode(remote.triggerCode),
                  let content = SnippetEntry.cleanContent(remote.content) else {
                return false
            }
            let replacement = SnippetEntry(
                id: id,
                triggerCode: code,
                content: content,
                sortOrder: SnippetEntry.cleanSortOrder(remote.sortOrder),
                deviceID: remote.deviceId.flatMap(UUID.init(uuidString:)),
                createdAt: Date(cloudMillis: remote.createdAt),
                updatedAt: Date(cloudMillis: remote.updatedAt)
            )
            file.tombstones[id] = nil
            if let idx = file.entries.firstIndex(where: { $0.id == id }) {
                guard file.entries[idx] != replacement else { return false }
                file.entries[idx] = replacement
                return true
            }
            file.entries.append(replacement)
            return true
        }
        if changed { save() }
    }

    func removeIfPresent(_ id: UUID) {
        let changed: Bool = lock.withLock {
            let before = file.entries.count
            file.entries.removeAll { $0.id == id }
            return file.entries.count != before
        }
        if changed { save() }
    }

    private func save() {
        let (snapshot, handlers) = lock.withLock { (file, Array(observers.values)) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        if let data = try? encoder.encode(snapshot) {
            try? PrivateFile.write(data, to: url)
        }
        handlers.forEach { $0() }
    }
}

public struct SnippetsSyncReport: Sendable, Equatable {
    public var pushed = 0
    public var deleted = 0
    public var pulled = 0
    public var ignored = 0
    public var rejected: [String] = []

    public init() {}
}

/// Incremental sync engine for `/v1/sync/snippets` (`CONTRACT-P1P2.md` §4 & `server-wire.md` §1).
public struct SnippetsSync: Sendable {
    public static let batchSize = 200
    public static let pageSize = 100

    public let client: CloudClient
    public let store: SnippetsStore
    public let state: SyncStateStore
    public let now: @Sendable () -> Date

    public init(
        client: CloudClient,
        store: SnippetsStore,
        state: SyncStateStore,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.store = store
        self.state = state
        self.now = now
    }

    public func recordDeletion(_ id: UUID, at millis: Int64? = nil) {
        let ts = millis ?? now().cloudMillis
        state.update {
            $0.pendingSnippetDeletes[id] = ts
            $0.uploadedSnippets[id] = nil
            $0.rejectedSnippets[id] = nil
        }
    }

    @discardableResult
    public func run() async throws -> SnippetsSyncReport {
        var report = SnippetsSyncReport()
        try await push(&report)
        do {
            try await pull(&report, rebuild: false)
        } catch CloudClientError.api(let error) where error.code == "cursor_expired" {
            state.update { $0.snippetsCursor = 0 }
            try await pull(&report, rebuild: true)
        }
        return report
    }

    func push(_ report: inout SnippetsSyncReport) async throws {
        let snapshot = state.state
        let localEntries = store.entries
        let localIDs = Set(localEntries.map(\.id))

        var pendingDeletes = snapshot.pendingSnippetDeletes
        // Also detect entries previously uploaded that were removed without explicit `recordDeletion`.
        for (uploadedID, _) in snapshot.uploadedSnippets where !localIDs.contains(uploadedID) && pendingDeletes[uploadedID] == nil {
            pendingDeletes[uploadedID] = now().cloudMillis
        }

        var ops: [(SnippetOperation, UUID, String?)] = pendingDeletes
            .sorted { $0.value < $1.value }
            .map { (.delete($0.key, at: Date(cloudMillis: $0.value)), $0.key, nil) }

        for entry in localEntries {
            let remote = Self.remote(entry)
            let print = Self.fingerprint(remote)
            if snapshot.uploadedSnippets[entry.id] == print { continue }
            if let rejected = snapshot.rejectedSnippets[entry.id], rejected.hasPrefix(print + "|") {
                continue
            }
            ops.append((.upsert(remote), entry.id, print))
        }

        var start = 0
        while start < ops.count {
            let batch = Array(ops[start..<min(start + Self.batchSize, ops.count)])
            start += Self.batchSize
            let response = try await client.push("snippets", batch.map(\.0), result: SnippetPushResult.self)
            guard response.results.count == batch.count else {
                throw CloudClientError.invalidResponse
            }
            for ((op, id, print), result) in zip(batch, response.results) {
                applyPushResult(result, op: op, id: id, print: print, report: &report)
            }
        }
    }

    private func applyPushResult(
        _ result: SnippetPushResult,
        op: SnippetOperation,
        id: UUID,
        print: String?,
        report: inout SnippetsSyncReport
    ) {
        switch result.status {
        case "applied":
            if op.op == "delete" {
                report.deleted += 1
                store.removeIfPresent(id)
                state.update {
                    $0.pendingSnippetDeletes[id] = nil
                    $0.uploadedSnippets[id] = nil
                    $0.rejectedSnippets[id] = nil
                }
            } else {
                report.pushed += 1
                if let server = result.entry {
                    store.forceOverwriteWithServer(server)
                    let serverPrint = Self.fingerprint(Self.normalizedForFingerprint(server))
                    state.update {
                        $0.uploadedSnippets[id] = serverPrint
                        $0.pendingSnippetDeletes[id] = nil
                        $0.rejectedSnippets[id] = nil
                    }
                } else if let print {
                    state.update {
                        $0.uploadedSnippets[id] = print
                        $0.pendingSnippetDeletes[id] = nil
                        $0.rejectedSnippets[id] = nil
                    }
                }
            }
        case "ignored":
            report.ignored += 1
            if let server = result.entry {
                store.forceOverwriteWithServer(server)
                if server.deleted == true || server.deletedAt != nil {
                    state.update {
                        $0.uploadedSnippets[id] = nil
                        $0.pendingSnippetDeletes[id] = nil
                        $0.rejectedSnippets[id] = nil
                    }
                } else {
                    let serverPrint = Self.fingerprint(Self.normalizedForFingerprint(server))
                    state.update {
                        $0.uploadedSnippets[id] = serverPrint
                        $0.pendingSnippetDeletes[id] = nil
                        $0.rejectedSnippets[id] = nil
                    }
                }
            } else {
                state.update { $0.pendingSnippetDeletes[id] = nil }
            }
        case "not_found":
            store.removeIfPresent(id)
            state.update {
                $0.pendingSnippetDeletes[id] = nil
                $0.uploadedSnippets[id] = nil
                $0.rejectedSnippets[id] = nil
            }
        case "rejected":
            let reason = result.error ?? "rejected"
            report.rejected.append(reason)
            if let print {
                state.update { $0.rejectedSnippets[id] = "\(print)|\(reason)" }
            } else {
                state.update { $0.pendingSnippetDeletes[id] = nil }
            }
        default:
            break
        }
    }

    func pull(_ report: inout SnippetsSyncReport, rebuild: Bool) async throws {
        var cursor = state.state.snippetsCursor
        var seenActive = Set<UUID>()
        while true {
            let page = try await client.pull("snippets", cursor: cursor, limit: Self.pageSize, as: RemoteSnippetEntry.self)
            for change in page.changes {
                if let id = UUID(uuidString: change.id) {
                    let isDeleted = change.deleted == true || change.deletedAt != nil
                    if !isDeleted { seenActive.insert(id) }
                    _ = store.applyServer(change)
                    state.update {
                        if isDeleted {
                            $0.uploadedSnippets[id] = nil
                        } else if let current = store.entry(id) {
                            $0.uploadedSnippets[id] = Self.fingerprint(Self.remote(current))
                        }
                        $0.rejectedSnippets[id] = nil
                    }
                }
            }
            report.pulled += page.changes.count
            cursor = page.cursor
            state.update { $0.snippetsCursor = cursor }
            if !page.hasMore || page.changes.isEmpty { break }
        }
        if rebuild {
            let snapshot = state.state
            for (uploadedID, _) in snapshot.uploadedSnippets where !seenActive.contains(uploadedID) {
                store.removeIfPresent(uploadedID)
                state.update { $0.uploadedSnippets[uploadedID] = nil }
            }
        }
    }

    public static func remote(_ entry: SnippetEntry) -> RemoteSnippetEntry {
        RemoteSnippetEntry(
            id: entry.id.uuidString.lowercased(),
            triggerCode: entry.triggerCode,
            content: entry.content,
            sortOrder: entry.sortOrder,
            createdAt: entry.createdAt.cloudMillis,
            updatedAt: entry.updatedAt.cloudMillis
        )
    }

    private static func normalizedForFingerprint(_ server: RemoteSnippetEntry) -> RemoteSnippetEntry {
        RemoteSnippetEntry(
            id: server.id.lowercased(),
            triggerCode: server.triggerCode,
            content: server.content,
            sortOrder: server.sortOrder,
            createdAt: server.createdAt,
            updatedAt: server.updatedAt
        )
    }

    static func fingerprint(_ remote: RemoteSnippetEntry) -> String {
        let data = (try? CloudJSON.encoder().encode(remote)) ?? Data()
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
