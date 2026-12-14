import Darwin
import DictationContracts
import Foundation

/// Serialized file operations only. The app submits these from its history
/// worker, keeping database, Secure Enclave and audio work off the UI thread.
public final class LocalHistory: @unchecked Sendable {
    private let legacyFile: URL?
    private let device: DeviceAgreement
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private let manager = FileManager.default

    public convenience init(fileURL: URL? = nil) {
        let legacy = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("Voice Draft", isDirectory: true).appendingPathComponent("history.json")
        self.init(fileURL: legacy, device: .hardware)
    }

    init(fileURL: URL?, device: DeviceAgreement, now: @Sendable @escaping () -> Date = { Date() }) {
        self.now = now
        self.legacyFile = fileURL
        self.device = device
    }

    private var directory: URL? {
        legacyFile?.deletingPathExtension().appendingPathExtension("archive")
    }

    public var sizeOnDisk: Int64 {
        lock.withLock {
            guard let directory, (try? validate(directory)) == true,
                  let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            else { return 0 }
            return files.reduce(Int64(0)) {
                $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
    }

    private func validate(_ folder: URL) throws -> Bool {
        var info = stat()
        if lstat(folder.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw HistoryStoreError.storage
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0 else { throw HistoryStoreError.storage }
        return true
    }

    private func database(create: Bool) throws -> HistoryDatabase? {
        guard let directory else { throw HistoryStoreError.storage }
        if try !validate(directory) {
            guard create else { return nil }
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            guard try validate(directory) else { throw HistoryStoreError.storage }
        }
        return try HistoryDatabase(directory: directory, device: device)
    }

    private func clear() throws {
        guard let directory, let legacyFile else { throw HistoryStoreError.storage }
        if try validate(directory) {
            // Remove only managed history files, even if a user has copied
            // unrelated data into the private archive directory.
            let managed: Set<String> = ["history.sqlite", "history.sqlite-journal",
                                        "history.sqlite-shm", "history.sqlite-wal"]
            for name in try manager.contentsOfDirectory(atPath: directory.path)
                where managed.contains(name) || (name.hasSuffix(".flac.enc") && UUID(uuidString: String(name.dropLast(9))) != nil) {
                try unlinkFile(directory.appendingPathComponent(name))
            }
            if rmdir(directory.path) != 0 && errno != ENOTEMPTY { throw HistoryStoreError.storage }
        }
        try unlinkFile(legacyFile)
    }

    private func unlinkFile(_ url: URL) throws {
        if unlink(url.path) == -1 && errno != ENOENT { throw HistoryStoreError.storage }
    }

    private func retained(_ entries: [HistoryEntry], _ retention: HistoryRetention) -> [HistoryEntry] {
        let now = self.now()
        var rows = entries.filter { $0.status != .cancelled && now.timeIntervalSince($0.date) <= retention.seconds }
        let ids = Set(rows.map(\.id))
        for i in rows.indices {
            if let group = rows[i].submission,
               !group.entryIDs.contains(rows[i].id) || !ids.isSuperset(of: group.entryIDs) {
                rows[i].submission = nil
            }
        }
        return rows.sorted { $0.date > $1.date }
    }

    /// The plaintext source is removed only after a verified transaction.
    /// If interrupted, replay is idempotent as long as the UUIDs and original
    /// records agree. A conflicting source is retained for recovery.
    private func migrateIfNeeded(_ db: HistoryDatabase) throws -> [UUID: HistoryEntry] {
        var existing = try db.entries()
        guard let file = legacyFile, manager.fileExists(atPath: file.path) else { return existing }
        do {
            let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink != true else { throw HistoryStoreError.migration }
            let legacy = try JSONDecoder().decode([HistoryEntry].self, from: Data(contentsOf: file))
            var ids = Set<UUID>()
            var merged = existing
            for entry in legacy {
                guard ids.insert(entry.id).inserted, !entry.hasAudio,
                      entry.status == .success, entry.submission == nil, entry.attempts.isEmpty,
                      (0...86_400).contains(entry.audioDuration),
                      (Date.distantPast...Date.distantFuture).contains(entry.date),
                      existing[entry.id] == nil || existing[entry.id] == entry else { throw HistoryStoreError.migration }
                merged[entry.id] = entry
            }
            _ = try db.replace(Array(merged.values), previous: existing, audio: [:], verify: true)
            existing = try db.entries()
            guard existing.count == merged.count, legacy.allSatisfy({ existing[$0.id] == $0 }) else {
                throw HistoryStoreError.migration
            }
            try unlinkFile(file)
            return existing
        } catch { throw HistoryStoreError.migration }
    }

    public func load(retention: HistoryRetention) throws -> [HistoryEntry] {
        try lock.withLock {
            if retention == .disabled {
                try clear()
                return []
            }
            let legacyExists = legacyFile.map { manager.fileExists(atPath: $0.path) } == true
            guard let db = try database(create: legacyExists) else { return [] }
            let existing = try migrateIfNeeded(db)
            let kept = retained(Array(existing.values), retention)
            return try db.replace(kept, previous: existing, audio: [:])
        }
    }

    @discardableResult
    public func save(_ entries: [HistoryEntry], retention: HistoryRetention,
                     audio: [UUID: Data] = [:]) throws -> [HistoryEntry] {
        try lock.withLock {
            if retention == .disabled {
                try clear()
                return []
            }
            let rows = retained(entries, retention)
            guard let db = try database(create: !rows.isEmpty) else { return [] }
            let existing = try migrateIfNeeded(db)
            return try db.replace(rows, previous: existing, audio: audio)
        }
    }

    public func wav(for id: UUID) throws -> Data {
        try lock.withLock {
            guard let db = try database(create: false) else { throw HistoryStoreError.audio }
            return try db.wav(for: id)
        }
    }

    public func export(_ entries: [HistoryEntry], to directory: URL) throws {
        try lock.withLock {
            guard let db = try database(create: false), !entries.isEmpty else { throw HistoryStoreError.storage }
            let available = try db.entries()
            // Do not export an outdated preview after removal or a change of selection.
            guard entries.allSatisfy({ available[$0.id] == $0 }) else { throw HistoryStoreError.storage }
            try HistoryExport.write(entries, to: directory, database: db)
        }
    }
}
