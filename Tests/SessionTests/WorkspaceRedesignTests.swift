import Foundation
import DictationContracts
@testable import AppUI
import XCTest

final class WorkspaceRedesignTests: XCTestCase {
    @MainActor func testHT13AGridFitsThreeColumnsAtBaselineAndResizes() {
        let margins: CGFloat = 189 + 48
        XCTAssertEqual(DictionaryView.columnCount(width: 735 - margins), 2)
        XCTAssertEqual(DictionaryView.columnCount(width: 805 - margins), 3)
        XCTAssertEqual(DictionaryView.columnCount(width: 1150 - margins), 4)
    }

    func testHT13BWordOriginFilterSearchEditUndoAndPersistence() throws {
        var settings = DictationSettings()
        settings.vocabulary = ["青松站", "Octo"]
        settings.termSources = ["Octo": "auto"]
        try TermEditor.save("  Pinewood ", in: &settings)
        try TermEditor.save("OCTO", replacing: "Octo", in: &settings)
        XCTAssertNil(settings.termSources["Octo"])
        XCTAssertEqual(WordFilter.auto.terms(settings, query: "oc"), ["OCTO"])
        XCTAssertEqual(WordFilter.manual.terms(settings, query: "WOOD "), ["Pinewood"])
        XCTAssertEqual(WordFilter.all.terms(settings, query: "  "), ["青松站", "OCTO", "Pinewood"])

        let removal = try XCTUnwrap(TermEditor.remove("OCTO", in: &settings))
        XCTAssertNil(settings.termSources["OCTO"])
        try TermEditor.save("Fir", in: &settings)
        try removal.restore(&settings)
        let saved = try JSONEncoder().encode(settings)
        let restored = try JSONDecoder().decode(DictationSettings.self, from: saved)
        XCTAssertEqual(restored.vocabulary, ["青松站", "OCTO", "Pinewood", "Fir"])
        XCTAssertEqual(restored.termSources, ["OCTO": "auto", "Pinewood": "manual", "Fir": "manual"])
    }

    func testHT13BRejectsStaleEditsAndUndoThatWouldIntroduceADuplicate() throws {
        var settings = DictationSettings()
        try TermEditor.save("Mars", in: &settings)
        let change = try XCTUnwrap(TermEditor.remove("Mars", in: &settings))
        try TermEditor.save("MARS", in: &settings)
        let expected = settings
        do { try change.restore(&settings); XCTFail("Unexpected overwrite") }
        catch TermEditor.Issue.duplicate {}
        do { try TermEditor.save("Saturn", replacing: "Mars", in: &settings); XCTFail("Stale edit") }
        catch TermEditor.Issue.stale {}
        XCTAssertEqual(settings, expected)
    }

    func testHT13CCSVOriginsDeduplicationAndQuotedRoundTripBeyond64() throws {
        var settings = DictationSettings()
        let raw = ["Alpha", "ALPHA", "  ", "Pine, Inc.", #"A "quoted" term"#, String(repeating: "X", count: 97)]
        let parsed = try DictionaryCSV.decode(DictionaryCSV.encode(raw))
        let initial = DictionaryImport(parsed, current: settings.vocabulary)
        XCTAssertEqual(initial.additions.count, 3)
        XCTAssertTrue(initial.apply(to: &settings))
        XCTAssertEqual(WordFilter.manual.terms(settings, query: ""), ["Alpha", "Pine, Inc.", #"A "quoted" term"#])
        do { _ = try DictionaryCSV.decode(Data("word\n\"unfinished".utf8)); XCTFail("Malformed CSV") }
        catch DictionaryCSV.ImportError.malformedCSV {}
        let imported = (1...1000).map { "样词\($0)" }
        let words = try DictionaryCSV.decode(DictionaryCSV.encode(imported + ["Alpha", "样词1000"]))
        let batch = DictionaryImport(words, current: settings.vocabulary)
        XCTAssertEqual(batch.additions.count, 1000)
        XCTAssertTrue(batch.apply(to: &settings))
        try TermEditor.save("Extra", in: &settings)
        try TermEditor.save("ALPHA", replacing: "Alpha", in: &settings)
        XCTAssertEqual(settings.vocabulary.count, 1004)
        XCTAssertEqual(settings.vocabulary.last, "Extra")
        XCTAssertEqual(settings.termSources["样词1000"], "manual")
        let removed = try XCTUnwrap(TermEditor.remove("样词65", in: &settings))
        try removed.restore(&settings)
        let saved = try JSONEncoder().encode(settings)
        let reloaded = try JSONDecoder().decode(DictationSettings.self, from: saved)
        XCTAssertEqual(reloaded, settings)
        XCTAssertEqual(WordFilter.manual.terms(reloaded, query: "样词").count, 1000)
        XCTAssertEqual(settings.termSources["ALPHA"], "manual")
        XCTAssertNil(settings.termSources["Alpha"])
        XCTAssertEqual(try DictionaryCSV.decode(DictionaryCSV.encode(settings.vocabulary)), settings.vocabulary)
    }

    func testHT14AHomeShowsEveryModeOnceInShortcutOrder() {
        let expected: [DictationMode] = [.dictate, .translate, .ask, .verbatim, .rewrite]
        for language in [InterfaceLanguage.chinese, .english] {
            let rows = HomeAction.rows(in: language)
            XCTAssertEqual(rows.map(\.mode), expected)
            XCTAssertEqual(Set(rows.map(\.mode)), Set(DictationMode.allCases))
            XCTAssertEqual(rows.compactMap { DictationSettings.defaultShortcuts[$0.mode]?.first?.label },
                           ["Fn", "Fn + Left Shift", "Fn + Space", "Fn + V", "Fn + R"])
            XCTAssertTrue(rows.allSatisfy { !$0.icon.isEmpty && !$0.subtitle.isEmpty })
        }
    }

    func testHT14BNavigationAndLocalizedSettingsCoverAllSectionsOnce() {
        XCTAssertEqual(WorkspacePage.mainPages, [.home, .history, .dictionary])
        XCTAssertEqual(WorkspacePage.settingsPages, [.account, .general, .shortcuts, .languages, .audio,
                                                     .personalization, .connection, .privacy, .version])
        XCTAssertEqual(Set(WorkspacePage.mainPages + WorkspacePage.settingsPages), Set(WorkspacePage.allCases))
        for language in [InterfaceLanguage.chinese, .english] {
            for page in WorkspacePage.allCases {
                XCTAssertFalse(page.title(language).isEmpty)
                XCTAssertFalse(page.icon.isEmpty)
            }
        }
    }

    func testHT14BShortcutEditorRejectsDuplicateGesturesAndPreservesBackups() throws {
        var shortcuts = DictationSettings.defaultShortcuts
        let fn = try XCTUnwrap(shortcuts[.dictate]?.first)
        XCTAssertEqual(ShortcutEditor.assign(fn, to: .translate, index: nil, in: &shortcuts), .dictate)
        XCTAssertEqual(shortcuts, DictationSettings.defaultShortcuts)
        XCTAssertNil(ShortcutEditor.assign(fn, to: .dictate, index: 0, in: &shortcuts))
        let backup = ShortcutBinding(keyCode: 23, modifiers: ShortcutModifier.function, label: "Fn + 5")
        XCTAssertNil(ShortcutEditor.assign(backup, to: .dictate, index: nil, in: &shortcuts))
        XCTAssertEqual(ShortcutEditor.assign(backup, to: .dictate, index: 0, in: &shortcuts), .dictate)
        XCTAssertEqual(shortcuts[.dictate], [fn, backup])
    }

    func testHT14DHomeActivityCountsOriginalSuccessOnceAndRespectsRetention() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func recording(_ daysAgo: Int, _ seconds: TimeInterval, _ text: String, status: HistoryStatus = .success) -> HistoryEntry {
            HistoryEntry(date: now.addingTimeInterval(-86400 * Double(daysAgo)), mode: .dictate,
                         provider: .openAI, appName: nil, text: text, audioDuration: seconds, status: status)
        }
        var first = recording(1, 2, "松树")
        first.attempts = [.init(provider: .openAI, mode: .dictate, text: "松树"),
                          .init(provider: .openAI, mode: .dictate, text: "另一段重试文字")]
        let items = [first, recording(3, 3, "杉树"), recording(8, 6, "过期"), recording(1, 3, "", status: .failed)]
        let activity = try XCTUnwrap(HomeActivity(history: items, retention: .days30, now: now))
        XCTAssertEqual(activity.count, 2)
        XCTAssertEqual(activity.duration, 5)
        XCTAssertEqual(activity.characters, 4)
        XCTAssertEqual(activity.days, 4)
        XCTAssertEqual(activity.time(.chinese), "5 秒")
        XCTAssertEqual(activity.time(.english), "5s")
        let kept = try XCTUnwrap(HomeActivity(history: [first], retention: .days30, now: now))
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept.days, 2)
        XCTAssertEqual(HomeActivity(history: items, retention: .day1, now: now), kept)
        XCTAssertNil(HomeActivity(history: items, retention: .disabled, now: now))
    }
}
