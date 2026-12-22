import DictationContracts
import Foundation
import XCTest
@testable import MacIntegration

final class CorrectionObservationTests: XCTestCase {
    func testConsecutiveDictationsAllowCorrectingFirstNameAndRemovingSecondAttempt() throws {
        let first = "我有一个好朋友，他的名字叫洛溪林。"
        let second = "落西临。"
        let final = "我有一个好朋友，他的名字叫骆熙琳。"
        let firstSpan = try XCTUnwrap(DictatedCorrectionSpan(inserting: first, into: "", at: 0))
        var state = CorrectionDraftState(span: firstSpan, awaitingPasteReadback: false)
        state.observe(first, at: 1)
        let prior = try XCTUnwrap(state.continuation(matching: first))
        let next = try XCTUnwrap(DictatedCorrectionSpan(inserting: second, into: first, at: first.utf16.count))
        XCTAssertNil(next.editedText(in: final))
        let merged = try XCTUnwrap(prior.extending(with: next, before: first))
        XCTAssertEqual(merged.insertedText, first + second)
        var draft = CorrectionDraftState(span: merged, awaitingPasteReadback: false)
        draft.observe(first + second, at: 2)
        let edited = draft.observe(final, at: 3)
        XCTAssertEqual(draft.readback, .edited)
        XCTAssertEqual(merged.submittedEdit(edited), final)
        XCTAssertNil(merged.submittedEdit(first + second))
        XCTAssertNil(merged.submittedEdit(" \u{200B} "))
    }

    func testThreeDictationsRetainOriginalWordsAndOnlyShareDictatedRegion() throws {
        let prefix = "前文🎤"
        let suffix = "后文"
        let first = try XCTUnwrap(DictatedCorrectionSpan(inserting: "Cloud", into: prefix + suffix, at: prefix.utf16.count))
        let edited = prefix + "Claude" + suffix
        var state = CorrectionDraftState(span: first, awaitingPasteReadback: false)
        state.observe(edited, at: 1)
        let prior = try XCTUnwrap(state.continuation(matching: edited))
        let second = try XCTUnwrap(DictatedCorrectionSpan(inserting: " Code", into: edited, at: (prefix + "Claude").utf16.count))
        let both = try XCTUnwrap(prior.extending(with: second, before: edited))
        let current = prefix + "Claude Code" + suffix
        let third = try XCTUnwrap(DictatedCorrectionSpan(inserting: "使用", into: current, at: prefix.utf16.count))
        let all = try XCTUnwrap(both.extending(with: third, before: current))
        XCTAssertEqual(all.insertedText, "使用Cloud Code")
        XCTAssertEqual(all.editedText(in: prefix + "请使用 Claude Code。" + suffix), "请使用 Claude Code。")
        XCTAssertNil(all.editedText(in: "无关输入 Claude Code" + suffix))
        XCTAssertNil(all.editedText(in: prefix + "使用 Claude Code 后文已修改"))
    }

    func testContinuationCannotClaimUnrelatedOrUnconfirmedText() throws {
        let prior = try XCTUnwrap(DictatedCorrectionSpan(inserting: "Cloud", into: "前后", at: 1))
        let base = "前Cloud后"
        var state = CorrectionDraftState(span: prior, awaitingPasteReadback: true)
        XCTAssertNil(state.continuation(matching: base))
        state.observe(base, at: 1)
        XCTAssertNil(state.continuation(matching: "前别的内容后"))
        let before = try XCTUnwrap(DictatedCorrectionSpan(inserting: "插入", into: base, at: 0))
        let after = try XCTUnwrap(DictatedCorrectionSpan(inserting: "插入", into: base, at: base.utf16.count))
        XCTAssertNil(prior.extending(with: before, before: base))
        XCTAssertNil(prior.extending(with: after, before: base))
        let middle = try XCTUnwrap(DictatedCorrectionSpan(inserting: "!", into: base, at: 3))
        XCTAssertEqual(prior.extending(with: middle, before: base)?.insertedText, "Cl!oud")
        XCTAssertNil(prior.extending(with: middle, before: "前Cloud后改"))
        state.observe("", at: 2)
        XCTAssertNil(state.continuation(matching: base))
    }

    func testEmptyEditorSignalsDoNotAcceptArbitraryNonemptyText() throws {
        XCTAssertEqual(CorrectionEditorRead(text: " \u{FFFC}\u{200B}\u{FEFF}\n").text, "")
        XCTAssertEqual(CorrectionEditorRead(text: "请输入内容\n", placeholder: "请输入内容").status, "empty_placeholder")
        XCTAssertEqual(CorrectionEditorRead(text: "请输入内容").status, "nonempty")
        XCTAssertEqual(CorrectionEditorRead(text: "新消息", placeholder: "请输入内容").status, "nonempty")
        let first = try XCTUnwrap(DictatedCorrectionSpan(insertedText: "Cloud", in: "\u{FFFC}Cloud\n", at: 1))
        XCTAssertEqual(first.observationBounds().editedText(in: "Claude"), "Claude")
        let visible = try XCTUnwrap(DictatedCorrectionSpan(insertedText: "Cloud", in: "前Cloud后", at: 1))
        XCTAssertNil(visible.observationBounds().editedText(in: "Claude"))
    }

    func testClearedDraftExpiresAfterSubmitRaceAndNeverFollowsOtherEditors() throws {
        let prior = try XCTUnwrap(DictatedCorrectionSpan(inserting: "Cloud", into: "", at: 0))
        var state = CorrectionDraftState(span: prior, awaitingPasteReadback: false)
        state.observe("", at: 0)
        XCTAssertFalse(state.clearedWithoutSubmission(at: 2))
        state.observe("Claude", at: 2.1)
        state.observe("", at: 2.2)
        XCTAssertFalse(state.clearedWithoutSubmission(at: 2.3))
        XCTAssertEqual(state.recentDraft(before: 2.3), "Claude")
        state.observe("", at: 2.5)
        XCTAssertTrue(state.clearedWithoutSubmission(at: 2.7))
        XCTAssertTrue(CorrectionEditorRead(text: "\u{FFFC}").canUseRecentDraft)
        XCTAssertTrue(CorrectionEditorRead(failure: .textUnavailable).canUseRecentDraft)
        for reason in [CorrectionEditorRead.Failure.secure, .differentApplication, .differentWindow,
                       .differentField, .focusUnavailable, .permissionDenied, .editorIneligible] {
            XCTAssertFalse(CorrectionEditorRead(failure: reason).canUseRecentDraft)
        }
    }

    func testOnlyReadsAnEditInsideTheWrittenSpan() throws {
        let prefix = "左🎤 "
        let span = try XCTUnwrap(DictatedCorrectionSpan(
            insertedText: "Cloud 🦊", in: prefix + "Cloud 🦊 右", at: prefix.utf16.count
        ))
        XCTAssertEqual(span.editedText(in: prefix + "Claude 🦊 右"), "Claude 🦊")
        XCTAssertNil(span.editedText(in: "改🎤 Claude 🦊 右"))
        XCTAssertNil(span.editedText(in: prefix + "Claude 🦊 改"))
        XCTAssertEqual(span.fullDraft(containing: "Claude"), prefix + "Claude 右")
        XCTAssertNil(DictatedCorrectionSpan(insertedText: "Cloud", in: prefix + "Cloud", at: 0))
    }

    func testRequiresAnUnambiguousInsertionAndRecognizedButton() {
        XCTAssertEqual(uniqueWebInsertionOffset("fox", before: "left right", after: "left foxright"), 5)
        XCTAssertNil(uniqueWebInsertionOffset("a", before: "aa", after: "aaa"))
        XCTAssertEqual(correctionSubmitKind("Send message"), .send)
        XCTAssertEqual(correctionSubmitKind("搜尋"), .search)
        XCTAssertNil(correctionSubmitKind("Send feedback"))
    }

    func testDelayedPasteAcceptsAnExactReadbackOrAnObservedCaseCorrection() throws {
        let original = "准备提交。"
        let prefix = "准备"
        let span = try XCTUnwrap(DictatedCorrectionSpan(
            inserting: "用 Octo ", into: original, at: prefix.utf16.count
        ))
        XCTAssertTrue(span.matchesDelayedBaseline("准备用 Octo 提交。", mayContainUserEdit: false))
        XCTAssertTrue(span.matchesDelayedBaseline("准备用 OCTO 提交。", mayContainUserEdit: true))
        XCTAssertFalse(span.matchesDelayedBaseline("准备用 OCTO 提交。", mayContainUserEdit: false))
        XCTAssertFalse(span.matchesDelayedBaseline("准备用 OTHER 提交。", mayContainUserEdit: true))
        XCTAssertFalse(span.matchesDelayedBaseline("准备用 OCTO 提交了。", mayContainUserEdit: true))
        XCTAssertFalse(span.matchesDelayedBaseline(original, mayContainUserEdit: true))
        XCTAssertNil(DictatedCorrectionSpan(inserting: "Octo", into: "😀", at: 1))
    }

    func testDelayedPasteAcceptsANameCorrectionWithAnUnchangedSurroundingSentence() throws {
        let span = try XCTUnwrap(DictatedCorrectionSpan(
            inserting: "我新来的同事，她的名字叫周梦琳。", into: "", at: 0
        ))
        XCTAssertTrue(span.matchesDelayedBaseline("我新来的同事，她的名字叫周梦林。", mayContainUserEdit: true))
        XCTAssertFalse(span.matchesDelayedBaseline("我新来的同事，她的名字叫周梦林。", mayContainUserEdit: false))
        XCTAssertFalse(span.matchesDelayedBaseline("她的名字叫周梦林。", mayContainUserEdit: true))
    }

    func testSubmissionCanUseTheMostRecentReadOfAWholeCorrectedName() throws {
        let spokenDraft = "我还有一个好朋友叫周兮林，你知道吗？"
        let editedDraft = "我还有一个好朋友叫邵熙琳，你知道吗？"
        let span = try XCTUnwrap(DictatedCorrectionSpan(inserting: spokenDraft, into: "", at: 0))
        var state = CorrectionDraftState(span: span, awaitingPasteReadback: true)
        XCTAssertNil(state.observe(editedDraft, at: 1))
        XCTAssertTrue(state.awaitingPasteReadback)

        // The first readable draft can arrive after returning to the editor
        // and completing the IME correction.
        state.noteEditInput(at: 8)
        XCTAssertEqual(state.observe(editedDraft, at: 8.1), editedDraft)
        XCTAssertFalse(state.awaitingPasteReadback)
        XCTAssertNil(state.observe("", at: 8.3))
        let beforeSubmit = try XCTUnwrap(state.recentDraft(before: 8.3))
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: spokenDraft, edited: beforeSubmit), "邵熙琳")
        XCTAssertNil(state.recentDraft(before: 8.6))
        state.noteEditInput(at: 8.2)
        XCTAssertNil(state.recentDraft(before: 8.3))
    }

    func testDelayedPasteCanReadBackABoldCorrectedName() throws {
        let spokenDraft = "我还有一个好朋友，他的名字叫周兮林。"
        let editedDraft = "我还有一个好朋友，他的名字叫**邵熙琳**。"
        let span = try XCTUnwrap(DictatedCorrectionSpan(inserting: spokenDraft, into: "", at: 0))
        var state = CorrectionDraftState(span: span, awaitingPasteReadback: true)
        state.noteEditInput(at: 8)
        XCTAssertEqual(state.observe(editedDraft, at: 8.1), editedDraft)
        XCTAssertFalse(state.awaitingPasteReadback)
        XCTAssertEqual(DictionaryCorrection.learnedTerm(original: spokenDraft, edited: editedDraft), "邵熙琳")
    }

    func testDiagnosticsDistinguishEmptyMismatchedStaleAndEditedDrafts() throws {
        let span = try XCTUnwrap(DictatedCorrectionSpan(inserting: "Cloud", into: "前 后", at: 2))
        var state = CorrectionDraftState(span: span, awaitingPasteReadback: true)
        XCTAssertEqual(state.recentSnapshotStatus(before: 1), .missing)

        XCTAssertNil(state.observe("改 Cloud后", at: 1))
        XCTAssertEqual(state.readback, .outsideSpan)
        XCTAssertNil(state.observe("前 Claude后", at: 1.1))
        XCTAssertEqual(state.readback, .baselineMismatch)
        XCTAssertEqual(state.observe("前 Cloud后", at: 1.2), "Cloud")
        XCTAssertEqual(state.readback, .original)
        XCTAssertEqual(state.recentSnapshotStatus(before: 1.1), .afterEvent)
        XCTAssertEqual(state.recentSnapshotStatus(before: 1.3), .available)
        XCTAssertEqual(state.recentSnapshotStatus(before: 1.7), .stale)

        state.noteEditInput(at: 1.3)
        XCTAssertEqual(state.recentSnapshotStatus(before: 1.4), .beforeLastEdit)
        XCTAssertEqual(state.observe("前 Claude后", at: 1.4), "Claude")
        XCTAssertEqual(state.readback, .edited)
        XCTAssertNil(state.observe("", at: 1.5))
        XCTAssertEqual(state.readback, .empty)
        XCTAssertEqual(state.recentDraft(before: 1.5), "Claude")
    }

    func testSearchProofRequiresANewMatchingQueryOnTheSameOrigin() throws {
        let source = try XCTUnwrap(URL(string: "https://example.test/"))
        let valid = try XCTUnwrap(URL(string: "https://example.test/search?q=Claude+Code"))
        let otherOrigin = try XCTUnwrap(URL(string: "https://another.test/search?q=Claude+Code"))
        let wrongParameter = try XCTUnwrap(URL(string: "https://example.test/search?other=Claude+Code"))
        let sameQuery = try XCTUnwrap(URL(string: "https://example.test/new?q=Claude+Code"))
        let encodedPlus = try XCTUnwrap(URL(string: "https://example.test/search?q=Claude%2BCode"))
        XCTAssertTrue(confirmsSubmittedSearch("Claude Code", from: source, to: valid))
        XCTAssertTrue(confirmsSubmittedSearch("Claude+Code", from: source, to: encodedPlus))
        XCTAssertFalse(confirmsSubmittedSearch("Claude+Code", from: source, to: valid))
        XCTAssertFalse(confirmsSubmittedSearch("Claude Code", from: source, to: otherOrigin))
        XCTAssertFalse(confirmsSubmittedSearch("Claude Code", from: source, to: wrongParameter))
        XCTAssertFalse(confirmsSubmittedSearch("Claude Code", from: valid, to: sameQuery))
    }

    func testSelectionAwareCaptureInSameEditorRetainsCorrectionObservationUntilDelivery() {
        XCTAssertTrue(retainsCorrectionObservationOnCapture(sameEditor: true, includeSelection: false))
        XCTAssertTrue(retainsCorrectionObservationOnCapture(sameEditor: true, includeSelection: true))
        XCTAssertFalse(retainsCorrectionObservationOnCapture(sameEditor: false, includeSelection: false))
        XCTAssertFalse(retainsCorrectionObservationOnCapture(sameEditor: false, includeSelection: true))
    }
}
