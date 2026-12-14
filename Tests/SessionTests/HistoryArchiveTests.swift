import CryptoKit
import DictationContracts
import Foundation
import SQLite3
@testable import LocalData
import XCTest

final class HistoryArchiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var legacy: URL { root.appendingPathComponent("history.json") }
    private var folder: URL { root.appendingPathComponent("history.archive") }
    private var manager: FileManager { FileManager.default }
    private let device: DeviceAgreement = {
        let mock = P256.KeyAgreement.PrivateKey()
        return DeviceAgreement { key, peer in
            let tag = Data("archive-test-device".utf8)
            guard key == nil || key == tag else { throw CredentialError.damaged }
            return (tag, try mock.sharedSecretFromKeyAgreement(with: peer))
        }
    }()
    private var store: LocalHistory { LocalHistory(fileURL: legacy, device: device) }
    private func audio(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".flac.enc") }

    override func tearDown() {
        try? manager.removeItem(at: root)
        super.tearDown()
    }

    private func record(_ text: String = "synthetic original", daysAgo: Double = 0) -> HistoryEntry {
        HistoryEntry(date: Date().addingTimeInterval(-86400 * daysAgo),
                     mode: .dictate, provider: .openAI, appName: "private-app", text: text, audioDuration: 1)
    }

    private func wav(_ count: Int = 16_000, _ sample: (Int) -> Int16 = { Int16(truncatingIfNeeded: $0 * 19) }) -> Data {
        let samples = (0..<count).map(sample)
        var data = HistoryAudio.header(pcmBytes: count * 2)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    private func rejects<T>(_ action: () throws -> T, file: StaticString = #filePath, line: UInt = #line) {
        do {
            _ = try action()
            XCTFail("Expected a guarded operation to fail", file: file, line: line)
        } catch {}
    }

    func testR01FiveMinuteEncryptedHistoryReopenExportAndPurge() throws {
        var samples = [Int16](repeating: 0, count: SpeechAudio.maximumSamples)
        var seed: UInt32 = 47
        for index in samples.indices {
            seed = 1_664_525 &* seed &+ 1_013_904_223
            samples[index] = Int16(truncatingIfNeeded: seed >> 16)
        }
        let wav = SpeechAudio.wav(pcm: samples)
        var row = HistoryEntry(mode: .dictate, provider: .google, appName: nil, text: "sample", audioDuration: 300)
        row.append(.init(provider: .google, mode: .dictate, models: ["gemini-3.8-flash"], text: row.text))
        row.submission = HistorySubmission(entryIDs: [row.id], text: "sample", action: "send")
        _ = try store.save([row], retention: .days30, audio: [row.id: wav])
        let reopened = try store.load(retention: .days30)
        XCTAssertEqual(reopened.first?.audioDuration, 300)
        XCTAssertTrue(try store.wav(for: row.id) == wav)
        let output = root.appendingPathComponent("recordings")
        try store.export(reopened, to: output)
        let file = output.appendingPathComponent(row.id.uuidString + ".wav")
        XCTAssertTrue(try Data(contentsOf: file) == wav)
        XCTAssertTrue(try store.load(retention: .disabled).isEmpty)
        XCTAssertFalse(manager.fileExists(atPath: audio(row.id).path))
    }

    func testLosslessAudioWithPartialBlocksSilenceAndLargeChanges() throws {
        for data in [wav(1), wav(4095), wav(4096), wav(4097), wav(), wav(8192) { _ in 0 },
                     wav(8207) { $0 == 12 ? Int16.min : 0 },
                     wav(5000) { $0 % 2 == 0 ? Int16.min : Int16.max }] {
            let compressed = try HistoryAudio.flac(data)
            XCTAssertTrue(compressed.starts(with: "fLaC".utf8))
            XCTAssertEqual(try HistoryAudio.wav(compressed), data)
        }
        let silent = wav(8192) { _ in 0 }
        XCTAssertTrue(try HistoryAudio.flac(silent).count < 100)
    }

    func testMalformedAudioIsRejectedWithoutCreatingPlayableAttachments() throws {
        rejects { try HistoryAudio.flac(Data("corrupt".utf8)) }
        rejects { try HistoryAudio.flac(Data(wav().dropLast())) }
        var bytes = try HistoryAudio.flac(wav())
        rejects { try HistoryAudio.wav(Data(bytes.dropLast())) }
        bytes[18] ^= 128
        rejects { try HistoryAudio.wav(bytes) }
        bytes[18] ^= 128
        bytes[77] ^= 1
        rejects { try HistoryAudio.wav(bytes) }
    }

    func testMigrateOldSchemaVerifyFieldsAndResumeInterruptedImport() throws {
        let entry = record()
        let row: [String: Any] = [
            "text": entry.text, "provider": entry.provider.rawValue, "mode": entry.mode.rawValue,
            "appName": "private-app", "id": entry.id.uuidString,
            "date": entry.date.timeIntervalSinceReferenceDate, "audioDuration": 1
        ]
        let source = try JSONSerialization.data(withJSONObject: [row])
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        try source.write(to: legacy)
        XCTAssertEqual(try store.load(retention: .days30), [entry])
        XCTAssertFalse(manager.fileExists(atPath: legacy.path))
        // Simulate termination between database commit and removing the JSON.
        try source.write(to: legacy)
        XCTAssertEqual(try store.load(retention: .forever), [entry])
        XCTAssertFalse(manager.fileExists(atPath: legacy.path))
        XCTAssertFalse(try store.load(retention: .forever)[0].hasAudio)
    }

    func testBrokenOrConflictingLegacyDataCannotDestroyPriorHistory() throws {
        let entry = record()
        try store.save([entry], retention: .forever)
        var other = entry
        other.text = "change not committed"
        let bad = HistoryEntry(mode: .dictate, provider: .google, appName: nil, text: "test", audioDuration: 1.0e80)
        for source in [Data("malformed".utf8), try JSONEncoder().encode([other]),
                       try JSONEncoder().encode([bad]), try JSONEncoder().encode([entry,entry])] {
            try source.write(to: legacy)
            rejects { try store.load(retention: .days7) }
            XCTAssertEqual(try Data(contentsOf: legacy), source)
        }
        try manager.removeItem(at: legacy)
        XCTAssertEqual(try store.load(retention: .forever), [entry])
    }

    func testEncryptedHistoryAndAudioRoundTripAfterReopen() throws {
        var entry = record()
        entry.submission = .init(entryIDs: [entry.id], text: "synthetic final", action: "send")
        entry.append(.init(provider: .google, mode: .verbatim, language: "zh", models: ["test-model"], text: "retry sample"))
        let recording = wav()
        try store.save([entry], retention: .days30, audio: [entry.id: recording])
        entry.hasAudio = true
        XCTAssertEqual(try store.load(retention: .days7), [entry])
        XCTAssertEqual(try store.wav(for: entry.id), recording)
        XCTAssertTrue(store.sizeOnDisk > 0)
        for file in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let attrs = try manager.attributesOfItem(atPath: file.path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            let data = try Data(contentsOf: file)
            for word in ["synthetic original", "synthetic final", "retry sample", "test-model", "private-app"] {
                XCTAssertNil(data.range(of: Data(word.utf8)))
            }
        }
        XCTAssertFalse(try Data(contentsOf: audio(entry.id)).starts(with: "fLaC".utf8))
        let attrs = try manager.attributesOfItem(atPath: folder.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testDifferentDeviceFailsClosedAndDisabledPurgesWithoutUnlocking() throws {
        let entry = record()
        try store.save([entry], retention: .days30, audio: [entry.id: wav()])
        let different = HistoryArchiveTests()
        let locked = LocalHistory(fileURL: legacy, device: different.device)
        rejects { try locked.load(retention: .days30) }
        rejects { try locked.save([], retention: .days30) }
        XCTAssertEqual(try store.wav(for: entry.id), wav())
        XCTAssertEqual(try locked.load(retention: .disabled), [])
        XCTAssertFalse(manager.fileExists(atPath: folder.path))
        XCTAssertEqual(store.sizeOnDisk, 0)
    }

    func testNoHistoryCreatesNothingAndDisabledIgnoresAudio() throws {
        let blocked = LocalHistory(fileURL: legacy, device: DeviceAgreement { _, _ in
            XCTFail("Unexpected hardware access")
            throw CredentialError.unavailable
        })
        let entry = record()
        XCTAssertEqual(try blocked.load(retention: .days30), [])
        XCTAssertEqual(try blocked.save([entry], retention: .disabled, audio: [entry.id: wav()]), [])
        XCTAssertFalse(manager.fileExists(atPath: root.path))
    }

    func testRetentionAndDeletionClearSharedFinalAndOnlyRemovedRecordings() throws {
        var a = record("A", daysAgo: 3), b = record("B")
        let c = record("C", daysAgo: 10), d = record("D", daysAgo: 40)
        let final = HistorySubmission(entryIDs: [a.id,b.id], text: "paired", action: "search")
        a.submission = final
        b.submission = final
        let entries = [a,b,c,d]
        let audioData = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, wav(4096)) })
        XCTAssertEqual(try store.save(entries, retention: .forever, audio: audioData).count, 4)
        for (period, expected) in [(HistoryRetention.days30, 3), (.days7, 2), (.day1, 1)] {
            XCTAssertEqual(try store.load(retention: period).count, expected)
        }
        let kept = try store.load(retention: .forever)
        XCTAssertEqual(kept[0].id, b.id)
        XCTAssertNil(kept[0].submission)
        for item in [a,c,d] { XCTAssertFalse(manager.fileExists(atPath: audio(item.id).path)) }
        XCTAssertEqual(try store.wav(for: b.id), wav(4096))
        try store.save([], retention: .forever)
        XCTAssertFalse(manager.fileExists(atPath: audio(b.id).path))
    }

    func testInvalidIncomingAudioRollsBackAllChanges() throws {
        let old = record("kept")
        try store.save([old], retention: .days7)
        let one = record("partial", daysAgo: 1), two = record("bad", daysAgo: 2)
        rejects { try store.save([one, two], retention: .days7, audio: [one.id: wav(), two.id: Data()]) }
        XCTAssertFalse(manager.fileExists(atPath: audio(one.id).path))
        XCTAssertEqual(try store.load(retention: .days7), [old])
    }

    func testAudioSubstitutionAndCorruptionAreIsolatedFromOtherRecords() throws {
        let first = record("first"), second = record("second")
        try store.save([first, second], retention: .days30, audio: [first.id: wav(), second.id: wav(20)])
        try Data(contentsOf: audio(second.id)).write(to: audio(first.id))
        rejects { try store.wav(for: first.id) }
        try Data("corrupt".utf8).write(to: audio(first.id))
        rejects { try store.wav(for: first.id) }
        XCTAssertEqual(try store.wav(for: second.id), wav(20))
        XCTAssertEqual(try store.load(retention: .days30).count, 2)
        try manager.removeItem(at: audio(first.id))
        XCTAssertEqual(try store.load(retention: .forever).first { $0.id == first.id }?.hasAudio, false)
    }

    func testExportIncludesOnlySelectedRowsAndOneSharedDraft() throws {
        var a = record("first"), b = record("second")
        let c = record("not for export")
        let submission = HistorySubmission(entryIDs: [a.id,b.id], text: "joint final", action: "send")
        a.submission = submission
        b.submission = submission
        a.append(.init(provider: .google, mode: .dictate, language: "en", models: ["mock-model"], text: a.text))
        let records = try store.save([a,b,c], retention: .forever, audio: [a.id: wav(1), b.id: wav(2), c.id: wav(3)])
        let output = root.appendingPathComponent("selection")
        let selected = records.filter { $0.id != c.id }
        try store.export(selected, to: output)
        let manifest = try String(contentsOf: output.appendingPathComponent("manifest.jsonl"), encoding: .utf8)
        let lines = try manifest.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        XCTAssertEqual(lines.count, 3)
        let recordsOut = lines.filter { $0["type"] as? String == "recording" }
        XCTAssertEqual(recordsOut.count, 2)
        XCTAssertTrue(recordsOut.allSatisfy { $0["finalText"] == nil && $0["confirmed"] as? Bool == true })
        let group = try XCTUnwrap(lines.first { $0["type"] as? String == "submission" })
        XCTAssertEqual(group["entryIDs"] as? [String], [a.id.uuidString, b.id.uuidString])
        XCTAssertEqual(group["finalText"] as? String, "joint final")
        for file in try manager.contentsOfDirectory(at: output, includingPropertiesForKeys: nil) {
            let attrs = try manager.attributesOfItem(atPath: file.path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
        XCTAssertEqual(manifest.components(separatedBy: "joint final").count, 2)
        for field in ["not for export", "private-app", c.id.uuidString] { XCTAssertFalse(manifest.contains(field)) }
        XCTAssertTrue(manifest.contains("mock-model"))
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(a.id.uuidString + ".wav")), wav(1))
        let partial = root.appendingPathComponent("partial")
        try store.export([selected[0]], to: partial)
        let subset = try String(contentsOf: partial.appendingPathComponent("manifest.jsonl"), encoding: .utf8)
        XCTAssertFalse(subset.contains("joint final"))
        rejects { try store.export(selected, to: output) }
        try store.save([], retention: .forever)
        rejects { try store.export(selected, to: root.appendingPathComponent("deleted")) }
    }

    func testArchiveSymlinkNeverRedirectsAPurge() throws {
        let other = root.appendingPathComponent("other")
        try manager.createDirectory(at: other, withIntermediateDirectories: true)
        let marker = other.appendingPathComponent("history.sqlite")
        try Data("independent".utf8).write(to: marker)
        try manager.createSymbolicLink(at: folder, withDestinationURL: other)
        rejects { try store.load(retention: .disabled) }
        rejects { try store.save([record()], retention: .forever) }
        XCTAssertEqual(try Data(contentsOf: marker), Data("independent".utf8))
    }

    // HT-01B. Replay the old text-only file under each existing retention setting.
    func testLegacyUpgradeUnderEveryRetentionPolicyIsIdempotent() throws {
        let old = record("青松站", daysAgo: 2.0 / 24)
        let row: [String: Any] = [
            "id": old.id.uuidString, "text": old.text, "mode": old.mode.rawValue,
            "date": old.date.timeIntervalSinceReferenceDate, "appName": "private-app",
            "provider": old.provider.rawValue, "audioDuration": 1
        ]
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        for period in HistoryRetention.allCases {
            let file = root.appendingPathComponent(period.rawValue + ".json")
            let archive = LocalHistory(fileURL: file, device: device)
            try JSONSerialization.data(withJSONObject: [row]).write(to: file)
            for _ in 0..<2 {
                XCTAssertEqual(try archive.load(retention: period), period == .disabled ? [] : [old])
            }
            XCTAssertFalse(manager.fileExists(atPath: file.path))
        }
    }

    // HT-02A. Verify lifetimes against a fixed clock rather than sleeping.
    func testExpiryUsesRecordingTimeEvenAfterPlaybackRetryFlagAndSubmission() throws {
        let noon = Date(timeIntervalSinceReferenceDate: 810_000_000)
        let samples = [0.5, 2, 8, 31].map { age -> HistoryEntry in
            var item = HistoryEntry(date: noon.addingTimeInterval(-86400 * age), mode: .dictate, provider: .google,
                                    appName: nil, text: "original", audioDuration: 1)
            item.flagged = true
            item.append(.init(provider: .google, mode: .dictate, text: item.text))
            item.append(.init(provider: .openAI, mode: .dictate, text: "retry"))
            item.submission = .init(entryIDs: [item.id], text: "final", action: "send")
            return item
        }
        let files = Dictionary(uniqueKeysWithValues: samples.map { ($0.id, wav(800)) })
        for (period, count) in [(HistoryRetention.day1, 1), (.days7, 2), (.days30, 3), (.forever, 4)] {
            let archive = LocalHistory(fileURL: legacy, device: device, now: { noon })
            let saved = try archive.save(samples, retention: .forever, audio: files)
            let reopened = LocalHistory(fileURL: legacy, device: device, now: { noon })
            var kept = try reopened.load(retention: period)
            XCTAssertEqual(kept, Array(saved.prefix(count)))
            XCTAssertEqual(try reopened.wav(for: kept[0].id), files[kept[0].id])
            kept[0].append(.init(provider: .openAI, mode: .dictate, text: "later retry"))
            try reopened.save(kept, retention: period)
            let future = LocalHistory(fileURL: legacy, device: device, now: { noon.addingTimeInterval(32 * 86400) })
            let remaining = try future.load(retention: period)
            XCTAssertEqual(remaining, period == .forever ? kept : [])
            if period != .forever {
                for item in saved { XCTAssertFalse(manager.fileExists(atPath: audio(item.id).path)) }
            }
            _ = try future.load(retention: .disabled)
        }
    }

    // HT-09C. Dropping any one member invalidates a shared label.
    func testDeleteMiddleOrExpireFirstOfThreeClearsGroupInExportToo() throws {
        let parts = [record("one", daysAgo: 2), record("two", daysAgo: 0.5), record("three")]
        let shared = HistorySubmission(entryIDs: parts.map(\.id), text: "group secret", action: "send")
        var group = parts
        for i in group.indices { group[i].submission = shared }
        let recordings = Dictionary(uniqueKeysWithValues: group.map { ($0.id, wav(100)) })
        for middle in [true, false] {
            try store.save(group, retention: .forever, audio: recordings)
            if middle { try store.save([group[0], group[2]], retention: .forever) }
            let remaining = try store.load(retention: middle ? .forever : .day1)
            XCTAssertEqual(remaining.count, 2)
            for item in remaining {
                XCTAssertNil(item.submission)
                XCTAssertEqual(try store.wav(for: item.id), recordings[item.id])
            }
            let destination = root.appendingPathComponent(middle ? "delete" : "expiry")
            try store.export(remaining, to: destination)
            let manifest = try String(contentsOf: destination.appendingPathComponent("manifest.jsonl"), encoding: .utf8)
            XCTAssertFalse(manifest.contains(shared.text))
            XCTAssertFalse(manifest.contains(group[middle ? 1 : 0].id.uuidString))
        }
    }

    private func inject(_ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(folder.appendingPathComponent("history.sqlite").path, &db) == SQLITE_OK else {
            throw HistoryStoreError.storage
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw HistoryStoreError.storage }
    }

    // HT-15B. A forced rollback and a verification failure must leave the
    // source available. Removing the fault allows one clean migration.
    func testMigrationInterruptionAndVerificationFailurePreservePlaintextSource() throws {
        let first = record("prior", daysAgo: 1), second = record("newer")
        try store.save([first], retention: .forever)
        let original = try JSONEncoder().encode([second])
        try original.write(to: legacy)
        for clause in ["BEFORE INSERT ON entries BEGIN SELECT RAISE(ROLLBACK, 'interrupted');",
                       "AFTER INSERT ON entries BEGIN UPDATE entries SET payload=X'00' WHERE id=NEW.id;"] {
            try inject("CREATE TRIGGER fault \(clause) END;")
            rejects { try store.load(retention: .forever) }
            XCTAssertEqual(try Data(contentsOf: legacy), original)
            try inject("DROP TRIGGER fault")
        }
        XCTAssertEqual(try store.load(retention: .forever), [second, first])
        XCTAssertEqual(try store.load(retention: .forever), [second, first])
        XCTAssertFalse(manager.fileExists(atPath: legacy.path))
    }

    // HT-15C. Simulate a failed database write after FLAC encryption.
    func testArchiveWriteFaultAndUnavailableHardwareLeaveExistingRowsPlayable() throws {
        let old = record("old")
        let new = record("new")
        let kept = try store.save([old], retention: .forever, audio: [old.id: wav(250)])
        try inject("CREATE TRIGGER full BEFORE INSERT ON entries BEGIN SELECT RAISE(ABORT, 'disk full'); END;")
        rejects { try store.save([new], retention: .forever, audio: [new.id: wav(250)]) }
        try inject("DROP TRIGGER full")
        let blocked = LocalHistory(fileURL: legacy, device: DeviceAgreement { _, _ in throw CredentialError.unavailable })
        rejects { try blocked.save([new], retention: .days30, audio: [new.id: wav(250)]) }
        XCTAssertEqual(try store.load(retention: .forever), kept)
        XCTAssertEqual(try store.wav(for: old.id), wav(250))
        XCTAssertFalse(manager.fileExists(atPath: audio(new.id).path))
        XCTAssertFalse(manager.fileExists(atPath: legacy.path))
    }
}
