import DictationContracts
import Foundation
import LocalData
@testable import AppUI
import XCTest

final class TermTimestampTests: XCTestCase {
    private let first = Date(timeIntervalSince1970: 1_700_000_000)
    private let later = Date(timeIntervalSince1970: 1_700_000_060)

    func testEditPreservesCreationAndPositionAndNoOpDoesNotTouchDates() throws {
        var settings = DictationSettings()
        try TermEditor.save(" Alpha ", in: &settings, now: first)
        XCTAssertEqual(settings.termTimestamps["Alpha"]?.createdAt, first)
        XCTAssertEqual(settings.termTimestamps["Alpha"]?.updatedAt, first)
        try TermEditor.save("Beta", in: &settings, now: first)
        let snapshot = settings
        try TermEditor.save(" Alpha", replacing: "Alpha", in: &settings, now: later)
        do { try TermEditor.save("beta", replacing: "Alpha", in: &settings, now: later); XCTFail("duplicate") }
        catch TermEditor.Issue.duplicate {}
        XCTAssertEqual(settings, snapshot)
        try TermEditor.save("Gamma", replacing: "Alpha", in: &settings, now: later)
        XCTAssertNil(settings.termTimestamps["Alpha"])
        XCTAssertEqual(settings.termTimestamps["Gamma"]?.createdAt, first)
        XCTAssertEqual(settings.termTimestamps["Gamma"]?.updatedAt, later)
        XCTAssertEqual(settings.vocabulary, ["Gamma", "Beta"])
        let edited = settings
        let removal = try XCTUnwrap(TermEditor.remove("Gamma", in: &settings))
        XCTAssertNil(settings.termTimestamps["Gamma"])
        try removal.restore(&settings)
        XCTAssertEqual(settings, edited)
    }

    func testOldWordsStayUndatedUntilEditAndUnknownCreationSurvivesReload() throws {
        let json = Data(#"{"vocabulary":["Alpha","Beta"]}"#.utf8)
        var settings = try JSONDecoder().decode(DictationSettings.self, from: json)
        XCTAssertTrue(settings.termTimestamps.isEmpty)
        let removal = try XCTUnwrap(TermEditor.remove("Beta", in: &settings))
        try removal.restore(&settings)
        XCTAssertTrue(settings.termTimestamps.isEmpty)
        try TermEditor.save("ALPHA", replacing: "Alpha", in: &settings, now: later)
        let restored = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertNil(restored.termTimestamps["ALPHA"]?.createdAt)
        XCTAssertEqual(restored.termTimestamps["ALPHA"]?.updatedAt, later)
        XCTAssertNil(restored.termTimestamps["Beta"])
    }

    func testLearningCaseReplacementAndUndoRestoreSourceAndDates() throws {
        var settings = DictationSettings()
        try TermEditor.save("Alpha", in: &settings, now: first)
        let snapshot = settings
        let change = try XCTUnwrap(LearnedTermChange.apply("ALPHA", to: &settings, now: later))
        XCTAssertNil(settings.termTimestamps["Alpha"])
        XCTAssertEqual(settings.termTimestamps["ALPHA"]?.createdAt, first)
        XCTAssertEqual(settings.termTimestamps["ALPHA"]?.updatedAt, later)
        XCTAssertEqual(settings.termSources["ALPHA"], "auto")
        XCTAssertTrue(change.undo(in: &settings))
        XCTAssertEqual(settings, snapshot)
        let added = try XCTUnwrap(LearnedTermChange.apply(" Beta ", to: &settings, now: first))
        XCTAssertNil(LearnedTermChange.apply("Beta", to: &settings, now: later))
        XCTAssertEqual(settings.termTimestamps["Beta"]?.createdAt, first)
        XCTAssertEqual(settings.termTimestamps["Beta"]?.updatedAt, first)
        XCTAssertTrue(added.undo(in: &settings))
        XCTAssertEqual(settings, snapshot)
    }

    func testDeleteThenReAddStartsNewDatesAndInvalidatesLearningUndo() throws {
        var settings = DictationSettings()
        let old = try XCTUnwrap(LearnedTermChange.apply("Alpha", to: &settings, now: first))
        _ = TermEditor.remove("Alpha", in: &settings)
        _ = try XCTUnwrap(LearnedTermChange.apply("Alpha", to: &settings, now: later))
        XCTAssertFalse(old.undo(in: &settings))
        XCTAssertEqual(settings.vocabulary, ["Alpha"])
        XCTAssertEqual(settings.termTimestamps["Alpha"]?.createdAt, later)
        XCTAssertEqual(settings.termTimestamps["Alpha"]?.updatedAt, later)
    }

    func testOnlyAcceptedCSVEntriesGetDates() throws {
        var settings = DictationSettings()
        settings.vocabulary = (0..<4_998).map { "Sample\($0)" }
        try TermEditor.save("Original", in: &settings, now: first)
        let batch = DictionaryImport(["original", " ", "New", "Overflow"], current: settings.vocabulary)
        let before = settings
        XCTAssertFalse(batch.apply(to: &settings, now: later))
        XCTAssertEqual(settings, before)
        XCTAssertTrue(batch.apply(to: &settings, allowPartial: true, now: later))
        XCTAssertEqual(settings.termTimestamps.count, 2)
        XCTAssertEqual(settings.termTimestamps["Original"]?.updatedAt, first)
        XCTAssertEqual(settings.termTimestamps["New"]?.createdAt, later)
        XCTAssertEqual(settings.termTimestamps["New"]?.updatedAt, later)
        XCTAssertNil(LearnedTermChange.apply("Overflow", to: &settings))
        XCTAssertNil(settings.termTimestamps["Overflow"])
    }

    @MainActor func testFullDictionaryPersistsAndStaleMetadataIsPruned() throws {
        let suite = "test.heytype.dates.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = DictationSettings()
        let batch = DictionaryImport((0..<5_000).map { "Term\($0)" }, current: [])
        XCTAssertTrue(batch.apply(to: &settings, now: first))
        settings.termTimestamps["Orphan"] = settings.termTimestamps["Term0"]
        LocalSettings(defaults: defaults).save(settings)
        let restored = LocalSettings(defaults: defaults).load()
        XCTAssertEqual(restored.vocabulary, settings.vocabulary)
        XCTAssertEqual(restored.termTimestamps.count, 5_000)
        XCTAssertEqual(restored.termTimestamps["Term4999"]?.createdAt, first)
        XCTAssertNil(restored.termTimestamps["Orphan"])
    }
}
