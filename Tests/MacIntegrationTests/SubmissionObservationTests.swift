import ApplicationServices
import Foundation
import XCTest
@testable import MacIntegration

/// Feed the same state machine as the AppKit monitor without starting a tap,
/// reading any real editor, sleeping or requiring Accessibility permission.
@MainActor
private final class SubmissionFixture {
    struct Result: Equatable {
        let original: String
        let submitted: String
        let ids: [UUID]
        let action: String
    }

    let group: ObservedDictation
    var read: CorrectionEditorRead
    var results: [Result] = []
    var ended = 0
    var trusted = true
    var sameWindow = true
    var page = URL(string: "https://example.test/")
    var buttonKind: CorrectionSubmitKind = .send
    var reads = 0
    let point = CGPoint(x: 4, y: 4)

    init(group: ObservedDictation? = nil) throws {
        let defaultSpan = try XCTUnwrap(DictatedCorrectionSpan(inserting: "Cloud", into: "LEFT RIGHT", at: 5))
        self.group = group ?? ObservedDictation(insertion: defaultSpan, id: UUID())
        read = CorrectionEditorRead(text: self.group.span.fullDraft(containing: self.group.span.insertedText))
    }

    func make(seconds: Int = 60, at start: TimeInterval = 0,
              delayed: DictatedCorrectionSpan? = nil, keyboardSearch: Bool = false) -> MacCorrectionObservation {
        let editorRead = { [self] () -> CorrectionEditorRead in
            reads += 1
            return read
        }
        return MacCorrectionObservation(
            group: group, observationSeconds: seconds, delayedInsertion: delayed,
            canRead: { self.trusted },
            readDraft: { _ in editorRead() },
            readSubmittedDraft: editorRead,
            submitButtonAtPoint: { _ in
                MacCorrectionObservation.SubmitButton(
                    element: AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier),
                    frame: CGRect(x: 0, y: 0, width: 8, height: 8), kind: self.buttonKind
                )
            },
            keyboardSearch: keyboardSearch,
            readPageState: { (self.sameWindow, $0 ? self.page : nil) },
            onSubmission: { self.results.append(Result(original: $0, submitted: $1, ids: $2, action: $3)) },
            onEnd: { _ in self.ended += 1 },
            startedAt: start
        )
    }

    func set(_ text: String) {
        read = CorrectionEditorRead(text: group.span.fullDraft(containing: text))
    }

    func clear(_ observer: MacCorrectionObservation, at time: TimeInterval) {
        read = CorrectionEditorRead(text: "")
        observer.sample(at: time)
    }
}

final class SubmissionObservationTests: XCTestCase {
    // HT-07A, HT-07B
    @MainActor func testUnchangedSubmissionEmitsOriginalOnceWithEnterOrSendAndNoSurroundings() throws {
        for action in ["enter", "send"] {
            let f = try SubmissionFixture()
            let observer = f.make()
            f.set("Cloud\u{200B}")
            observer.sample(at: 0.5)
            if action == "enter" {
                observer.handle(.enter, at: 0.6)
            } else {
                observer.handle(.mouseDown(f.point), at: 0.6)
                observer.handle(.mouseUp(f.point), at: 0.7)
            }
            XCTAssertTrue(f.results.isEmpty)
            f.clear(observer, at: 0.8)
            observer.handle(.enter, at: 0.9)
            observer.sample(at: 1)
            XCTAssertEqual(f.results, [.init(original: "Cloud", submitted: "Cloud", ids: f.group.anchorIDs, action: action)])
            XCTAssertEqual(f.ended, 1)
        }
    }

    // HT-08A, HT-11B
    @MainActor func testImmediateClearUsesOnlyFreshPreEventSnapshot() throws {
        for scenario in ["fresh", "stale", "laterEdit", "manuallyCleared", "untrustedBaseline"] {
            let f = try SubmissionFixture()
            let observer = f.make(delayed: scenario == "untrustedBaseline" ? f.group.span : nil)
            f.set("Claude")
            observer.sample(at: 1)
            if scenario == "laterEdit" { observer.handle(.edit, at: 1.05) }
            if scenario == "manuallyCleared" { f.clear(observer, at: 1.06) }
            f.read = CorrectionEditorRead(text: "")
            let timestamp: TimeInterval = scenario == "stale" ? 1.5 : 1.1
            observer.handle(.enter, at: timestamp)
            observer.sample(at: timestamp + 0.1)
            if scenario == "fresh" {
                XCTAssertEqual(f.results, [.init(original: "Cloud", submitted: "Claude", ids: f.group.anchorIDs, action: "enter")])
            } else {
                XCTAssertTrue(f.results.isEmpty, scenario)
            }
        }
    }

    // HT-07B, HT-08C
    @MainActor func testSearchNavigationRequiresNewMatchingQueryAndSameOriginWindow() throws {
        for action in ["search", "enter"] {
            for scenario in ["unchanged", "edited", "unrelated", "foreign", "window", "noNavigation"] {
                let f = try SubmissionFixture()
                let observer = f.make(keyboardSearch: action == "enter")
                let text = scenario == "unchanged" ? "Cloud" : "Claude"
                f.set(text)
                observer.sample(at: 1)
                if action == "enter" {
                    observer.handle(.enter, at: 1.1)
                } else {
                    f.buttonKind = .search
                    observer.handle(.mouseDown(f.point), at: 1.1)
                    observer.handle(.mouseUp(f.point), at: 1.2)
                }
                f.sameWindow = scenario != "window"
                if scenario != "noNavigation" {
                    let host = scenario == "foreign" ? "other.test" : "example.test"
                    let query = scenario == "unrelated" ? "another" : "LEFT+" + text + "RIGHT"
                    f.page = URL(string: "https://" + host + "/?q=" + query)
                }
                observer.sample(at: 1.4)
                observer.sample(at: 3)
                if scenario == "unchanged" || scenario == "edited" {
                    XCTAssertEqual(f.results, [.init(original: "Cloud", submitted: text, ids: f.group.anchorIDs, action: action)])
                } else {
                    XCTAssertTrue(f.results.isEmpty, scenario)
                }
            }
        }
    }

    // HT-09A, HT-09B, HT-10C
    @MainActor func testThreeMergedDictationsRetainChronologicalAnchorsAfterEditAndDelayedPaste() throws {
        let first = try SubmissionFixture()
        let observer = first.make(seconds: 45)
        first.set("Claude")
        observer.sample(at: 39)
        let secondDraft = "LEFT ClaudeRIGHT"
        let prior = try XCTUnwrap(observer.continuation(matching: secondDraft, at: 40))
        observer.stop()
        let second = try XCTUnwrap(DictatedCorrectionSpan(inserting: " Code", into: secondDraft, at: 11))
        let secondID = UUID()
        let both = ObservedDictation(insertion: second, id: secondID, prior: prior, before: secondDraft)
        let middle = try SubmissionFixture(group: both)
        let later = middle.make(seconds: 45, at: 40, delayed: second)
        XCTAssertNil(later.continuation(matching: "LEFT Claude CodeRIGHT", at: 41))
        middle.set("Claude Code")
        later.sample(at: 42)
        let thirdDraft = "LEFT Claude CodeRIGHT"
        let pair = try XCTUnwrap(later.continuation(matching: thirdDraft, at: 50))
        later.stop()
        let third = try XCTUnwrap(DictatedCorrectionSpan(inserting: "Cloud ", into: thirdDraft, at: 5))
        let thirdID = UUID()
        let all = ObservedDictation(insertion: third, id: thirdID, prior: pair, before: thirdDraft)
        let last = try SubmissionFixture(group: all)
        let final = last.make(seconds: 45, at: 50)
        last.set("Cloud Claude Code")
        final.sample(at: 51)
        last.set("Claude Code")
        final.handle(.enter, at: 52)
        last.clear(final, at: 52.2)
        XCTAssertEqual(last.results, [.init(original: "Cloud Cloud Code", submitted: "Claude Code",
                                             ids: first.group.anchorIDs + [secondID, thirdID], action: "enter")])
        XCTAssertTrue(middle.results.isEmpty)
        XCTAssertTrue(first.results.isEmpty)
        let outside = try XCTUnwrap(DictatedCorrectionSpan(inserting: "other", into: thirdDraft, at: 0))
        XCTAssertEqual(ObservedDictation(insertion: outside, id: thirdID, prior: pair, before: thirdDraft).anchorIDs, [thirdID])
    }

    // HT-10A, HT-10B
    @MainActor func testFixedWindowsOnlyAllowTimelyAttemptsToFinishAfterExpiry() throws {
        for seconds in [45, 60] {
            let duration = TimeInterval(seconds)
            for elapsed in [1, 52, duration - 0.2, duration + 0.2] {
                let f = try SubmissionFixture()
                let observer = f.make(seconds: seconds, at: 100)
                let event = 100 + elapsed
                observer.handle(.edit, at: event - 0.5)
                f.set("Claude")
                observer.sample(at: event - 0.4)
                observer.handle(.enter, at: event)
                f.clear(observer, at: event + 0.3)
                XCTAssertEqual(f.results.count, elapsed < duration ? 1 : 0)
            }
            let f = try SubmissionFixture()
            let observer = f.make(seconds: seconds)
            observer.handle(.enter, at: duration - 0.1)
            f.clear(observer, at: duration + 1.2)
            XCTAssertTrue(f.results.isEmpty)
            XCTAssertEqual(f.ended, 1)
        }
    }

    // HT-11A
    @MainActor func testReturnForIMEAndNewlineDoNotSubmitOrPreventSubsequentValidEnter() throws {
        let f = try SubmissionFixture()
        let observer = f.make()
        observer.handle(.enter, at: 1)
        f.set("Claude")
        observer.sample(at: 1.1)
        observer.handle(.enter, at: 2)
        f.set("Claude\n")
        observer.sample(at: 2.1)
        observer.handle(.mouseDown(f.point), at: 2.3)
        observer.handle(.mouseUp(CGPoint(x: 30, y: 30)), at: 2.4)
        observer.sample(at: 3)
        XCTAssertTrue(f.results.isEmpty)
        observer.handle(.enter, at: 4)
        f.clear(observer, at: 4.1)
        XCTAssertEqual(f.results.map(\.submitted), ["Claude"])
    }

    // HT-11A, HT-11B
    @MainActor func testLostBoundaryPermissionAndDisposalAreTerminal() throws {
        for reason in ["scope", "permission", "secure", "cleared", "stopped"] {
            let f = try SubmissionFixture()
            let observer = f.make()
            observer.sample(at: 0.5)
            switch reason {
            case "scope": f.read = CorrectionEditorRead(text: "other Claude")
            case "permission": f.trusted = false
            case "secure": f.read = CorrectionEditorRead(failure: .secure)
            case "cleared":
                f.clear(observer, at: 0.6)
                f.set("new unrelated draft")
            default: observer.stop()
            }
            observer.sample(at: 0.7)
            XCTAssertEqual(f.ended, 1, reason)
            let reads = f.reads
            f.trusted = true
            f.set("Claude")
            observer.handle(.enter, at: 0.8)
            f.clear(observer, at: 0.9)
            XCTAssertEqual(f.reads, reads, reason)
            XCTAssertTrue(f.results.isEmpty, reason)
        }
    }
}

extension SubmissionObservationTests {
    @MainActor func testTransientFocusRestoresOnlyVerifiedDraftAndStillSubmitsOnce() throws {
        for gap in [CorrectionEditorRead.Failure.differentApplication, .differentWindow,
                    .temporaryFocus, .focusUnavailable, .differentField] {
            let f = try SubmissionFixture()
            let observer = f.make()
            observer.sample(at: 0.5)
            f.sameWindow = gap != .differentApplication && gap != .differentWindow
            f.read = CorrectionEditorRead(failure: gap)
            observer.sample(at: 1)
            XCTAssertNil(observer.continuation(matching: "LEFT CloudRIGHT", at: 1.1))
            // Typing or pressing Return in another app/window/field must neither
            // falsely submit nor terminate observation before expiry.
            observer.handle(.edit, at: 8)
            observer.handle(.enter, at: 9)
            observer.sample(at: 15)
            XCTAssertEqual(f.ended, 0)
            XCTAssertTrue(f.results.isEmpty)

            f.sameWindow = true
            f.set("Cloud")
            observer.sample(at: 24)
            f.set("Claude")
            observer.sample(at: 25)
            f.read = CorrectionEditorRead(text: "")
            observer.handle(.enter, at: 25.1)
            observer.sample(at: 25.2)
            XCTAssertEqual(f.results.map(\.submitted), ["Claude"])
            XCTAssertEqual(f.ended, 1)
        }
    }

    @MainActor func testFocusGapRejectsExpiredEmptyUnrelatedOrUnsafeReplacement() throws {
        for reason in ["empty", "expired", "other", "secure", "key", "different"] {
            let f = try SubmissionFixture()
            let observer = f.make(seconds: 60)
            observer.sample(at: 0.5)
            XCTAssertTrue(observer.acceptsRebuiltDraft("LEFT CloudRIGHT"))
            XCTAssertFalse(observer.acceptsRebuiltDraft("LEFT unrelatedRIGHT"))
            f.read = CorrectionEditorRead(failure: .temporaryFocus)
            observer.sample(at: 0.55)
            if reason == "key" {
                observer.handle(.enter, at: 0.56)
                XCTAssertEqual(f.ended, 0)
                XCTAssertTrue(f.results.isEmpty)
                continue
            }
            if reason == "different" {
                f.read = CorrectionEditorRead(failure: .differentField)
                observer.sample(at: 0.6)
                observer.handle(.enter, at: 0.7)
                XCTAssertEqual(f.ended, 0)
                XCTAssertTrue(f.results.isEmpty)
                continue
            }
            f.set("Cloud")
            if reason == "empty" { f.read = CorrectionEditorRead(text: "") }
            if reason == "other" { f.set("new message") }
            if reason == "secure" { f.read = CorrectionEditorRead(failure: .secure) }
            observer.sample(at: reason == "expired" ? 61 : 0.6)
            XCTAssertEqual(f.ended, 1, reason)
            f.clear(observer, at: 61.1)
            XCTAssertTrue(f.results.isEmpty)
        }
    }

    @MainActor func testPlaceholderResetAfterEnterVerifiesSubmissionEvenWithPrefixAndRejectsIMENewline() throws {
        for (prefix, initial, edited, placeholder) in [
            ("", "测试一下，应该是用的 Gemini 还是哪个模型。", "测试一下，应该是用的 Gemini Hydrogen模型。", "Queue a message..."),
            ("报错日志：\n", "另外一个任务窗口报这个错，octo窗口里面怎么解决。", "另外一个任务窗口报这个错，Octo窗口里面怎么解决。", "Ask anything..."),
            ("", "请问这个问题怎么配置？", "请问这个问题怎么配置好？", "请输入消息…")
        ] {
            let span = try XCTUnwrap(DictatedCorrectionSpan(inserting: initial, into: prefix, at: prefix.utf16.count))
            let group = ObservedDictation(insertion: span, id: UUID())
            let f = try SubmissionFixture(group: group)
            let observer = f.make(seconds: 60)
            observer.sample(at: 0.2)
            // Switch to another app for 18 seconds, press Return there, then switch back.
            f.sameWindow = false
            f.read = CorrectionEditorRead(failure: .differentApplication)
            observer.sample(at: 3.0)
            observer.handle(.enter, at: 10.0)
            f.sameWindow = true
            // Return with the multi-token edit already applied or edited right after returning.
            f.set(edited)
            observer.sample(at: 21.0)
            XCTAssertEqual(f.ended, 0)
            observer.handle(.enter, at: 22.0)
            // Simulate an Electron/ProseMirror composer rendering a CSS ::before placeholder on send.
            f.read = CorrectionEditorRead(text: placeholder, caretAtStart: false)
            observer.sample(at: 22.12)
            XCTAssertEqual(f.results, [.init(original: initial, submitted: edited, ids: group.anchorIDs, action: "enter")])
            XCTAssertEqual(f.ended, 1)
        }

        // Bare ASCII pinyin committed into Chinese by a 3rd-party IME on Return (caret at end, not 0) must NOT submit.
        let pinyinSpan = try XCTUnwrap(DictatedCorrectionSpan(inserting: "nihao", into: "", at: 0))
        let pinyinFixture = try SubmissionFixture(group: ObservedDictation(insertion: pinyinSpan, id: UUID()))
        let pinyinObserver = pinyinFixture.make()
        pinyinObserver.sample(at: 0.2)
        pinyinObserver.handle(.enter, at: 1.0)
        pinyinFixture.read = CorrectionEditorRead(text: "你好", caretAtStart: false)
        pinyinObserver.sample(at: 1.1)
        XCTAssertTrue(pinyinFixture.results.isEmpty)
        XCTAssertEqual(pinyinFixture.ended, 0)
    }

    func testRebuiltFieldNeedsMatchingGeometryAndIdentifierOrParent() {
        func field(_ id: String?, _ x: CGFloat = 0, role: String = "AXTextArea") -> CorrectionEditorIdentity {
            CorrectionEditorIdentity(role: role, identifier: id, parent: nil, frame: CGRect(x: x, y: 0, width: 150, height: 45))
        }
        XCTAssertTrue(field("composer").matches(field("composer", 1)))
        XCTAssertFalse(field("composer").matches(field("other")))
        XCTAssertFalse(field("composer").matches(field("composer", 10)))
        XCTAssertFalse(field(nil).matches(field(nil)))
        XCTAssertFalse(field("composer").matches(field("composer", role: "AXTextField")))
    }
}

extension SubmissionObservationTests {
    func testSubmissionDiagnosticsUseEventClockAndDetectMissingSnapshot() throws {
        let span = try XCTUnwrap(DictatedCorrectionSpan(inserting: "Cloud", into: "", at: 0))
        var state = CorrectionDraftState(span: span, awaitingPasteReadback: false)
        XCTAssertEqual(state.snapshotAgeMS(at: 1), -1)
        state.observe("Cloud", at: 1)
        XCTAssertEqual(state.snapshotAgeMS(at: 1.125), 125)
    }

    @MainActor func testLongDraftResumesAcrossMentionPopupAndAppendedSentence() throws {
        let initial = "今天早上我们开会讨论了整体发布计划，" +
            String(repeating: "中间保持不变的详细技术方案与排期说明内容。", count: 28) +
            "另外请确认一下 minilab-oss 仓库权限。"
        XCTAssertGreaterThan(initial.count, 580)
        let span = try XCTUnwrap(DictatedCorrectionSpan(inserting: initial, into: "", at: 0))
        let group = ObservedDictation(insertion: span, id: UUID())
        let f = try SubmissionFixture(group: group)
        let observer = f.make(seconds: 60)
        observer.sample(at: 0.2)

        // Simulate @mention autocomplete popup taking temporary focus and rebuilding the rich-text DOM node
        // when "@Polly " is inserted at index 0, even before any term substitution happens.
        let withMentionOnly = "@Polly " + initial
        XCTAssertTrue(observer.acceptsRebuiltDraft(withMentionOnly))
        f.read = CorrectionEditorRead(failure: .temporaryFocus)
        observer.sample(at: 1.0)
        f.set(withMentionOnly)
        observer.sample(at: 1.5)
        XCTAssertEqual(f.ended, 0)

        // Now also edit the term in the middle and append a sentence at the end after another focus pause.
        let finalDraft = withMentionOnly.replacingOccurrences(of: "minilab-oss", with: "mininglamp-oss") + "顺便下午三点拉个会。"
        XCTAssertTrue(observer.acceptsRebuiltDraft(finalDraft))
        f.read = CorrectionEditorRead(failure: .temporaryFocus)
        observer.sample(at: 2.0)
        f.set(finalDraft)
        observer.sample(at: 2.5)
        XCTAssertEqual(f.ended, 0)

        observer.handle(.enter, at: 3.0)
        f.clear(observer, at: 3.1)
        XCTAssertEqual(f.results, [.init(original: initial, submitted: finalDraft, ids: group.anchorIDs, action: "enter")])
    }
}
