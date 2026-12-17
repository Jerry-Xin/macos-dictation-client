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

    @MainActor func testCrossAppSwitchMultiTokenEditAndPlaceholderClearLearnsTermEndToEnd() async throws {
        struct HydrogenProvider: CorrectionProvider {
            let id: ProviderID
            func identify(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> String? {
                XCTAssertEqual(edit.original, "测试一下，然后我这把应该是用的 Gemini 还是哪个模型。")
                XCTAssertEqual(edit.edited, "测试一下，然后我这把应该是用的 Gemini Hydrogen模型。")
                return try edit.validatedTerm(from: #"{"old":"还是哪个","new":"Hydrogen"}"#)
            }
        }

        let original = "测试一下，然后我这把应该是用的 Gemini 还是哪个模型。"
        let edited = "测试一下，然后我这把应该是用的 Gemini Hydrogen模型。"
        let span = try XCTUnwrap(DictatedCorrectionSpan(inserting: original, into: "", at: 0))
        var read = CorrectionEditorRead(text: original)
        var sameWindow = true
        var captured: (String, String, [UUID], String)?
        let id = UUID()
        let observer = MacCorrectionObservation(
            group: ObservedDictation(insertion: span, id: id),
            observationSeconds: 60,
            delayedInsertion: nil,
            canRead: { true },
            readDraft: { _ in read },
            readSubmittedDraft: { read },
            submitButtonAtPoint: { _ in nil },
            keyboardSearch: false,
            readPageState: { _ in (sameWindow, nil) },
            onSubmission: { captured = ($0, $1, $2, $3) },
            onEnd: { _ in },
            startedAt: 0
        )
        observer.sample(at: 0.1)
        sameWindow = false
        read = CorrectionEditorRead(failure: .differentApplication)
        observer.sample(at: 8.9)
        observer.handle(.edit, at: 12.0)
        observer.handle(.enter, at: 14.0)
        XCTAssertNil(captured)

        sameWindow = true
        read = CorrectionEditorRead(text: original)
        observer.sample(at: 25.0)
        read = CorrectionEditorRead(text: edited)
        observer.handle(.edit, at: 35.0)
        observer.sample(at: 35.1)
        observer.handle(.enter, at: 37.5)
        read = CorrectionEditorRead(text: "Queue a message...", caretAtStart: true)
        observer.sample(at: 37.62)

        let submission = try XCTUnwrap(captured)
        XCTAssertEqual(submission.0, original)
        XCTAssertEqual(submission.1, edited)
        XCTAssertEqual(submission.2, [id])
        XCTAssertEqual(submission.3, "enter")

        let learner = CorrectionLearner(providers: ProviderID.allCases.map { HydrogenProvider(id: $0) })
        var settings = DictationSettings()
        settings.followsProvider = true
        for provider in ProviderID.allCases {
            settings.provider = provider
            let outcome = await learner.identify(original: submission.0, edited: submission.1, settings: settings.correction) { _ in "fixture" }
            XCTAssertEqual(outcome.route, .model)
            XCTAssertEqual(outcome.term, "Hydrogen")
        }
    }
}
