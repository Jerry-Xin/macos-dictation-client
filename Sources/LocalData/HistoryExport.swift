import DictationContracts
import Foundation

/// A shared final draft is written once, on its own line. A recording never
/// claims a group's joint draft as its own training label.
enum HistoryExport {
    private struct Recording: Encodable {
        let type = "recording"
        let id: UUID
        let date: Date
        let audio: String?
        let duration: TimeInterval
        let mode: DictationMode
        let provider: ProviderID
        let models: [String]
        let language: String?
        let target: String?
        let status: HistoryStatus
        let text: String
        let transcript: String?
        let confirmed: Bool
        let group: UUID?
        let finalText: String?
        let action: String?
    }

    private struct Group: Encodable {
        let type = "submission"
        let group: UUID
        let entryIDs: [UUID]
        let finalText: String
        let action: String
    }

    static func write(_ entries: [HistoryEntry], to directory: URL, database: HistoryDatabase) throws {
        let manager = FileManager.default
        let parent = directory.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".heytype-" + UUID().uuidString, isDirectory: true)
        guard !manager.fileExists(atPath: directory.path) else { throw HistoryStoreError.storage }
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        func writePrivate(_ bytes: Data, _ filename: String) throws {
            let url = staging.appendingPathComponent(filename)
            try bytes.write(to: url, options: .withoutOverwriting)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let ids = Set(entries.map(\.id))
            guard entries.count == ids.count else { throw HistoryStoreError.storage }
            var emitted = Set<UUID>()
            var manifest = Data()
            for entry in entries {
                let path = entry.hasAudio ? entry.id.uuidString + ".wav" : nil
                if let path { try writePrivate(database.wav(for: entry.id), path) }
                let final = entry.submission.flatMap { submission in
                    submission.entryIDs.contains(entry.id) && ids.isSuperset(of: submission.entryIDs) ? submission : nil
                }
                let group = (final?.entryIDs.count ?? 0) > 1 ? final?.entryIDs.first : nil
                let original = entry.original
                let row = Recording(
                    id: entry.id, date: entry.date, audio: path, duration: entry.audioDuration,
                    mode: original?.mode ?? entry.mode, provider: original?.provider ?? entry.provider,
                    models: original?.models ?? [], language: original?.language, target: original?.target,
                    status: entry.status, text: entry.text, transcript: original?.transcript,
                    confirmed: final != nil, group: group, finalText: group == nil ? final?.text : nil,
                    action: group == nil ? final?.action : nil)
                manifest.append(try encoder.encode(row))
                manifest.append(10)
                if let group, let final, emitted.insert(group).inserted {
                    manifest.append(try encoder.encode(Group(group: group, entryIDs: final.entryIDs,
                                                            finalText: final.text, action: final.action)))
                    manifest.append(10)
                }
            }
            try writePrivate(manifest, "manifest.jsonl")
            try manager.moveItem(at: staging, to: directory)
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
    }
}
