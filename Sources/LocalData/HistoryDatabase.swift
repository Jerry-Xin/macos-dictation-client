import CryptoKit
import Darwin
import DictationContracts
import Foundation
import SQLite3

enum HistoryStoreError: LocalizedError {
    case storage, damaged, unavailable, audio, migration

    var errorDescription: String? {
        switch self {
        case .storage: "无法保存本机历史，请检查目录权限和可用空间。"
        case .damaged: "历史记录未通过完整性校验，已停止覆盖。"
        case .unavailable: "无法解密本机历史，请解锁 Mac 后重试。"
        case .audio: "无法读取这段录音，文件可能已损坏或删除。"
        case .migration: "旧历史导入未完成，原始文件已保留。"
        }
    }
}

/// Only random identifiers, schema metadata and device-bound key material
/// are visible to SQLite. Both the content type and ID are authenticated.
final class HistoryDatabase {
    private let connection: OpaquePointer
    private let directory: URL
    private let key: SymmetricKey
    private let context = "com.jerryxin.voicedraft/history/v1/"

    init(directory: URL, device: DeviceAgreement) throws {
        self.directory = directory
        // SQLite rejects symlinks anywhere in the path under NOFOLLOW, even
        // the system's /var -> /private/var. Only canonicalize the parent.
        guard let parent = realpath(directory.path, nil) else { throw HistoryStoreError.storage }
        defer { free(parent) }
        let path = String(cString: parent) + "/history.sqlite"
        // Restrict both directory and individual files, also on upgrade.
        let fd = Darwin.open(path, O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC | O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { throw HistoryStoreError.storage }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0 || fchmod(fd, 0o600) == 0
        else { throw HistoryStoreError.storage }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw HistoryStoreError.storage
        }
        connection = handle
        do {
            sqlite3_busy_timeout(handle, 3000)
            try Self.execute(handle, """
                PRAGMA secure_delete=ON;
                PRAGMA synchronous=FULL;
                CREATE TABLE IF NOT EXISTS identity (
                    id INTEGER PRIMARY KEY CHECK (id=1), device BLOB NOT NULL, peer BLOB NOT NULL
                );
                CREATE TABLE IF NOT EXISTS entries (
                    id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL
                );
                CREATE TABLE IF NOT EXISTS entry_summaries (
                    id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL
                );
                CREATE TRIGGER IF NOT EXISTS invalidate_summary_insert AFTER INSERT ON entries
                    BEGIN DELETE FROM entry_summaries WHERE id=NEW.id; END;
                CREATE TRIGGER IF NOT EXISTS invalidate_summary_update AFTER UPDATE ON entries
                    BEGIN DELETE FROM entry_summaries WHERE id=OLD.id; END;
                CREATE TRIGGER IF NOT EXISTS invalidate_summary_delete AFTER DELETE ON entries
                    BEGIN DELETE FROM entry_summaries WHERE id=OLD.id; END;
                """)
            key = try Self.unlock(handle, device: device, context: context)
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    deinit { sqlite3_close(connection) }

    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw HistoryStoreError.storage }
    }

    private static func statement<T>(_ db: OpaquePointer, _ sql: String,
                                     _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw HistoryStoreError.storage
        }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    private static func blob(_ stmt: OpaquePointer, _ column: Int32) throws -> Data {
        guard let bytes = sqlite3_column_blob(stmt, column) else { throw HistoryStoreError.damaged }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column)))
    }

    private static func bind(_ data: Data, _ stmt: OpaquePointer, _ column: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard let length = Int32(exactly: data.count) else { throw HistoryStoreError.storage }
        let code = data.withUnsafeBytes {
            sqlite3_bind_blob(stmt, column, $0.baseAddress, length, transient)
        }
        guard code == SQLITE_OK else { throw HistoryStoreError.storage }
    }

    private static func unlock(_ db: OpaquePointer, device: DeviceAgreement,
                               context: String) throws -> SymmetricKey {
        let pair: (Data, Data)? = try statement(db, "SELECT device, peer FROM identity WHERE id=1") { stmt in
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: return try (blob(stmt, 0), blob(stmt, 1))
            case SQLITE_DONE: return nil
            default: throw HistoryStoreError.storage
            }
        }
        let peer: DeviceAgreement.Peer
        let agreement: DeviceAgreement.Result
        do {
            if let pair {
                peer = try DeviceAgreement.Peer(x963Representation: pair.1)
            } else {
                peer = P256.KeyAgreement.PrivateKey().publicKey
            }
            agreement = try device.agree(pair?.0, peer)
        } catch { throw HistoryStoreError.unavailable }
        if pair == nil {
            try statement(db, "INSERT INTO identity VALUES(1, ?, ?)") { stmt in
                try bind(agreement.representation, stmt, 1)
                try bind(peer.x963Representation, stmt, 2)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw HistoryStoreError.storage }
            }
        }
        return agreement.secret.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: peer.x963Representation, sharedInfo: Data(context.utf8), outputByteCount: 32
        )
    }

    private func seal(_ plain: Data, kind: String, id: UUID) throws -> Data {
        let aad = Data((context + kind + "/" + id.uuidString).utf8)
        guard let sealed = try AES.GCM.seal(plain, using: key, authenticating: aad).combined
        else { throw HistoryStoreError.storage }
        return sealed
    }

    private func open(_ sealed: Data, kind: String, id: UUID) throws -> Data {
        let aad = Data((context + kind + "/" + id.uuidString).utf8)
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: aad)
        } catch { throw HistoryStoreError.damaged }
    }

    private func writeSummary(_ row: HistoryEntry) throws -> HistorySummary {
        let summary = HistorySummary(row)
        let sealed = try seal(JSONEncoder().encode(summary), kind: "summary", id: row.id)
        try Self.statement(connection, "INSERT OR REPLACE INTO entry_summaries VALUES('\(row.id.uuidString)', ?)") { stmt in
            try Self.bind(sealed, stmt, 1)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw HistoryStoreError.storage }
        }
        return summary
    }

    /// Older builds have no summaries. Backfill in a single transaction, keeping
    /// only one decrypted full record at a time. Old writers invalidate the index.
    func summaries() throws -> [HistorySummary] {
        var result = [HistorySummary]()
        var missing = [UUID]()
        try Self.execute(connection, "BEGIN IMMEDIATE")
        do {
            try Self.statement(connection, """
                SELECT e.id, s.payload FROM entries e LEFT JOIN entry_summaries s ON e.id=s.id
                """) { stmt in
                while true {
                    switch sqlite3_step(stmt) {
                    case SQLITE_DONE: return
                    case SQLITE_ROW:
                        guard sqlite3_column_bytes(stmt, 0) == 36, let raw = sqlite3_column_text(stmt, 0),
                              let id = UUID(uuidString: String(cString: raw)), id.uuidString == String(cString: raw)
                        else { throw HistoryStoreError.damaged }
                        if sqlite3_column_type(stmt, 1) == SQLITE_NULL {
                            missing.append(id)
                            continue
                        }
                        let bytes = try open(Self.blob(stmt, 1), kind: "summary", id: id)
                        let item = try JSONDecoder().decode(HistorySummary.self, from: bytes)
                        guard item.id == id else { throw HistoryStoreError.damaged }
                        result.append(item)
                    default: throw HistoryStoreError.storage
                    }
                }
            }
            for id in missing {
                guard let row = try entries(ids: [id])[id] else { throw HistoryStoreError.damaged }
                result.append(try writeSummary(row))
            }
            try Self.execute(connection, "COMMIT")
            return result
        } catch {
            try? Self.execute(connection, "ROLLBACK")
            throw error
        }
    }

    func entries(ids: [UUID]? = nil) throws -> [UUID: HistoryEntry] {
        if ids?.isEmpty == true { return [:] }
        var sql = "SELECT id, payload FROM entries"
        if let ids {
            // Only canonical UUIDs generated by Foundation can enter this expression.
            sql += " WHERE id IN (" + ids.map { "'\($0.uuidString)'" }.joined(separator: ",") + ")"
        }
        return try Self.statement(connection, sql) { stmt in
            var result = [UUID: HistoryEntry]()
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_DONE: return result
                case SQLITE_ROW:
                    guard sqlite3_column_bytes(stmt, 0) == 36, let raw = sqlite3_column_text(stmt, 0),
                          let id = UUID(uuidString: String(cString: raw)), id.uuidString == String(cString: raw) else { throw HistoryStoreError.damaged }
                    let plain = try open(Self.blob(stmt, 1), kind: "entry", id: id)
                    let entry = try JSONDecoder().decode(HistoryEntry.self, from: plain)
                    guard entry.id == id else { throw HistoryStoreError.damaged }
                    result[id] = entry
                default: throw HistoryStoreError.storage
                }
            }
        }
    }

    private func audioURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".flac.enc")
    }

    func hasRecording(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: audioURL(id).path)
    }

    func wav(for id: UUID) throws -> Data {
        do {
            let file = audioURL(id)
            let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
                  let size = attrs.fileSize, size <= 12 * 1_024 * 1_024 else { throw HistoryStoreError.audio }
            let audio = try open(Data(contentsOf: file), kind: "flac", id: id)
            return try HistoryAudio.wav(audio)
        } catch { throw HistoryStoreError.audio }
    }

    /// Immutable audio precedes its corresponding transaction. On failure
    /// discard only new recordings. On success reap obsolete recordings, also
    /// recovering from any interruption between the previous commit and GC.
    func replace(_ desired: [HistoryEntry], previous: [UUID: HistoryEntry],
                 audio: [UUID: Data], verify: Bool = false, partial: Bool = false) throws -> [HistoryEntry] {
        var rows = desired
        var created = [URL]()
        try Self.execute(connection, "BEGIN IMMEDIATE")
        do {
            let retained = Set(rows.map(\.id))
            guard retained.count == rows.count else { throw HistoryStoreError.damaged }
            for id in previous.keys where !retained.contains(id) {
                try Self.execute(connection, "DELETE FROM entries WHERE id = '\(id.uuidString)'")
            }

            for i in rows.indices {
                let id = rows[i].id
                let path = audioURL(id)
                if previous[id]?.hasAudio == true && FileManager.default.fileExists(atPath: path.path) {
                    rows[i].hasAudio = true
                } else if let wav = audio[id] {
                    let encrypted = try seal(HistoryAudio.flac(wav), kind: "flac", id: id)
                    try encrypted.write(to: path, options: .atomic)
                    created.append(path)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                    rows[i].hasAudio = true
                } else {
                    rows[i].hasAudio = false
                }
                guard previous[id] != rows[i] else { continue }
                let sealed = try seal(JSONEncoder().encode(rows[i]), kind: "entry", id: id)
                try Self.statement(connection, "INSERT OR REPLACE INTO entries VALUES('\(id.uuidString)', ?)") { stmt in
                    try Self.bind(sealed, stmt, 1)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw HistoryStoreError.storage }
                }
                _ = try writeSummary(rows[i])
            }
            if verify {
                let verified = try entries()
                guard rows.count == verified.count, rows.allSatisfy({ verified[$0.id] == $0 }) else {
                    throw HistoryStoreError.migration
                }
            }
            try Self.execute(connection, "COMMIT")
        } catch {
            try? Self.execute(connection, "ROLLBACK")
            for path in created { try? FileManager.default.removeItem(at: path) }
            throw error
        }
        if partial {
            // A page is never the retention boundary for unrelated recordings.
            for id in Set(previous.keys).subtracting(rows.map(\.id)) {
                if unlink(audioURL(id).path) != 0 && errno != ENOENT { throw HistoryStoreError.storage }
            }
        } else {
            try reapAudio(keeping: Set(rows.filter(\.hasAudio).map(\.id)))
        }
        return rows
    }

    func reapAudio(keeping retained: Set<UUID>) throws {
        let manager = FileManager.default
        for name in try manager.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".flac.enc") {
            guard let id = UUID(uuidString: String(name.dropLast(9))), !retained.contains(id) else { continue }
            if unlink(directory.appendingPathComponent(name).path) != 0 && errno != ENOENT { throw HistoryStoreError.storage }
        }
    }
}
