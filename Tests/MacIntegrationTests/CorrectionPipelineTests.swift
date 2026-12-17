import DictationContracts
import Foundation
import SessionCore
import XCTest
@testable import MacIntegration

private struct ExampleNameProvider: CorrectionProvider {
    let id: ProviderID
    func identify(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> String? {
        XCTAssertEqual(model, id == .google ? "gemini-4-hydrogen" : (id == .qwen ? "qwen3.8-flash" : "gpt-6-luna"))
        XCTAssertEqual(apiKey, "mock-" + id.rawValue)
        XCTAssertEqual(edit.original, "我有一个朋友，他的名字叫洛溪林。落西临。")
        XCTAssertEqual(edit.edited, "我有一个朋友，他的名字叫骆熙琳。")
        return try edit.validatedTerm(from: #"{"old":"洛溪林","new":"骆熙琳"}"#)
    }
}

final class CorrectionPipelineTests: XCTestCase {
    func testTwoDictationsWholeEditModelSelectionAndUndo() async throws {
        let first = "我有一个朋友，他的名字叫洛溪林。"
        let retry = "落西临。"
        let final = "我有一个朋友，他的名字叫骆熙琳。"
        let prefix = "未听写的内容🎤"
        let range = try XCTUnwrap(DictatedCorrectionSpan(inserting:first, into:prefix, at:prefix.utf16.count))
        var state = CorrectionDraftState(span:range, awaitingPasteReadback:false)
        let initial = prefix + first
        state.observe(initial, at:0)
        let prior = try XCTUnwrap(state.continuation(matching:initial))
        let next = try XCTUnwrap(DictatedCorrectionSpan(inserting:retry, into:initial, at:initial.utf16.count))
        let merged = try XCTUnwrap(prior.extending(with:next, before:initial))
        var combined = CorrectionDraftState(span:merged, awaitingPasteReadback:false)
        combined.observe(initial + retry, at:1)
        combined.noteEditInput(at:2)
        let edited = try XCTUnwrap(merged.submittedEdit(combined.observe(prefix + final, at:2.1)))
        XCTAssertEqual(edited, final)
        let learner = CorrectionLearner(providers: ProviderID.allCases.map { ExampleNameProvider(id:$0) })
        var prefs = DictationSettings()
        prefs.followsProvider = true
        for id in ProviderID.allCases {
            prefs.provider = id
            let result = await learner.identify(original:merged.insertedText, edited:edited, settings:prefs.correction) {
                "mock-" + $0.rawValue
            }
            XCTAssertEqual(result.route, .model)
            let term = try XCTUnwrap(result.term)
            let change = try XCTUnwrap(VocabularyChange.apply(term, to:&prefs.vocabulary))
            XCTAssertEqual(prefs.vocabulary, ["骆熙琳"])
            change.undo(in:&prefs.vocabulary)
            XCTAssertTrue(prefs.vocabulary.isEmpty)
        }
    }

    func testMissingOrReplacedEditorIsNotEvidenceOfSubmission() {
        for reason in [CorrectionEditorRead.Failure.editorIneligible, .differentField, .differentWindow] {
            let read = CorrectionEditorRead(failure: reason)
            XCTAssertNil(read.text)
            XCTAssertFalse(read.canUseRecentDraft)
        }
    }
}
