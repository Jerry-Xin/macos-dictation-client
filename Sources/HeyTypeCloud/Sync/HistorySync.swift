import DictationContracts
import Foundation

/// The platform history the sync reads and writes. Records of other devices are read-only copies.
public protocol HistorySyncStore: Sendable {
    /// Records made on this device, newest first.
    func localEntries() async throws -> [HistoryEntry]
    /// Inserts or replaces copies of other devices' records (`hasAudio == false`).
    func saveRemote(_ entries: [HistoryEntry]) async throws
    func deleteRemote(_ ids: [UUID]) async throws
    /// Removes every copy of other devices' records.
    func removeAllRemote() async throws
}

public struct HistorySyncReport: Sendable, Equatable {
    public var uploaded = 0
    public var deleted = 0
    public var pulled = 0
    public var removed = 0
    /// Remote records that could not be decoded and were skipped (event `remoteDecodeSkipped`).
    public var skipped = 0
    public init() {}
}

/// Uploads this device's records and pulls the others' (Mac design 7.4). Runs only while the
/// account is signed in and this device has history sync on.
public struct HistorySync: Sendable {
    public static let batchSize = 200
    public static let maxAttemptsBytes = 64 * 1024

    let client: CloudClient
    let store: any HistorySyncStore
    let state: SyncStateStore
    let deviceID: UUID
    let fallbackProvider: ProviderID
    let now: @Sendable () -> Date

    public init(client: CloudClient, store: any HistorySyncStore, state: SyncStateStore, deviceID: UUID,
                fallbackProvider: ProviderID = .google, now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.store = store
        self.state = state
        self.deviceID = deviceID
        self.fallbackProvider = fallbackProvider
        self.now = now
    }

    // MARK: Switching

    /// Turns sync on for this device (the `history_sync` consent must already be granted) and
    /// uploads every local record on the next run.
    public func enable(restoreOwnHistory: Bool = false) async throws {
        try await client.setHistorySync(true)
        state.update {
            $0.uploaded = [:]
            $0.historyCursor = 0
            $0.restoreOwnHistoryOnNextPull = restoreOwnHistory
        }
    }

    /// Marks the sync state so the next sync pass pulls the full cloud history from cursor 0,
    /// including text records originally uploaded by this device (e.g. after rebuilding an
    /// unreadable local Secure Enclave archive on a migrated or re-signed machine).
    public func prepareArchiveRestore() {
        state.update {
            $0.uploaded = [:]
            $0.historyCursor = 0
            $0.restoreOwnHistoryOnNextPull = true
        }
    }

    /// Turns sync off: the server deletes this device's cloud history; pulling stops too.
    /// - Parameter removeOtherDevices: also delete local copies of other devices' records (default).
    public func disable(removeOtherDevices: Bool = true) async throws {
        try await client.setHistorySync(false)
        try await stopped(removeOtherDevices: removeOtherDevices)
    }

    /// Local cleanup after sync stopped (also used for `409 sync_disabled`).
    public func stopped(removeOtherDevices: Bool) async throws {
        if removeOtherDevices { try await store.removeAllRemote() }
        state.update {
            $0.uploaded = [:]
            $0.pendingHistoryDeletes = [:]
            $0.historyCursor = 0
            $0.restoreOwnHistoryOnNextPull = false
        }
    }

    /// The user deleted a local record. Retention cleanup must not call this (the cloud keeps its own
    /// retention period).
    public func recordDeletion(_ id: UUID) {
        state.update {
            guard $0.uploaded[id] != nil else { return }
            $0.pendingHistoryDeletes[id] = now().cloudMillis
            $0.uploaded[id] = nil
        }
    }

    // MARK: Run

    @discardableResult
    public func run() async throws -> HistorySyncReport {
        var report = HistorySyncReport()
        do {
            try await push(&report)
            try await pull(&report)
        } catch CloudClientError.api(let error) where error.code == "sync_disabled" {
            await client.account.setHistorySync(false)
            try await stopped(removeOtherDevices: false)
            throw CloudClientError.api(error)
        } catch CloudClientError.api(let error) where error.code == "cursor_expired" {
            state.update { $0.historyCursor = 0 }
            try await pull(&report)
        }
        return report
    }

    func push(_ report: inout HistorySyncReport) async throws {
        let current = state.state
        var ops: [(HistoryOperation, UUID, String?)] = current.pendingHistoryDeletes
            .sorted { $0.value < $1.value }
            .map { (.delete($0.key, at: Date(cloudMillis: $0.value)), $0.key, nil) }
        let local = try await store.localEntries()
        for entry in local where entry.status != .processing && !entry.isRemote(localDevice: deviceID) {
            let remote = Self.remote(entry, device: deviceID)
            let print = Self.fingerprint(remote)
            if current.uploaded[entry.id] != print { ops.append((.upsert(remote), entry.id, print)) }
        }
        var start = 0
        while start < ops.count {
            let batch = Array(ops[start..<min(start + Self.batchSize, ops.count)])
            start += Self.batchSize
            let response = try await client.push("history", batch.map(\.0), result: HistoryPushResult.self)
            state.update { s in
                for (op, id, print) in batch {
                    if op.op == "delete" { s.pendingHistoryDeletes[id] = nil } else { s.uploaded[id] = print }
                }
            }
            report.uploaded += batch.filter { $0.0.op == "upsert" }.count
            report.deleted += batch.filter { $0.0.op == "delete" }.count
            _ = response
        }
    }

    func pull(_ report: inout HistorySyncReport) async throws {
        let includeOwnDevice = state.state.restoreOwnHistoryOnNextPull
        var cursor = includeOwnDevice ? 0 : state.state.historyCursor
        while true {
            let page = try await client.pull("history", cursor: cursor, limit: 500, as: LossyRemoteHistory.self)
            var upserts: [HistoryEntry] = [], deletions: [UUID] = []
            var restoredOwnPrints: [UUID: String] = [:]
            var deletedOwnIDs: [UUID] = []
            for change in page.changes {
                guard let remote = change.value else { report.skipped += 1; continue }
                let isOwnDevice = remote.deviceId.lowercased() == deviceID.uuidString.lowercased()
                if isOwnDevice && !includeOwnDevice { continue }
                if remote.deleted == true {
                    if let id = UUID(uuidString: remote.id) {
                        deletions.append(id)
                        if isOwnDevice { deletedOwnIDs.append(id) }
                    }
                    continue
                }
                guard let entry = Self.local(remote, fallbackProvider: fallbackProvider) else { report.skipped += 1; continue }
                upserts.append(entry)
                if isOwnDevice {
                    restoredOwnPrints[entry.id] = Self.fingerprint(Self.remote(entry, device: deviceID))
                }
            }
            if !deletions.isEmpty { try await store.deleteRemote(deletions) }
            if !upserts.isEmpty { try await store.saveRemote(upserts) }
            report.pulled += upserts.count
            report.removed += deletions.count
            cursor = page.cursor
            let finished = !page.hasMore || page.changes.isEmpty
            state.update { s in
                for (id, print) in restoredOwnPrints { s.uploaded[id] = print }
                for id in deletedOwnIDs { s.uploaded[id] = nil }
                s.historyCursor = cursor
                if finished && includeOwnDevice {
                    s.restoreOwnHistoryOnNextPull = false
                }
            }
            if finished { break }
        }
    }

    // MARK: Mapping

    static func attemptsEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = .sortedKeys
        return encoder
    }

    static func attemptsDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }

    /// `attempts` as a JSON string (dates in Unix milliseconds on both platforms), at most 64 KB:
    /// the oldest attempts are dropped first if a record grew past the limit.
    static func encodeAttempts(_ attempts: [HistoryAttempt]) -> String {
        var kept = attempts
        while true {
            let json = (try? attemptsEncoder().encode(kept)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            if json.utf8.count <= maxAttemptsBytes || kept.isEmpty { return kept.isEmpty ? "[]" : json }
            kept.removeFirst()
        }
    }

    public static func remote(_ entry: HistoryEntry, device: UUID) -> RemoteHistoryEntry {
        let route = entry.attempts.last(where: { $0.route != nil })?.route ?? .byok
        let updated = max(entry.updatedAt ?? entry.date, entry.attempts.map(\.date).max() ?? entry.date)
        return RemoteHistoryEntry(
            id: entry.id.uuidString.lowercased(), deviceId: (entry.deviceID ?? device).uuidString.lowercased(),
            createdAt: entry.date.cloudMillis, updatedAt: updated.cloudMillis,
            mode: entry.mode.rawValue, status: entry.status.rawValue, route: route.rawValue,
            provider: entry.provider.rawValue, appName: entry.appName,
            audioMs: Int64((entry.audioDuration * 1000).rounded()), text: entry.text,
            finalText: entry.submission?.text, attempts: encodeAttempts(entry.attempts))
    }

    public static func local(_ remote: RemoteHistoryEntry, fallbackProvider: ProviderID) -> HistoryEntry? {
        guard let id = UUID(uuidString: remote.id), let device = UUID(uuidString: remote.deviceId),
              let mode = DictationMode(rawValue: remote.mode) else { return nil }
        let status = HistoryStatus(rawValue: remote.status) ?? .success
        let provider = remote.provider.flatMap(ProviderID.init(rawValue:)) ?? fallbackProvider
        var entry = HistoryEntry(id: id, date: Date(cloudMillis: remote.createdAt), mode: mode, provider: provider,
                                 appName: remote.appName, text: remote.text,
                                 audioDuration: TimeInterval(remote.audioMs ?? 0) / 1000, status: status, hasAudio: false)
        if let json = remote.attempts, var attempts = try? attemptsDecoder().decode([HistoryAttempt].self, from: Data(json.utf8)) {
            if let route = remote.route.flatMap(ServiceRoute.init(rawValue:)), route != .byok {
                for i in attempts.indices where attempts[i].route == nil { attempts[i].route = route }
            }
            entry.attempts = attempts
        }
        if let final = remote.finalText {
            entry.submission = HistorySubmission(entryIDs: [id], text: final, action: "synced")
        }
        entry.deviceID = device
        entry.updatedAt = Date(cloudMillis: remote.updatedAt)
        return entry
    }

    /// Stable FNV-1a fingerprint of the uploaded content.
    static func fingerprint(_ remote: RemoteHistoryEntry) -> String {
        let data = (try? CloudJSON.encoder().encode(remote)) ?? Data()
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}

/// Decodes one pulled record, or `nil` when it does not decode (skipped, never fatal).
public struct LossyRemoteHistory: Decodable, Sendable {
    public let value: RemoteHistoryEntry?
    public init(from decoder: Decoder) throws {
        value = try? RemoteHistoryEntry(from: decoder)
    }
}
