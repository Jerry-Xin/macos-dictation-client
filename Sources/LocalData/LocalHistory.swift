import Darwin
import DictationContracts
import Foundation

@MainActor public struct LocalHistory {
    private let fileURL: URL?

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first?.appendingPathComponent("Voice Draft", isDirectory: true)
            .appendingPathComponent("history.json")
    }

    public func load(retention: HistoryRetention) throws -> [HistoryEntry] {
        let file = try historyFile()
        if retention == .disabled {
            try remove(file)
            return []
        }

        let entries: [HistoryEntry]
        do {
            let data = try Data(contentsOf: file)
            entries = try JSONDecoder().decode([HistoryEntry].self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        } catch {
            throw HistoryStoreError.read(error)
        }

        let kept = retainedEntries(entries, retention: retention)
        if kept.count != entries.count {
            try write(kept, to: file)
        }
        return kept
    }

    @discardableResult
    public func save(_ entries: [HistoryEntry], retention: HistoryRetention) throws -> [HistoryEntry] {
        let kept = retainedEntries(entries, retention: retention)
        try write(kept, to: historyFile())
        return kept
    }

    private func retainedEntries(_ entries: [HistoryEntry], retention: HistoryRetention) -> [HistoryEntry] {
        let days: TimeInterval
        switch retention {
        case .disabled: return []
        case .forever: return entries.sorted { $0.date > $1.date }
        case .days30: days = 30
        case .days7: days = 7
        case .day1: days = 1
        }
        let cutoff = Date().addingTimeInterval(-days * 86_400)
        return entries.filter { $0.date >= cutoff }.sorted { $0.date > $1.date }
    }

    private func historyFile() throws -> URL {
        guard let fileURL else { throw HistoryStoreError.directoryUnavailable }
        return fileURL
    }

    private func write(_ entries: [HistoryEntry], to file: URL) throws {
        guard !entries.isEmpty else {
            try remove(file)
            return
        }
        do {
            let data = try JSONEncoder().encode(entries)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: file, options: .atomic)
        } catch {
            throw HistoryStoreError.write(error)
        }
    }

    private func remove(_ file: URL) throws {
        try file.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw HistoryStoreError.directoryUnavailable }
            if unlink(path) == -1, errno != ENOENT {
                throw HistoryStoreError.remove(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            }
        }
    }
}

private enum HistoryStoreError: LocalizedError {
    case directoryUnavailable
    case read(any Error), write(any Error), remove(any Error)

    var errorDescription: String? {
        switch self {
        case .directoryUnavailable: "找不到听写历史的本地目录。"
        case .read: "无法读取本地听写历史。"
        case .write: "无法保存本地听写历史。"
        case .remove: "无法删除本地听写历史。"
        }
    }
}
