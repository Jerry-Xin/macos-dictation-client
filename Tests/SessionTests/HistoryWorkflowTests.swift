import Foundation
import CryptoKit
@testable import LocalData
@testable import AppUI
import DictationContracts
import SessionCore
import XCTest

private actor LateResponse: SpeechProvider {
    nonisolated let id = ProviderID.openAI
    var calls = 0
    var request: ProviderRequest?
    func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
        self.request = request
        calls += 1
        try? await Task.sleep(for: .milliseconds(80))
        return "请查询 Cloud Code"
    }
}

final class HistoryWorkflowTests: XCTestCase {
    private let original = "请查一下 Cloud Code"
    private let final = "请查一下 Claude Code"
    private func row(_ text: String, mode: DictationMode = .dictate, date: Date = Date()) -> HistoryEntry {
        HistoryEntry(date: date, mode: mode, provider: .google, appName: nil, text: text, audioDuration: 1, hasAudio: true)
    }

    func testHT01DefaultAndLegacySettingsKeepRetentionAndBindings() throws {
        let defaults = try JSONDecoder().decode(DictationSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(defaults.historyRetention, .days30)
        XCTAssertEqual(defaults.observationSeconds, 60)
        XCTAssertTrue(defaults.saveFinalText)
        XCTAssertTrue(DictationSettings().savesSubmission)
        for policy in HistoryRetention.allCases {
            var settings = DictationSettings()
            settings.historyRetention = policy
            settings.vocabulary = ["青松站"]
            settings.shortcuts[.ask] = [.init(keyCode: 1, modifiers: 4, label: "Test")]
            settings.followsProvider = true
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String:Any])
            for key in ["observationSeconds","termSources","saveFinalText"] { json.removeValue(forKey: key) }
            let migrated = try JSONDecoder().decode(DictationSettings.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(settings, migrated)
            XCTAssertEqual(try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(migrated)), migrated)
        }
    }

    @MainActor func testHT01FinalTextDefaultAndExplicitOptOutSurviveRestart() throws {
        let domain = "HeyType.tests." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        func load() -> DictationSettings { LocalSettings(defaults: prefs).load() }
        XCTAssertTrue(load().saveFinalText)
        prefs.set(Data(#"{"historyRetention":"days7","learnDictionaryCorrections":false}"#.utf8),
                  forKey: "dictation.settings.v1")
        var settings = load()
        XCTAssertEqual(settings.historyRetention, .days7)
        XCTAssertTrue(settings.savesSubmission)
        XCTAssertTrue(settings.observesSubmission)
        XCTAssertFalse(settings.learnDictionaryCorrections)
        for choice in [false, true, false] {
            settings.saveFinalText = choice
            LocalSettings(defaults: prefs).save(settings)
            settings = load()
            XCTAssertEqual(settings.saveFinalText, choice)
            XCTAssertEqual(settings.observesSubmission, choice)
            XCTAssertEqual(settings.historyRetention, .days7)
        }
    }

    func testHT07NoHistoryOverridesNewDefaultEvenAfterMigration() throws {
        let data = Data(#"{"historyRetention":"disabled","learnDictionaryCorrections":false}"#.utf8)
        let settings = try JSONDecoder().decode(DictationSettings.self, from: data)
        XCTAssertTrue(settings.saveFinalText)
        XCTAssertFalse(settings.savesSubmission)
        XCTAssertFalse(settings.observesSubmission)
        let restarted = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(restarted.savesSubmission)
        XCTAssertFalse(restarted.observesSubmission)
    }

    @MainActor func testHT02RetentionCountIncludesAudioAndExpiredRows() {
        let now = Date()
        let items = [0.5,2,8,31].map { row(original, date: now.addingTimeInterval(-86400 * $0)) }
        for (policy, count) in [(HistoryRetention.forever,0),(.days30,1),(.days7,2),(.day1,3),(.disabled,4)] {
            XCTAssertEqual(HistoryRetentionPicker.removed(items, policy, now: now), count)
        }
    }

    func testHT03LocalDayGroupingAndSearchPreserveFirstOutput() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
        let midnight = calendar.startOfDay(for: Date())
        var entries = DictationMode.allCases.enumerated().map { index, mode in
            row(original, mode: mode, date: midnight.addingTimeInterval(Double(index) - 1))
        }
        entries[0].submission = HistorySubmission(entryIDs: [entries[0].id], text: final, action: "search")
        var failed = row("", date: midnight.addingTimeInterval(4))
        failed.status = .failed
        entries.append(failed)
        let groups = HistoryFilter.all.sections(entries, query: "", calendar: calendar)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.first?.rows.first?.id, failed.id)
        XCTAssertEqual(HistoryFilter.all.sections(entries, query: "Claude").first?.rows.first?.line(.chinese), original)
        XCTAssertEqual(HistoryFilter.all.sections(entries, query: "Cloud").flatMap(\.rows).count, 5)
        for (filter,count) in [(HistoryFilter.speech,3),(.translate,1),(.ask,1),(.rewrite,1),(.failures,1)] {
            XCTAssertEqual(entries.filter { filter.matches($0, query: "") }.count, count)
        }
        XCTAssertEqual(HistoryPresentation.difference(original, final), "Cloud → Claude")
        XCTAssertNil(HistoryPresentation.difference(original, original))
        XCTAssertEqual(HistoryPresentation.difference("", "站"), "∅ → 站")
        XCTAssertEqual(HistoryPresentation.difference("青松战", "青松站"), "战 → 站")
    }

    func testHT05LateDeletedRetriesAndSelectionGuard() throws {
        var e = row("", mode: .rewrite)
        e.requiresSelection = true
        e.append(.init(provider: .google, mode: .rewrite, status: .failed))
        var records = [e]
        let data = Data([7])
        do {
            _ = try HistoryPipeline.retryRequest(for: e, wav: data, mode: .rewrite, settings: .init())
            XCTFail("Missing selection")
        } catch { XCTAssertEqual(error as? DictationError, .invalidRequest) }
        let q = try HistoryPipeline.retryRequest(for: e, wav: data, mode: .verbatim, settings: .init())
        XCTAssertNil(q.selectedText)
        XCTAssertTrue(q.audio.hasSpeech)
        XCTAssertEqual(q.audio.wav, data)
        let response = HistoryPipeline.attempt(q, provider: .openAI, text: original, language: .chinese)
        XCTAssertTrue(HistoryEvent.complete(e.id, response).apply(to: &records))
        XCTAssertFalse(HistoryEvent.complete(e.id, response).apply(to: &records))
        XCTAssertEqual(records.first?.original?.provider, .openAI)
        XCTAssertEqual(records.first?.attempts.count, 2)
        HistoryEvent.remove(e.id).apply(to: &records)
        XCTAssertFalse(HistoryEvent.complete(e.id, response).apply(to: &records))
        XCTAssertTrue(records.isEmpty)
    }

    func testHT07HT08IndependentObservationAndLearningFlags() {
        for learn in [true,false] {
            for save in [true,false] {
                var s = DictationSettings()
                s.saveFinalText = save
                s.learnDictionaryCorrections = learn
                XCTAssertEqual(s.observesSubmission, learn || save)
                XCTAssertEqual(s.savesSubmission, save)
                XCTAssertFalse(s.learns(original: original, edited: original))
                XCTAssertEqual(s.learns(original: original, edited: final), learn)
                s.historyRetention = .disabled
                XCTAssertFalse(s.savesSubmission)
                XCTAssertEqual(s.observesSubmission, learn)
                s.observationSeconds = 45
                XCTAssertEqual(try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(s)).observationSeconds, 45)
            }
        }
    }

    func testHT09CompositeOrderAndUndoPreserveConfirmedTextAndModel() {
        var entries = [row("Code"), row("Cloud "), row(" Code")]
        let ids = entries.map(\.id)
        var group = HistorySubmission(entryIDs: ids, text: "Claude Code", action: "send")
        group.original = "Cloud Code Code"
        XCTAssertTrue(HistoryEvent.submission(group).apply(to: &entries))
        XCTAssertFalse(HistoryEvent.submission(group).apply(to: &entries))
        HistoryEvent.learning(ids, "added", "gpt-6-luna").apply(to: &entries)
        HistoryEvent.learning(ids, "undone", nil).apply(to: &entries)
        XCTAssertTrue(entries.allSatisfy { $0.submission?.text == group.text && $0.submission?.original == group.original &&
            $0.submission?.correctionModel == "gpt-6-luna" && $0.submission?.learning == "undone" })
        XCTAssertTrue(entries.allSatisfy(HistoryPresentation.selectedForExport))
        HistoryEvent.remove(ids[1]).apply(to: &entries)
        XCTAssertEqual(entries.count, 2)
        XCTAssertFalse(entries.contains(where: HistoryPresentation.selectedForExport))
        XCTAssertFalse(HistoryEvent.submission(group).apply(to: &entries))
    }

    func testHT14ReleaseChecksDistinguishNetworkEmptyAndNumericVersions() {
        func result(_ version: String) -> ReleaseCheck {
            let response = #"[{"tag_name":"\#(version)","draft":false,"prerelease":false}]"#
            return .result(status: 200, data: Data(response.utf8), installed: "0.5.0")
        }
        XCTAssertEqual(result("v0.10.2"), .newer("0.10.2"))
        XCTAssertEqual(result("0.5.0"), .current)
        XCTAssertEqual(result("v0.4.3"), .current)
        XCTAssertEqual(result("bogus"), .unavailable)
        XCTAssertEqual(ReleaseCheck.result(status: 200, data: Data("[]".utf8), installed: "0.5.0"), .noRelease)
        XCTAssertEqual(ReleaseCheck.result(status: 403, data: Data(), installed: "0.5.0"), .unavailable)
    }

    @MainActor func testHT05RetryDoubleClickUsesOriginalAudioAndLateResponseCannotReviveRecord() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let device = DeviceAgreement { saved, peer in
            let key = try saved.map { try P256.KeyAgreement.PrivateKey(rawRepresentation: $0) } ?? P256.KeyAgreement.PrivateKey()
            return (key.rawRepresentation, try key.sharedSecretFromKeyAgreement(with: peer))
        }
        let store = LocalHistory(fileURL: root.appendingPathComponent("history.json"), device: device)
        let model = PreferencesModel(settings: .init())
        let controller = HistoryController(model: model, store: store)
        var e = row(original, mode: .translate)
        e.append(.init(provider: .google, mode: .translate, language: "zh", target: "French", text: original))
        e.submission = .init(entryIDs: [e.id], text: final, action: "search")
        let wav = HistoryAudio.header(pcmBytes: 3200) + Data(repeating: 0, count: 3200)
        controller.enqueue(.begin(e, wav))
        await withCheckedContinuation { c in controller.flush { c.resume() } }
        let provider = LateResponse()
        for _ in 0..<2 { controller.retry(e.id, using: provider, mode: .translate) { "mock" } }
        for _ in 0..<250 {
            if model.retrying.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let count = await provider.calls
        let request = await provider.request
        XCTAssertEqual(count, 1)
        XCTAssertEqual(request?.audio.wav, wav)
        XCTAssertEqual(request?.targetLanguage, "French")
        XCTAssertEqual(request?.languageHint, "zh")
        XCTAssertNil(request?.selectedText)
        XCTAssertEqual(model.history.first?.text, original)
        XCTAssertEqual(model.history.first?.submission?.text, final)
        XCTAssertEqual(model.history.first?.attempts.count, 2)
        controller.retry(e.id, using: provider, mode: .translate) { "mock" }
        for _ in 0..<100 {
            if await provider.calls == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        model.onDeleteHistory(e.id)
        await withCheckedContinuation { c in controller.flush { c.resume() } }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertTrue(try store.load(retention: .forever).isEmpty)
    }
}
