import DictationContracts
import Foundation
import HeyTypeCloud
@testable import AppUI
import XCTest

final class DictionaryCapacityTests: XCTestCase {
    private func fixture(_ count: Int) -> DictationSettings {
        var settings = DictationSettings()
        settings.vocabulary = (0..<count).map { "Sample\($0)" }
        return settings
    }

    func testD01CapacityUsesWholeDictionaryAndHasLocalizedNotices() {
        XCTAssertEqual(DictionaryVocabulary.capacity, 5_000)
        XCTAssertEqual(DictionaryVocabulary.transcribeLimit, 1_000)
        XCTAssertEqual(DictionaryCapacity(count: 23).counter, "23 / 5,000")
        XCTAssertEqual(DictionaryCapacity(count: 5_001).counter, "5,001 / 5,000")
        XCTAssertEqual(DictionaryCapacity(count: 5_000).notice(.chinese), "词典已满。删除部分词条后可继续添加。")
        XCTAssertTrue(DictionaryCapacity(count: 5_000).notice(.english)?.contains("Dictionary full") == true)
        for count in [0, 23, 999, 1_000, 1_001, 4_999, 5_000, 5_001] {
            let state = DictionaryCapacity(count: count)
            XCTAssertEqual(state.remaining, max(0, 5_000 - count))
            XCTAssertEqual(state.isFull, count >= 5_000)
            for lang in [InterfaceLanguage.chinese, .english] {
                XCTAssertEqual(state.notice(lang) != nil, state.isFull)
                XCTAssertTrue(state.explanation(lang).contains("5,000"))
                if count > 5_000 { XCTAssertTrue(state.notice(lang)?.contains("5,001") == true) }
            }
        }
    }

    func testD02ManualLearningAndUndoCompeteForLastSlot() throws {
        var settings = fixture(4_999)
        try TermEditor.save(" Test Name ", in: &settings)
        XCTAssertEqual(settings.vocabulary.last, "Test Name")
        XCTAssertNil(VocabularyChange.apply("Extra", to: &settings.vocabulary))
        do { try TermEditor.save("Extra", in: &settings); XCTFail("Manual overflow") }
        catch TermEditor.Issue.full {}
        do { try TermEditor.save("TEST NAME", in: &settings); XCTFail("Duplicate") }
        catch TermEditor.Issue.duplicate {}
        do { try TermEditor.save("  ", in: &settings); XCTFail("Invalid") }
        catch TermEditor.Issue.invalid {}
        let spelling = try XCTUnwrap(VocabularyChange.apply("SAMPLE2", to: &settings.vocabulary))
        XCTAssertEqual(settings.vocabulary[2], "SAMPLE2")
        spelling.undo(in: &settings.vocabulary)
        XCTAssertEqual(settings.vocabulary[2], "Sample2")
        try TermEditor.save("Reviewed", replacing: "Test Name", in: &settings)
        XCTAssertEqual(settings.termSources["Reviewed"], "manual")
        let removal = try XCTUnwrap(TermEditor.remove("Reviewed", in: &settings))
        let learned = try XCTUnwrap(VocabularyChange.apply("New term", to: &settings.vocabulary))
        let full = settings
        do { try removal.restore(&settings); XCTFail("Undo exceeded capacity") }
        catch TermEditor.Issue.full {}
        XCTAssertEqual(settings, full)
        learned.undo(in: &settings.vocabulary)
        try removal.restore(&settings)
        XCTAssertEqual(settings.vocabulary.count, 5_000)
        XCTAssertEqual(settings.vocabulary.last, "Reviewed")
        XCTAssertEqual(settings.termSources["Reviewed"], "manual")
    }

    func testD03PreviewCountsAndPartialImportRequireConsent() throws {
        var settings = fixture(4_998)
        let prior = settings
        let csv = "word\r\nSample0\r\nGreen\r\n\r\nGREEN\r\n Blue \r\nRed\r\nred\r\nYellow\r\n"
            + String(repeating: "x", count: 97) + "\r\n"
        let rows = try DictionaryCSV.decode(Data(csv.utf8))
        let plan = DictionaryImport(rows, current: settings.vocabulary)
        XCTAssertEqual(plan.invalid, 2)
        XCTAssertEqual(plan.duplicates, 3)
        XCTAssertEqual(plan.overflow, 2)
        XCTAssertEqual(plan.additions, ["Green", "Blue"])
        XCTAssertFalse(plan.apply(to: &settings))
        XCTAssertEqual(settings, prior)
        XCTAssertTrue(plan.apply(to: &settings, allowPartial: true))
        XCTAssertEqual(settings.vocabulary, prior.vocabulary + ["Green", "Blue"])
        XCTAssertEqual(settings.termSources, ["Green": "manual", "Blue": "manual"])
        XCTAssertFalse(plan.apply(to: &settings, allowPartial: true))
        XCTAssertEqual(settings.vocabulary.count, 5_000)
    }

    func testD03StalePreviewCannotOverwriteAutomaticLearning() throws {
        var settings = fixture(4_998)
        let preview = DictionaryImport(["A", "B", "C"], current: settings.vocabulary)
        _ = try XCTUnwrap(VocabularyChange.apply("a", to: &settings.vocabulary))
        let afterLearning = settings
        XCTAssertFalse(preview.apply(to: &settings, allowPartial: true))
        XCTAssertEqual(settings, afterLearning)
        let updated = DictionaryImport(preview.rows, current: settings.vocabulary)
        XCTAssertEqual(updated.additions, ["B"])
        XCTAssertEqual(updated.duplicates, 1)
        XCTAssertEqual(updated.overflow, 1)
        try TermEditor.save("New spelling", replacing: "a", in: &settings)
        XCTAssertFalse(updated.apply(to: &settings, allowPartial: true))
        let final = DictionaryImport(preview.rows, current: settings.vocabulary)
        XCTAssertTrue(final.apply(to: &settings, allowPartial: true))
        XCTAssertEqual(settings.vocabulary.last, "A")
        XCTAssertEqual(settings.vocabulary.count, 5_000)
    }

    func testD03CSVSizeEncodingAndMissingColumnProtection() throws {
        do { _ = try DictionaryCSV.decode(Data(repeating: 0, count: 1_048_577)); XCTFail("Oversized CSV") }
        catch DictionaryCSV.ImportError.fileTooLarge {}
        do { _ = try DictionaryCSV.decode(Data([0xFF, 0xFF, 0xFF])); XCTFail("Invalid UTF-8") }
        catch DictionaryCSV.ImportError.invalidEncoding {}
        let input = "\r\nsource,word\r\na,alpha\r\nb\r\nc,\r\nd,bravo\r\n"
        let plan = DictionaryImport(try DictionaryCSV.decode(Data(input.utf8)), current: [])
        XCTAssertEqual(plan.additions, ["alpha", "bravo"])
        XCTAssertEqual(plan.invalid, 2)
    }

    func testD04LegacyExcessPreservedThroughSaveExportAndCleanup() throws {
        let legacy = fixture(5_001)
        var settings = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(settings.vocabulary, legacy.vocabulary)
        XCTAssertEqual(try DictionaryCSV.decode(DictionaryCSV.encode(settings.vocabulary)), legacy.vocabulary)
        XCTAssertNil(VocabularyChange.apply("Extra", to: &settings.vocabulary))
        try TermEditor.save("Renamed", replacing: "Sample0", in: &settings)
        XCTAssertEqual(settings.vocabulary.first, "Renamed")
        XCTAssertEqual(settings.vocabulary.count, 5_001)
        XCTAssertEqual(DictionaryImport(["Another"], current: settings.vocabulary).overflow, 1)
        _ = TermEditor.remove("Sample1", in: &settings)
        do { try TermEditor.save("Extra", in: &settings); XCTFail("Added while full") }
        catch TermEditor.Issue.full {}
        _ = TermEditor.remove("Sample2", in: &settings)
        try TermEditor.save("Extra", in: &settings)
        XCTAssertEqual(settings.vocabulary.last, "Extra")
        XCTAssertEqual(settings.vocabulary.count, 5_000)
    }

    func testD05SelectionFollowsInsertionOrderAcrossFiltersCorrectionsAndUndo() throws {
        var settings = fixture(4_997)
        let csv = DictionaryImport(["Panel", "Sample47", "Window"], current: settings.vocabulary)
        XCTAssertTrue(csv.apply(to: &settings))
        _ = try XCTUnwrap(VocabularyChange.apply("Swift", to: &settings.vocabulary))
        settings.termSources["Swift"] = "auto"
        try TermEditor.save("New spelling", replacing: "Sample42", in: &settings)
        try TermEditor.save("WINDOW", replacing: "Window", in: &settings)
        let deletion = try XCTUnwrap(TermEditor.remove("Sample4000", in: &settings))
        try deletion.restore(&settings)
        XCTAssertEqual(WordFilter.manual.terms(settings, query: "panel"), ["Panel"])
        XCTAssertEqual(WordFilter.auto.terms(settings, query: ""), ["Swift"])

        let snapshot = settings.vocabulary
        let lastThousand = Array(snapshot.suffix(1_000))
        let lastTwoThousand = Array(snapshot.suffix(2_000))
        XCTAssertEqual(lastThousand.first, "Sample4000")
        XCTAssertEqual(Array(lastThousand.suffix(3)), ["Panel", "WINDOW", "Swift"])
        for choice in GoogleDictationModel.allCases {
            let route = SpeechRoute(provider: .google, mode: .dictate, googleModel: choice)
            let verbatim = SpeechRoute(provider: .google, mode: .verbatim, googleModel: choice)
            XCTAssertEqual(route.terms(snapshot), choice == .transcribe ? lastThousand : snapshot)
            XCTAssertEqual(verbatim.terms(snapshot), lastThousand)
        }
        XCTAssertEqual(SpeechRoute(provider: .qwen, mode: .dictate, googleModel: .hydrogen4).terms(snapshot), snapshot)
        XCTAssertEqual(SpeechRoute(provider: .qwen, mode: .verbatim, googleModel: .hydrogen4).terms(snapshot), lastTwoThousand)
        XCTAssertEqual(SpeechRoute(provider: .openAI, mode: .dictate, googleModel: .hydrogen4).terms(snapshot), snapshot)
        XCTAssertEqual(settings.vocabulary, snapshot)
    }

    func testProviderFollowingEffectiveLimitsAndOverLimitNotices() {
        var settings = DictationSettings()

        // HeyType Cloud defaults to 5,000 when /v1/config has not been fetched, and uses server limit when present.
        settings.serviceRoute = .cloud
        settings.provider = .openAI
        XCTAssertEqual(DictionaryCapacity.effectiveLimit(for: settings, cloudLimit: nil), 5_000)
        XCTAssertEqual(DictionaryCapacity.effectiveLimit(for: settings, cloudLimit: 2_000), 2_000)
        XCTAssertEqual(DictionaryCapacity.effectiveLimit(for: settings, cloudLimit: 5_000), 5_000)

        // Own API Key supports unified 5,000 dictionary terms across Google, Qwen, and OpenAI.
        settings.serviceRoute = .byok
        settings.provider = .google
        XCTAssertEqual(DictionaryCapacity.effectiveLimit(for: settings, cloudLimit: 2_000), 5_000)
        settings.provider = .qwen
        XCTAssertEqual(DictionaryCapacity.effectiveLimit(for: settings, cloudLimit: nil), 5_000)
        settings.provider = .openAI
        XCTAssertEqual(DictionaryCapacity.effectiveLimit(for: settings, cloudLimit: nil), 5_000)

        // Counter, full-gating, and over-limit reminder vary with N (blocking new additions once count >= N).
        let withinQwen = DictionaryCapacity(count: 34, totalCount: 34, providerLimit: 2_000, serviceRoute: .byok, provider: .qwen)
        XCTAssertEqual(withinQwen.counter, "34 / 2,000")
        XCTAssertNil(withinQwen.notice(.chinese))
        XCTAssertFalse(withinQwen.isFull)
        XCTAssertEqual(withinQwen.remaining, 1_966)

        let exactQwenFull = DictionaryCapacity(count: 2_000, totalCount: 2_000, providerLimit: 2_000, serviceRoute: .byok, provider: .qwen)
        XCTAssertTrue(exactQwenFull.isFull)
        XCTAssertEqual(exactQwenFull.remaining, 0)
        XCTAssertEqual(exactQwenFull.notice(.chinese), "词典已满。删除部分词条后可继续添加。")

        let overGoogle = DictionaryCapacity(count: 1_205, totalCount: 1_205, providerLimit: 1_000, serviceRoute: .byok, provider: .google)
        XCTAssertEqual(overGoogle.counter, "1,205 / 1,000")
        XCTAssertTrue(overGoogle.isFull, "Over-limit dictionary after provider switch must forbid adding new terms")
        XCTAssertEqual(overGoogle.remaining, 0)
        XCTAssertEqual(
            overGoogle.notice(.chinese),
            "当前词条总数（1,205）已超过 Google 支持的 1,000 条上限，只使用最近添加的 1,000 个词条，且不能再新增（删除至 1,000 条以下后可继续添加）。"
        )
        XCTAssertTrue(overGoogle.notice(.english)?.contains("1,000 most recently added terms") == true)
        XCTAssertTrue(overGoogle.notice(.english)?.contains("cannot be added") == true)

        let overQwen = DictionaryCapacity(count: 2_300, totalCount: 2_300, providerLimit: 2_000, serviceRoute: .cloud, provider: .qwen)
        XCTAssertEqual(overQwen.counter, "2,300 / 2,000")
        XCTAssertTrue(overQwen.isFull)
        XCTAssertEqual(
            overQwen.notice(.chinese),
            "当前词条总数（2,300）已超过 HeyType 云端 支持的 2,000 条上限，只使用最近添加的 2,000 个词条，且不能再新增（删除至 2,000 条以下后可继续添加）。"
        )

        // Store & CSV import also enforce the active provider limit N, while keeping existing over-limit terms intact.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dict-limit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = DictionaryStore(url: tmp.appendingPathComponent("dictionary.json"), deviceID: UUID())
        for i in 0..<5 {
            XCTAssertNotNil(store.add("Word\(i)", source: .manual, limit: 5))
        }
        XCTAssertNil(store.add("Word5", source: .manual, limit: 5), "Cannot add past active provider limit")
        XCTAssertThrowsError(try TermEditor.save("Word6", in: store, limit: 5)) { err in
            XCTAssertEqual(err as? TermEditor.Issue, .full)
        }
        let blockedImport = DictionaryImport(["Extra1", "Extra2"], store: store, limit: 5)
        XCTAssertEqual(blockedImport.additions, [])
        XCTAssertEqual(blockedImport.overflow, 2)

        // Detailed info prompt explains active service/provider, limit, and over-limit behavior WITHOUT confusing 5,000 text on 1,000/2,000 providers.
        settings.serviceRoute = .cloud
        settings.provider = .qwen
        let cloudInfo = DictionaryCapacity.current(count: 34, totalCount: 34, settings: settings, cloudLimit: 2_000)
        XCTAssertEqual(cloudInfo.serviceHeader(.chinese), "当前服务：HeyType 云端")
        XCTAssertEqual(cloudInfo.infoLines(.chinese).count, 2)
        XCTAssertFalse(cloudInfo.explanation(.chinese).contains("Qwen"), "Cloud explanation must not leak underlying provider")
        XCTAssertFalse(cloudInfo.explanation(.chinese).contains("5,000"), "2,000-limit explanation must not confuse user with 5,000")
        XCTAssertTrue(cloudInfo.explanation(.chinese).contains("2,000"))

        settings.serviceRoute = .byok
        settings.provider = .google
        let googleInfo = DictionaryCapacity.current(count: 34, totalCount: 34, settings: settings)
        XCTAssertEqual(googleInfo.serviceHeader(.chinese), "当前服务：自定义 Key · Google")
        XCTAssertTrue(googleInfo.explanation(.chinese).contains("5,000"))
        XCTAssertTrue(googleInfo.explanation(.chinese).contains("1,000"))

        settings.provider = .qwen
        let qwenInfo = DictionaryCapacity.current(count: 34, totalCount: 34, settings: settings)
        XCTAssertEqual(qwenInfo.serviceHeader(.chinese), "当前服务：自定义 Key · Qwen")
        XCTAssertTrue(qwenInfo.explanation(.chinese).contains("5,000"))
        XCTAssertTrue(qwenInfo.explanation(.chinese).contains("2,000"))

        settings.provider = .openAI
        let openAIInfo = DictionaryCapacity.current(count: 34, totalCount: 34, settings: settings)
        XCTAssertEqual(openAIInfo.serviceHeader(.chinese), "当前服务：自定义 Key · OpenAI")
        XCTAssertTrue(openAIInfo.explanation(.chinese).contains("5,000"))
        XCTAssertTrue(openAIInfo.explanation(.chinese).contains("998"))
    }
}
