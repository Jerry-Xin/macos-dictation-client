import DictationContracts
import Foundation
@testable import HeyTypeCloud
import XCTest

/// CIT-20 … CIT-29: dictionary and history sync between two devices of one account.
final class SyncIntegrationTests: XCTestCase {
    var admin: AdminClient!

    override func setUp() async throws {
        _ = try IT.requireServer()
        admin = try await AdminClient.signIn()
    }

    /// Two devices (this platform and the other one) signed in to one fresh account.
    private func pair(_ tag: String) async throws -> (TestDevice, TestDevice, String) {
        let email = IT.uniqueEmail(tag)
        try await admin.invite([email])
        let a = try TestDevice(platform: itPrimaryPlatform)
        let b = try TestDevice(platform: itOtherPlatform)
        try await a.signInAndConsent(email, [.privacy])
        try await b.signIn(email)
        return (a, b, email)
    }

    private func term(_ store: DictionaryStore, _ text: String) -> DictionaryEntry? { store.entry(term: text) }

    /// CIT-20 First sync merges both dictionaries: same-key terms become one term with a source per
    /// device; all terms reach both devices; the settings projection stays compatible.
    func testDictionaryMergeAcrossDevices() async throws {
        let (a, b, _) = try await pair("dictmerge")
        _ = a.dictionary.add("Kubernetes", source: .manual)
        _ = a.dictionary.add("gRPC", source: .auto)
        _ = b.dictionary.add("kubernetes", source: .imported)
        _ = b.dictionary.add("Claude Code", source: .manual)

        let ra = try await a.dictionarySync().run()
        XCTAssertEqual(ra.pushed, 2)
        let rb = try await b.dictionarySync().run()
        XCTAssertEqual(rb.pushed, 2)
        try await a.dictionarySync().run()

        for device in [a, b] {
            XCTAssertEqual(Set(device.dictionary.entries.map(\.matchKey)), ["kubernetes", "grpc", "claude code"])
            let k8s = try XCTUnwrap(term(device.dictionary, "Kubernetes"))
            XCTAssertEqual(Set(k8s.sources.map(\.deviceID)), [a.identity.id, b.identity.id], "one source per device")
            XCTAssertEqual(Set(k8s.sources.map(\.kind)), [.manual, .imported])
            XCTAssertEqual(term(device.dictionary, "gRPC")?.sources.map(\.kind), [.auto])
            var settings = DictationSettings()
            device.dictionary.project(into: &settings)
            XCTAssertEqual(Set(settings.vocabulary.map(DictionaryVocabulary.matchKey)), ["kubernetes", "grpc", "claude code"])
            XCTAssertEqual(settings.termSources[settings.vocabulary.first { $0.lowercased() == "grpc" }!], "auto")
        }
    }

    /// CIT-21 Rename, disable and delete propagate; delete is global.
    func testDictionaryEditsPropagate() async throws {
        let (a, b, _) = try await pair("dictedit")
        _ = a.dictionary.add("Postgres", source: .manual)
        _ = a.dictionary.add("Redis", source: .manual)
        try await a.dictionarySync().run()
        try await b.dictionarySync().run()
        XCTAssertNotNil(term(b.dictionary, "Postgres"))

        let pg = try XCTUnwrap(term(a.dictionary, "Postgres"))
        XCTAssertEqual(a.dictionary.rename(pg.localID, to: "PostgreSQL"), .renamed)
        let redis = try XCTUnwrap(term(a.dictionary, "Redis"))
        XCTAssertTrue(a.dictionary.setEnabled(redis.localID, false))
        try await a.dictionarySync().run()
        try await b.dictionarySync().run()
        XCTAssertNotNil(term(b.dictionary, "PostgreSQL"))
        XCTAssertNil(term(b.dictionary, "Postgres"))
        XCTAssertEqual(term(b.dictionary, "Redis")?.enabled, false)
        var settings = DictationSettings()
        b.dictionary.project(into: &settings)
        XCTAssertFalse(settings.vocabulary.contains("Redis"), "disabled terms are not projected")

        b.dictionary.remove(term: "PostgreSQL")
        try await b.dictionarySync().run()
        try await a.dictionarySync().run()
        XCTAssertNil(term(a.dictionary, "PostgreSQL"), "delete removes the term from every device")
    }

    /// CIT-22 A learned term is held while its undo notice is visible; undo before upload stays local.
    func testAutoLearnedTermHeldDuringUndo() async throws {
        let (a, b, _) = try await pair("dicthold")
        let learned = try XCTUnwrap(a.dictionary.add("Zettelkasten", source: .auto, hold: 10))
        let report = try await a.dictionarySync().run()
        XCTAssertEqual(report.deferred, 1)
        XCTAssertEqual(report.pushed, 0)
        a.dictionary.undo(learned)
        XCTAssertNil(term(a.dictionary, "Zettelkasten"))
        try await a.dictionarySync().run()
        try await b.dictionarySync().run()
        XCTAssertNil(term(b.dictionary, "Zettelkasten"))

        let kept = try XCTUnwrap(a.dictionary.add("Obsidian", source: .auto, hold: 10))
        a.dictionary.releaseHold(kept.localID)
        try await a.dictionarySync().run()
        try await b.dictionarySync().run()
        XCTAssertEqual(term(b.dictionary, "Obsidian")?.sources.first?.kind, .auto)
    }

    /// CIT-23 A rename to a spelling another term already uses is a conflict: the server spelling is
    /// kept and the conflict is reported ("该写法已存在").
    func testRenameConflict() async throws {
        let (a, b, _) = try await pair("dictconflict")
        _ = a.dictionary.add("Swiftt", source: .manual)
        try await a.dictionarySync().run()
        _ = b.dictionary.add("Swift", source: .manual)
        try await b.dictionarySync().run()
        let typo = try XCTUnwrap(term(a.dictionary, "Swiftt"))
        XCTAssertEqual(a.dictionary.rename(typo.localID, to: "swift"), .renamed)
        let report = try await a.dictionarySync().run()
        XCTAssertEqual(report.conflicts, ["swift"])
        XCTAssertEqual(a.dictionary.entry(typo.localID)?.term, "Swiftt", "server spelling restored")
        XCTAssertNotNil(a.dictionary.entries.first { $0.term == "Swift" }, "the other term arrives by pull")
    }

    /// CIT-24b Cursor reset (`410 cursor_expired` path): a full pull from 0 rebuilds the same state.
    func testFullPullRebuildsSameState() async throws {
        let (a, _, _) = try await pair("dictrebuild")
        _ = a.dictionary.add("Alpha", source: .manual)
        _ = a.dictionary.add("Beta", source: .manual)
        let sync = try await a.dictionarySync()
        try await sync.run()
        let state = try await a.syncState()
        state.update { $0.dictionaryCursor = 0 }
        var report = DictionarySyncReport()
        try await sync.pull(&report, rebuild: true)
        XCTAssertEqual(Set(a.dictionary.entries.map(\.term)), ["Alpha", "Beta"])
        XCTAssertEqual(a.dictionary.entries.count, 2, "no duplicates after a full pull")
    }

    /// CIT-25 History sync needs the `history_sync` consent; records of this device reach the other
    /// device as read-only copies without audio, attempts keep millisecond dates.
    func testHistorySyncSharesRecordsReadOnly() async throws {
        let (a, b, _) = try await pair("history")
        let sa = try await a.historySync()
        do {
            try await sa.enable()
            XCTFail("history sync needs consent")
        } catch let CloudClientError.api(error) {
            XCTAssertEqual(error.code, "consent_required")
            XCTAssertEqual(error.consentKind, .historySync)
        }
        try await a.consent(.historySync)
        try await sa.enable()
        let accountOn = await a.account.account?.historySync
        XCTAssertEqual(accountOn, true)

        let first = sampleEntry("第一条记录", device: a.identity.id, minutesAgo: 5)
        let second = sampleEntry("第二条记录", device: nil, minutesAgo: 1, route: .byok)
        await a.history.addLocal(first)
        await a.history.addLocal(second)
        let pushed = try await sa.run()
        XCTAssertEqual(pushed.uploaded, 2)
        let awaited1 = try await sa.run().uploaded
        XCTAssertEqual(awaited1, 0, "unchanged records are not uploaded again")

        // The other device only sees them after turning sync on for itself.
        try await b.consent(.privacy)
        let sb = try await b.historySync()
        try await b.consent(.historySync)
        try await sb.enable()
        let pulled = try await sb.run()
        XCTAssertEqual(pulled.pulled, 2)
        let copies = await b.history.remoteEntries()
        XCTAssertEqual(Set(copies.map(\.text)), ["第一条记录", "第二条记录"])
        for copy in copies {
            XCTAssertEqual(copy.deviceID, a.identity.id)
            XCTAssertTrue(copy.isRemote(localDevice: b.identity.id))
            XCTAssertFalse(copy.hasAudio)
        }
        let copy = try XCTUnwrap(copies.first { $0.id == first.id })
        XCTAssertEqual(copy.attempts.first?.date.cloudMillis, first.attempts.first?.date.cloudMillis)
        XCTAssertEqual(copy.attempts.first?.route, .cloud)
        XCTAssertEqual(copies.first { $0.id == second.id }?.attempts.first?.route, .byok)

        // Server rules: another device's record cannot be overwritten or deleted.
        var forged = HistorySync.remote(first, device: a.identity.id)
        forged.text = "篡改"
        let upsert = try await b.client.push("history", [HistoryOperation.upsert(forged)], result: HistoryPushResult.self)
        XCTAssertEqual(upsert.results.first?.status, "rejected")
        let delete = try await b.client.push("history", [HistoryOperation.delete(first.id, at: Date())], result: HistoryPushResult.self)
        XCTAssertEqual(delete.results.first?.status, "forbidden")
    }

    /// CIT-26 A user delete propagates; a retention cleanup does not.
    func testHistoryDeleteVersusRetention() async throws {
        let (a, b, _) = try await pair("histdelete")
        try await a.consent(.historySync)
        try await b.consent(.privacy)
        try await b.consent(.historySync)
        let sa = try await a.historySync(), sb = try await b.historySync()
        try await sa.enable()
        try await sb.enable()
        let deleted = sampleEntry("用户删除", device: a.identity.id, minutesAgo: 3)
        let expired = sampleEntry("保留期到期", device: a.identity.id, minutesAgo: 2)
        await a.history.addLocal(deleted)
        await a.history.addLocal(expired)
        try await sa.run()
        try await sb.run()
        let awaited2 = await b.history.remoteEntries().count
        XCTAssertEqual(awaited2, 2)

        await a.history.removeLocal(deleted.id)
        sa.recordDeletion(deleted.id)
        await a.history.removeLocal(expired.id)   // retention: no recordDeletion
        let report = try await sa.run()
        XCTAssertEqual(report.deleted, 1)
        try await sb.run()
        let awaited3 = await b.history.remoteEntries().map(\.id)
        XCTAssertEqual(awaited3, [expired.id])
    }

    /// CIT-27 Turning history sync off deletes this device's cloud history (the other device drops
    /// the copies) and stops both pushing and pulling; local copies are removed by default.
    func testDisableHistorySync() async throws {
        let (a, b, _) = try await pair("histoff")
        try await a.consent(.historySync)
        try await b.consent(.privacy)
        try await b.consent(.historySync)
        let sa = try await a.historySync(), sb = try await b.historySync()
        try await sa.enable()
        try await sb.enable()
        await a.history.addLocal(sampleEntry("A 的记录", device: a.identity.id))
        await b.history.addLocal(sampleEntry("B 的记录", device: b.identity.id))
        try await sa.run()
        try await sb.run()
        try await sa.run()
        let awaited4 = await a.history.remoteEntries().count
        XCTAssertEqual(awaited4, 1)

        try await sa.disable(removeOtherDevices: true)
        let awaited5 = await a.history.remoteEntries().count
        XCTAssertEqual(awaited5, 0, "copies of other devices removed")
        let on = await a.account.account?.historySync
        XCTAssertEqual(on, false)
        try await sb.run()
        let awaited6 = await b.history.remoteEntries().count
        XCTAssertEqual(awaited6, 0, "the cloud copy of A is gone")

        do {
            _ = try await sa.run()
            XCTFail("upload must be refused while off")
        } catch let CloudClientError.api(error) {
            XCTAssertEqual(error.code, "sync_disabled")
        }
    }

    /// CIT-28 Signing in to a second account keeps sync state separate (no cursors or links reused).
    func testAccountIsolationOfSyncState() async throws {
        let (a, _, _) = try await pair("isolate1")
        _ = a.dictionary.add("Kotlin", source: .manual)
        try await a.dictionarySync().run()
        let firstUser = await a.account.account?.userID
        let firstState = try await a.syncState().state
        XCTAssertEqual(firstState.links.count, 1)

        await a.account.signOut()
        let second = IT.uniqueEmail("isolate2")
        try await admin.invite([second])
        try await a.signInAndConsent(second, [.privacy])
        let secondUser = await a.account.account?.userID
        XCTAssertNotEqual(firstUser, secondUser)
        let awaited7 = try await a.syncState().state.links.isEmpty
        XCTAssertTrue(awaited7, "new account starts without links")
        try await a.dictionarySync().run()
        XCTAssertEqual(a.dictionary.entries.filter { $0.term == "Kotlin" }.count, 1, "local term uploaded to the new account once")
    }
}
