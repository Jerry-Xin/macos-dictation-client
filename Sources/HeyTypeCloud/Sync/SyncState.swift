import Foundation

/// Per-account sync bookkeeping in `Sync/<user_id>/state.json`, so a second account never sees
/// the cursors, queues or remote IDs of the first.
public struct SyncState: Codable, Sendable, Equatable {
    public struct TermLink: Codable, Sendable, Equatable {
        public var termID: String
        /// The spelling and enabled flag the server last confirmed.
        public var term: String
        public var enabled: Bool
    }

    public var dictionaryCursor: Int64 = 0
    /// Local entry ID → server term.
    public var links: [UUID: TermLink] = [:]
    /// Local entries the server rejected, with the rejected spelling (not resent until edited).
    public var rejected: [UUID: String] = [:]

    public var historyCursor: Int64 = 0
    /// Local record ID → fingerprint of the content last uploaded.
    public var uploaded: [UUID: String] = [:]
    /// Records the user deleted on this device that still need a `delete` push (ID → time).
    public var pendingHistoryDeletes: [UUID: Int64] = [:]
    /// Set after rebuilding an unreadable local history archive so the next pull from cursor 0
    /// also restores this device's own cloud-backed text records.
    public var restoreOwnHistoryOnNextPull: Bool = false

    public var snippetsCursor: Int64 = 0
    /// Snippet ID → fingerprint of the content last confirmed by the server.
    public var uploadedSnippets: [UUID: String] = [:]
    /// Snippets deleted locally that still need a `delete` push (ID → Unix ms).
    public var pendingSnippetDeletes: [UUID: Int64] = [:]
    /// Snippets rejected by the server (`id → fingerprint|reason`), skipped until edited locally.
    public var rejectedSnippets: [UUID: String] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case dictionaryCursor, links, rejected
        case historyCursor, uploaded, pendingHistoryDeletes, restoreOwnHistoryOnNextPull
        case snippetsCursor, uploadedSnippets, pendingSnippetDeletes, rejectedSnippets
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dictionaryCursor = (try? c.decodeIfPresent(Int64.self, forKey: .dictionaryCursor)) ?? 0
        links = (try? c.decodeIfPresent([UUID: TermLink].self, forKey: .links)) ?? [:]
        rejected = (try? c.decodeIfPresent([UUID: String].self, forKey: .rejected)) ?? [:]
        historyCursor = (try? c.decodeIfPresent(Int64.self, forKey: .historyCursor)) ?? 0
        uploaded = (try? c.decodeIfPresent([UUID: String].self, forKey: .uploaded)) ?? [:]
        pendingHistoryDeletes = (try? c.decodeIfPresent([UUID: Int64].self, forKey: .pendingHistoryDeletes)) ?? [:]
        restoreOwnHistoryOnNextPull = (try? c.decodeIfPresent(Bool.self, forKey: .restoreOwnHistoryOnNextPull)) ?? false
        snippetsCursor = (try? c.decodeIfPresent(Int64.self, forKey: .snippetsCursor)) ?? 0
        uploadedSnippets = (try? c.decodeIfPresent([UUID: String].self, forKey: .uploadedSnippets)) ?? [:]
        pendingSnippetDeletes = (try? c.decodeIfPresent([UUID: Int64].self, forKey: .pendingSnippetDeletes)) ?? [:]
        rejectedSnippets = (try? c.decodeIfPresent([UUID: String].self, forKey: .rejectedSnippets)) ?? [:]
    }

    public func localID(forTerm termID: String) -> UUID? {
        links.first { $0.value.termID == termID }?.key
    }
}

/// Loads and saves `SyncState` for one account.
public final class SyncStateStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private var cached: SyncState

    /// - Parameter root: the platform's `Sync` directory; the account gets its own subdirectory.
    public init(root: URL, userID: String) {
        let safe = userID.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        url = root.appendingPathComponent(safe.isEmpty ? "unknown" : safe, isDirectory: true)
            .appendingPathComponent("state.json")
        cached = PrivateFile.read(SyncState.self, from: url) ?? SyncState()
    }

    public var state: SyncState { lock.withLock { cached } }

    public func update(_ body: (inout SyncState) -> Void) {
        let data: Data? = lock.withLock {
            body(&cached)
            return try? JSONEncoder().encode(cached)
        }
        if let data { try? PrivateFile.write(data, to: url) }
    }

    /// Removes the account's sync directory (local copies are handled by the caller).
    public func erase() {
        lock.withLock { cached = SyncState() }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
