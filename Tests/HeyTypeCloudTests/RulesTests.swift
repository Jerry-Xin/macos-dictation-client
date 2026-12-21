import DictationContracts
import Foundation
@testable import HeyTypeCloud
import XCTest

/// U-20 … U-35: route rules, dictionary store, history mapping, cross-platform fixtures, compatibility.
final class RulesTests: XCTestCase {
    // MARK: Service route (design 4.2, one test per table row)

    private func inputs(signedIn: Bool = true, key: Bool, route: ServiceRoute, chosen: Bool = false) -> RouteInputs {
        RouteInputs(signedIn: signedIn, hasAnyKey: key, route: route, chosenByUser: chosen)
    }

    /// U-20 Sign-in keeps a user choice.
    func testSignInKeepsUserChoice() {
        XCTAssertEqual(ServiceRouting.next(inputs(key: false, route: .byok, chosen: true), .signedIn),
                       RouteDecision(route: .byok, chosenByUser: true, notice: nil))
    }

    /// U-21 Sign-in with any saved key stays on BYOK with a one-time notice.
    func testSignInWithKeyStaysOnOwnKey() {
        XCTAssertEqual(ServiceRouting.next(inputs(key: true, route: .byok), .signedIn),
                       RouteDecision(route: .byok, chosenByUser: false, notice: .stillUsingOwnKey))
    }

    /// U-22 Sign-in without keys switches to the cloud.
    func testSignInWithoutKeyUsesCloud() {
        XCTAssertEqual(ServiceRouting.next(inputs(key: false, route: .byok), .signedIn).route, .cloud)
    }

    /// U-23 A manual choice is recorded.
    func testUserChoice() {
        XCTAssertEqual(ServiceRouting.next(inputs(key: true, route: .byok), .userChose(.cloud)),
                       RouteDecision(route: .cloud, chosenByUser: true, notice: nil))
    }

    /// U-24 Removing the selected provider's key while signed in on BYOK switches to the cloud.
    func testKeyRemoval() {
        XCTAssertEqual(ServiceRouting.next(inputs(key: false, route: .byok), .keyRemoved(wasSelected: true)),
                       RouteDecision(route: .cloud, chosenByUser: false, notice: .switchedToCloud))
        XCTAssertEqual(ServiceRouting.next(inputs(key: true, route: .byok), .keyRemoved(wasSelected: false)).route, .byok)
        XCTAssertEqual(ServiceRouting.next(inputs(signedIn: false, key: false, route: .byok), .keyRemoved(wasSelected: true)).route, .byok)
    }

    /// U-25 Signing out (or a revoked session) from the cloud returns to BYOK; without keys the UI shows
    /// "not configured". On BYOK nothing changes.
    func testSignOut() {
        XCTAssertEqual(ServiceRouting.next(inputs(key: true, route: .cloud), .signedOut),
                       RouteDecision(route: .byok, chosenByUser: false, notice: nil))
        XCTAssertEqual(ServiceRouting.next(inputs(key: false, route: .cloud), .sessionEnded),
                       RouteDecision(route: .byok, chosenByUser: false, notice: .notConfigured))
        XCTAssertEqual(ServiceRouting.next(inputs(key: true, route: .byok), .signedOut),
                       RouteDecision(route: .byok, chosenByUser: false, notice: nil))
    }

    // MARK: Settings compatibility

    /// U-26 0.6.x settings decode with BYOK; new keys round-trip; unknown keys are ignored.
    func testSettingsCompatibility() throws {
        let legacy = #"{"provider":"qwen","vocabulary":["Kubernetes"],"termSources":{"Kubernetes":"auto"},"historyRetention":"days7"}"#
        let old = try JSONDecoder().decode(DictationSettings.self, from: Data(legacy.utf8))
        XCTAssertEqual(old.serviceRoute, .byok)
        XCTAssertFalse(old.routeChosenByUser)
        XCTAssertEqual(old.vocabulary, ["Kubernetes"])
        var settings = old
        settings.serviceRoute = .cloud
        settings.routeChosenByUser = true
        let data = try JSONEncoder().encode(settings)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(json["serviceRoute"] as? String, "cloud")
        let decoded = try JSONDecoder().decode(DictationSettings.self, from: data)
        XCTAssertEqual(decoded.serviceRoute, .cloud)
        XCTAssertTrue(decoded.routeChosenByUser)
        let future = #"{"serviceRoute":"satellite","someFutureKey":1}"#
        XCTAssertEqual(try JSONDecoder().decode(DictationSettings.self, from: Data(future.utf8)).serviceRoute, .byok)
    }

    /// U-27 History written before sync decodes (no device = this device); new fields round-trip.
    func testHistoryCompatibility() throws {
        let legacy = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","date":0,"mode":"dictate","provider":"google","text":"你好","audioDuration":1.5,"attempts":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FE","date":0,"provider":"google","mode":"dictate","models":[],"text":"你好","status":"success"}]}"#
        let entry = try JSONDecoder().decode(HistoryEntry.self, from: Data(legacy.utf8))
        XCTAssertNil(entry.deviceID)
        XCTAssertNil(entry.attempts.first?.route)
        XCTAssertFalse(entry.isRemote(localDevice: UUID()))
        var updated = entry
        let device = UUID()
        updated.deviceID = device
        updated.updatedAt = Date(timeIntervalSince1970: 10)
        updated.attempts[0].route = .cloud
        let again = try JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(again.deviceID, device)
        XCTAssertEqual(again.attempts.first?.route, .cloud)
        XCTAssertTrue(again.isRemote(localDevice: UUID()))
        XCTAssertFalse(again.isRemote(localDevice: device))
        XCTAssertEqual(HistorySummary(again).deviceID, device)
    }

    /// U-28 History wire mapping: attempts in millisecond dates, final text, route, provider fallback,
    /// undecodable records skipped.
    func testHistoryWireMapping() throws {
        let device = UUID()
        var entry = HistoryEntry(date: Date(cloudMillis: 1_765_880_000_123), mode: .translate, provider: .google,
                                 appName: "Slack", text: "", audioDuration: 5.3)
        var attempt = HistoryAttempt(provider: .google, mode: .translate, target: "English", models: ["m"], text: "hello")
        attempt.date = Date(cloudMillis: 1_765_880_001_456)
        attempt.route = .cloud
        entry.append(attempt)
        entry.submission = HistorySubmission(entryIDs: [entry.id], text: "hello!", action: "paste")
        let remote = HistorySync.remote(entry, device: device)
        XCTAssertEqual(remote.deviceId, device.uuidString.lowercased())
        XCTAssertEqual(remote.route, "cloud")
        XCTAssertEqual(remote.audioMs, 5300)
        XCTAssertEqual(remote.finalText, "hello!")
        XCTAssertEqual(remote.updatedAt, 1_765_880_001_456)
        XCTAssertTrue(remote.attempts!.contains("1765880001456"), "attempt dates are Unix milliseconds")
        let back = try XCTUnwrap(HistorySync.local(remote, fallbackProvider: .openAI))
        XCTAssertEqual(back.attempts, entry.attempts)
        XCTAssertEqual(back.deviceID, device)
        XCTAssertFalse(back.hasAudio)
        var unknown = remote
        unknown.provider = "future-provider"
        XCTAssertEqual(HistorySync.local(unknown, fallbackProvider: .openAI)?.provider, .openAI)
        var broken = remote
        broken.mode = "teleport"
        XCTAssertNil(HistorySync.local(broken, fallbackProvider: .google))
        let page = #"{"changes":[{"id":"x"},{"id":"6f9619ff-8b86-d011-b42d-00c04fc964ff","device_id":"6f9619ff-8b86-d011-b42d-00c04fc964fe","created_at":1,"updated_at":1,"mode":"dictate","status":"success","text":"t"}],"cursor":2,"has_more":false}"#
        let decoded = try CloudJSON.decoder().decode(SyncPage<LossyRemoteHistory>.self, from: Data(page.utf8))
        XCTAssertNil(decoded.changes[0].value)
        XCTAssertNotNil(decoded.changes[1].value)
    }

    /// U-29 Attempts above 64 KB drop the oldest attempts.
    func testAttemptsSizeLimit() {
        let big = String(repeating: "字", count: 9_000)
        let attempts = (0..<5).map { HistoryAttempt(provider: .google, mode: .dictate, text: "\($0)" + big) }
        let json = HistorySync.encodeAttempts(attempts)
        XCTAssertLessThanOrEqual(json.utf8.count, HistorySync.maxAttemptsBytes)
        XCTAssertTrue(json.contains("4" + big.prefix(5)), "the newest attempt is kept")
    }

    // MARK: Cross-platform fixtures (same files as the server's testdata)

    private func fixture(_ name: String) throws -> [[String: Any]] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        return obj["cases"] as! [[String: Any]]
    }

    /// U-30 Word count equals the server rule (testdata/wordcount.json).
    func testWordCountFixture() throws {
        for c in try fixture("wordcount.json") {
            let text = c["text"] as! String
            XCTAssertEqual(WordCount.count(text), c["words"] as? Int, "\(text.debugDescription)")
        }
    }

    /// U-31 Match key equals the server rule (internal/domain/dictionary/testdata/match_key.json).
    func testMatchKeyFixture() throws {
        for c in try fixture("match_key.json") {
            XCTAssertEqual(DictionaryVocabulary.matchKey(c["input"] as! String), c["key"] as? String, c["name"] as? String ?? "")
        }
    }

    // MARK: Dictionary store

    private func store(_ device: UUID = UUID()) -> DictionaryStore {
        DictionaryStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("dict-\(UUID().uuidString)/terms.json"), deviceID: device)
    }

    /// U-32 Migration from settings keeps order, sources and dates; projection writes them back.
    func testMigrationAndProjection() throws {
        var settings = DictationSettings()
        settings.vocabulary = ["Kubernetes", "gRPC", "Claude Code"]
        settings.termSources = ["gRPC": "auto"]
        settings.recordTermSave("Claude Code", at: Date(timeIntervalSince1970: 100))
        let device = UUID()
        let s = store(device)
        XCTAssertTrue(s.migrate(from: settings))
        XCTAssertFalse(s.migrate(from: settings), "migration runs once")
        XCTAssertEqual(s.entries.map(\.term), ["Kubernetes", "gRPC", "Claude Code"])
        XCTAssertEqual(s.entries.map { $0.sources.first?.kind }, [.manual, .auto, .manual])
        XCTAssertEqual(s.entries.map { $0.sources.first?.deviceID }, [device, device, device])
        XCTAssertNil(s.entries[0].createdAt, "unknown dates stay unknown")
        XCTAssertEqual(s.entries[2].createdAt, Date(timeIntervalSince1970: 100))

        _ = s.add("Swift", source: .imported)
        var projected = settings
        s.project(into: &projected)
        XCTAssertEqual(projected.vocabulary, ["Kubernetes", "gRPC", "Claude Code", "Swift"])
        XCTAssertEqual(projected.termSources["Swift"], "manual", "import shows as manual to older versions")
        XCTAssertEqual(projected.termSources["gRPC"], "auto")
        XCTAssertNotNil(projected.termTimestamps["Swift"])

        // The store survives a restart.
        let reopened = DictionaryStore(url: s.url, deviceID: device)
        XCTAssertEqual(reopened.entries.map(\.localID), s.entries.map(\.localID))
        XCTAssertEqual(reopened.entries.map(\.sources.count), s.entries.map(\.sources.count))
        XCTAssertEqual(reopened.entries.map { $0.updatedAt.cloudMillis }, s.entries.map { $0.updatedAt.cloudMillis })
    }

    /// U-33 Downgrade, edit in the old version, upgrade again: added words are added, removed words deleted,
    /// disabled (over-capacity) terms are kept.
    func testReconcileAfterDowngrade() {
        var settings = DictationSettings()
        settings.vocabulary = ["A1", "B2", "C3"]
        let s = store()
        s.migrate(from: settings)
        let c = s.entry(term: "C3")!
        s.setEnabled(c.localID, false)
        s.project(into: &settings)
        XCTAssertEqual(settings.vocabulary, ["A1", "B2"])
        settings.vocabulary = ["B2", "D4"]            // edited by 0.6.7
        XCTAssertTrue(s.migrate(from: settings))
        XCTAssertEqual(s.entries.map(\.term), ["B2", "C3", "D4"])
        XCTAssertEqual(s.entry(term: "C3")?.enabled, false)
    }

    /// U-34 Editing: same key adds a source; learned duplicates change nothing; rename duplicates refused;
    /// undo removes a learned term or only its new source; capacity is 5,000 enabled terms.
    func testEditing() {
        let device = UUID()
        let s = store(device)
        let first = s.add("kubernetes", source: .manual)!
        XCTAssertTrue(first.created)
        XCTAssertNil(s.add("kubernetes", source: .auto), "learning an existing term changes nothing")
        let more = s.add("Kubernetes", source: .auto)!
        XCTAssertFalse(more.created)
        XCTAssertEqual(s.entry(term: "Kubernetes")?.term, "Kubernetes")
        XCTAssertEqual(s.entry(term: "Kubernetes")?.sources.map(\.kind), [.manual, .auto])
        s.undo(more)
        XCTAssertEqual(s.entry(term: "kubernetes")?.sources.map(\.kind), [.manual])
        XCTAssertEqual(s.entry(term: "kubernetes")?.term, "kubernetes")
        let learned = s.add("gRPC", source: .auto, hold: 30)!
        XCTAssertNotNil(s.entry(learned.localID)?.holdUntil)
        XCTAssertLessThanOrEqual(s.entry(learned.localID)!.holdUntil!.timeIntervalSinceNow, 10.5, "hold is at most 10 s")
        s.undo(learned)
        XCTAssertNil(s.entry(term: "gRPC"))
        let other = s.add("Swift", source: .manual)!
        XCTAssertEqual(s.rename(other.localID, to: "KUBERNETES"), .duplicate)
        XCTAssertEqual(s.rename(other.localID, to: "SwiftUI"), .renamed)
        XCTAssertNil(s.add("   ", source: .manual))

        let full = store()
        var settings = DictationSettings()
        settings.vocabulary = (0..<DictionaryVocabulary.capacity).map { "term\($0)" }
        full.migrate(from: settings)
        XCTAssertNil(full.add("one-more", source: .manual), "5,000 enabled terms is the limit")
        full.setEnabled(full.entries[0].localID, false)
        XCTAssertNotNil(full.add("one-more", source: .manual))
        XCTAssertFalse(full.setEnabled(full.entries[0].localID, true), "cannot enable beyond capacity")
    }

    /// U-35 Device identity file is created once (0600) and reused.
    func testDeviceIdentityFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dev-\(UUID().uuidString)/device.json")
        let store = FileDeviceIdentityStore(url: url)
        let first = try store.loadOrCreate()
        XCTAssertEqual(try store.loadOrCreate(), first)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let info = StaticDeviceInfo(platform: "mac", model: "Mac15,3", osVersion: "15.2", appVersion: "0.7.0 (41)", defaultName: "Ken 的 MacBook Pro")
        XCTAssertEqual(info.clientHeader, "mac/0.7.0 (41)")
        XCTAssertEqual(info.cloudDevice(first).id, first.id.uuidString.lowercased())
        XCTAssertEqual(info.cloudDevice(first, name: String(repeating: "长", count: 60)).name.count, 40)
    }

    func testUsageReportFiltersZeroItems() throws {
        let raw = """
        {
          "period": "day",
          "timezone": "Asia/Shanghai",
          "items": [
            {"period": "2026-12-17", "requests": 0, "input_tokens": 0, "output_tokens": 0, "total_tokens": 0, "audio_seconds": 0},
            {"period": "2026-12-18", "requests": 2, "input_tokens": 832, "output_tokens": 48, "total_tokens": 880, "audio_seconds": 0},
            {"period": "2026-12-19", "requests": 0, "input_tokens": 0, "output_tokens": 0, "total_tokens": 0, "audio_seconds": 5}
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let report = try decoder.decode(UsageReport.self, from: Data(raw.utf8))
        XCTAssertEqual(report.items.count, 3)
        XCTAssertEqual(report.activeItems.map(\.period), ["2026-12-18", "2026-12-19"])
    }
}
