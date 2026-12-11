import Foundation
import XCTest
@testable import MacIntegration

final class CorrectionObservationTests: XCTestCase {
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
}
