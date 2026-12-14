import CryptoKit
import DictationContracts
import Foundation
import SQLite3
import SessionCore
@testable import AppUI
@testable import LocalData
import XCTest

final class HistoryPagingTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let device: DeviceAgreement = {
        let key = P256.KeyAgreement.PrivateKey()
        return DeviceAgreement { _, peer in (Data([1]), try key.sharedSecretFromKeyAgreement(with: peer)) }
    }()
    private var store: LocalHistory { LocalHistory(fileURL: root.appendingPathComponent("history.json"), device: device) }
    private var file: URL { root.appendingPathComponent("history.archive/history.sqlite") }
    private let now = Date().addingTimeInterval(-60)

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func sql(_ statement: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw HistoryStoreError.storage }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw HistoryStoreError.storage }
    }

    private func rows(_ count: Int) -> [HistoryEntry] {
        (0..<count).map { i in
            HistoryEntry(date: now.addingTimeInterval(-Double(i)), mode: i == 400 ? .translate : .dictate,
                         provider: .google, appName: nil, text: "fixture-body-\(i)", audioDuration: 1)
        }
    }

    @MainActor private func wait(_ controller: HistoryController) async {
        await withCheckedContinuation { c in controller.flush { c.resume() } }
    }

    @MainActor func testStartupReadsOnlyIndexThenPages200WithStableTiesAndNoDuplicates() async throws {
        let source = rows(405).map { item in
            HistoryEntry(date: now, mode: item.mode, provider: .google, appName: nil, text: item.text, audioDuration: 1)
        }
        try store.save(source, retention: .forever)
        let model = PreferencesModel(settings: .init())
        let controller = HistoryController(model: model, store: store)
        controller.enqueue()
        await wait(controller)
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertEqual(model.historyIndex.count, 405)
        XCTAssertEqual(HomeActivity(index: model.historyIndex, retention: .days30)?.count, 405)
        XCTAssertEqual(HistoryRetentionPicker.removedCount(model.historyIndex, .disabled), 405)
        model.onBrowseHistory(HistoryQuery())
        await wait(controller)
        XCTAssertEqual(model.history.count, 200)
        XCTAssertTrue(model.hasMoreHistory)
        model.onMoreHistory()
        model.onMoreHistory()
        await wait(controller)
        XCTAssertEqual(model.history.count, 400)
        model.onMoreHistory()
        await wait(controller)
        XCTAssertEqual(model.history.map(\.id), source.map(\.id).sorted { $0.uuidString > $1.uuidString })
        XCTAssertFalse(model.hasMoreHistory)
        model.onBrowseHistory(nil)
        await wait(controller)
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertEqual(model.historyIndex.count, 405)
    }

    @MainActor func testBrowsingRetriesFailedIndexInsteadOfShowingAnEmptyArchive() async throws {
        try store.save(rows(201), retention: .forever)
        try sql("UPDATE entry_summaries SET payload=X'00'")
        let model = PreferencesModel(settings: .init())
        let controller = HistoryController(model: model, store: store)
        controller.enqueue()
        await wait(controller)
        XCTAssertNotNil(model.historyError)
        model.onBrowseHistory(HistoryQuery())
        await wait(controller)
        XCTAssertNotNil(model.historyError)
        try sql("DELETE FROM entry_summaries")
        model.onBrowseHistory(HistoryQuery())
        await wait(controller)
        XCTAssertNil(model.historyError)
        XCTAssertEqual(model.history.count, 200)
        XCTAssertTrue(model.hasMoreHistory)
    }

    @MainActor func testUnopenedPageDoesNotDecryptOrRewriteUnrelatedPayloads() async throws {
        let source = rows(201)
        try store.save(source, retention: .forever)
        // A read of row 201 must fail authentication. Rows 1–200 must still open.
        try sql("DROP TRIGGER invalidate_summary_update; UPDATE entries SET payload=X'00' WHERE id='\(source.last!.id.uuidString)'")
        let model = PreferencesModel(settings: .init())
        model.page = .history
        let controller = HistoryController(model: model, store: store)
        controller.enqueue()
        await wait(controller)
        XCTAssertEqual(model.history.count, 200)
        XCTAssertNil(model.historyError)
        model.onFlag(source[0].id)
        await wait(controller)
        XCTAssertTrue(model.history.first?.flagged == true)
        model.onMoreHistory()
        await wait(controller)
        XCTAssertNotNil(model.historyError)
        XCTAssertEqual(model.history.count, 200)
        XCTAssertEqual(model.historyIndex.count, 201)
    }

    @MainActor func testSearchFiltersAndChangesReachUnloadedPagesAndKeepAudio() async throws {
        var source = rows(405)
        let last = source[404].id
        let group = [source[0].id, last]
        HistoryEvent.submission(.init(entryIDs: group, text: "unique final", action: "send")).apply(to: &source)
        let wav = retrySpeechFixture()
        try store.save(source, retention: .forever, audio: [last: wav])
        let model = PreferencesModel(settings: .init())
        model.page = .history
        let controller = HistoryController(model: model, store: store)
        controller.enqueue()
        await wait(controller)
        XCTAssertEqual(model.history.count, 200)
        model.onBrowseHistory(.init(filter: .translate))
        await wait(controller)
        XCTAssertEqual(model.history.map(\.id), [source[400].id])
        model.onBrowseHistory(.init(text: "FIXTURE-BODY-403"))
        await wait(controller)
        XCTAssertEqual(model.history.map(\.id), [source[403].id])
        model.onBrowseHistory(.init(text: "unique FINAL"))
        await wait(controller)
        XCTAssertEqual(model.history.map(\.id), group)
        model.onBrowseHistory(HistoryQuery())
        await wait(controller)
        model.onFlag(last)
        let inserted = HistoryEntry(mode: .dictate, provider: .google, appName: nil, text: "new item", audioDuration: 1)
        controller.enqueue(.begin(inserted, nil))
        await wait(controller)
        XCTAssertEqual(model.history.first?.id, inserted.id)
        XCTAssertEqual(model.historyIndex.count, 406)
        model.onDeleteHistory(source[0].id)
        await wait(controller)
        let remaining = try XCTUnwrap(store.records(ids: [last]).first)
        XCTAssertNil(remaining.submission)
        XCTAssertTrue(remaining.flagged)
        XCTAssertEqual(try store.wav(for: last), wav)
        let output = root.appendingPathComponent("export")
        try await model.exportData([last], output)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).contains { $0.hasSuffix(".wav") })
        model.onClearHistory()
        await wait(controller)
        XCTAssertTrue(model.historyIndex.isEmpty)
        XCTAssertTrue(try store.load(retention: .forever).isEmpty)
    }

    func testLegacyIndexBackfillIsEncryptedAndIdempotentAndExpiryRepairsGroups() throws {
        var source = rows(201)
        let old = HistoryEntry(date: now.addingTimeInterval(-2 * 86400), mode: .dictate, provider: .google,
                               appName: nil, text: "old", audioDuration: 1)
        source.append(old)
        HistoryEvent.submission(.init(entryIDs: [source[0].id, old.id], text: "secret-final", action: "send")).apply(to: &source)
        source[200].status = .processing
        try store.save(source, retention: .forever, audio: [old.id: retrySpeechFixture()])
        try sql("DELETE FROM entry_summaries")
        let index = try store.updateIndex(nil, retention: .forever, recover: false)
        XCTAssertEqual(index.count, 202)
        XCTAssertEqual(try store.updateIndex(nil, retention: .forever, recover: false), index)
        let raw = try Data(contentsOf: file)
        for marker in ["secret-final", "fixture-body", "audioDuration", "characters"] {
            XCTAssertNil(raw.range(of: Data(marker.utf8)))
        }
        let kept = try store.updateIndex(nil, retention: .day1, recover: true)
        XCTAssertEqual(kept.count, 201)
        XCTAssertEqual(kept.last?.status, .failed)
        XCTAssertNil(kept.first?.group)
        XCTAssertNil(try store.records(ids: [source[0].id]).first?.submission)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("history.archive/\(old.id.uuidString).flac.enc").path))
    }
}
