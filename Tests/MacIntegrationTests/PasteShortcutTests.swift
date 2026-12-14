import ApplicationServices
import Carbon
import DictationContracts
import Foundation
import XCTest

@testable import MacIntegration

final class PasteShortcutTests: XCTestCase {
    @MainActor func testHT16TransientClipboardRereadsOnceBeforeSingleDispatch() async throws {
        for issue in [ClipboardIssue.changed, .unavailable] {
            var reads = 0, checks = 0, dispatches = 0
            let result = try await stableClipboard(valid: { checks += 1; return true }) {
                reads += 1
                if reads == 1 { throw issue }
                return "newer clipboard"
            }
            dispatches += 1
            XCTAssertEqual(result, "newer clipboard")
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(checks, 2)
            XCTAssertEqual(dispatches, 1)
        }
    }

    @MainActor func testHT16NoRetryForUnsafeClipboardAndNoMutationIfFocusMoves() async {
        for issue in [ClipboardIssue.protected, .oversized, .unsupported, .focusLost, .unavailable] {
            var reads = 0
            do {
                let _: Int = try await stableClipboard(valid: { issue != .focusLost || reads == 0 }) {
                    reads += 1
                    throw issue == .focusLost ? ClipboardIssue.changed : issue
                }
                XCTFail("Cannot proceed to paste")
            } catch { XCTAssertEqual(error as? ClipboardIssue, issue) }
            XCTAssertEqual(reads, issue == .unavailable ? 2 : 1)
        }
    }

    func testKeyCodeFollowsKeyboardLayout() throws {
        let ansiKeyboardType: UInt32 = 40
        let abc = try layoutData(id: "com.apple.keylayout.ABC")
        let dvorak = try layoutData(id: "com.apple.keylayout.Dvorak")
        XCTAssertEqual(PasteShortcut.keyCode(in: abc, keyboardType: ansiKeyboardType), UInt16(kVK_ANSI_V))
        XCTAssertEqual(PasteShortcut.keyCode(in: dvorak, keyboardType: ansiKeyboardType), UInt16(kVK_ANSI_Period))
    }

    func testMissingLayoutDataRequiresPreview() throws {
        let empty = try XCTUnwrap(CFDataCreate(kCFAllocatorDefault, nil, 0))
        XCTAssertNil(PasteShortcut.keyCode(in: empty, keyboardType: 40))
    }

    func testCollapsedNativeCaretUsesPasteEvenWithReadableContext() {
        XCTAssertFalse(usesSelectedTextReplacement(replacing: false, web: false, hasContext: true))
        XCTAssertFalse(usesSelectedTextReplacement(replacing: true, web: true, hasContext: true))
        XCTAssertTrue(usesSelectedTextReplacement(replacing: true, web: false, hasContext: true))
    }

    func testSelectedTextWriteOnlyFallsBackAfterExplicitUnsupportedError() {
        XCTAssertTrue(canUsePasteAfterSelectedTextError(.attributeUnsupported))
        XCTAssertTrue(canUsePasteAfterSelectedTextError(.notImplemented))
        XCTAssertFalse(canUsePasteAfterSelectedTextError(.success))
        XCTAssertFalse(canUsePasteAfterSelectedTextError(.cannotComplete))
        XCTAssertFalse(canUsePasteAfterSelectedTextError(.failure))
        XCTAssertFalse(canUsePasteAfterSelectedTextError(.apiDisabled))
        XCTAssertFalse(canUsePasteAfterSelectedTextError(.invalidUIElement))
    }

    func testInsertionConfirmationAccountsForUTF16AndSelectedReplacement() {
        let original = CFRange(location: 4, length: 2)
        let length = "说🌱".utf16.count
        let caret = CFRange(location: 7, length: 0)
        let inserted = CFRange(location: 4, length: 3)

        XCTAssertTrue(matchesInsertedSelection(caret, replacing: original, length: length, maySelectInsertedText: false))
        XCTAssertTrue(matchesInsertedSelection(inserted, replacing: original, length: length, maySelectInsertedText: true))
        XCTAssertFalse(matchesInsertedSelection(inserted, replacing: original, length: length, maySelectInsertedText: false))
        XCTAssertFalse(matchesInsertedSelection(original, replacing: original, length: length, maySelectInsertedText: true))
    }

    func testInsertionConfirmationRejectsOutOfRangeCaret() {
        let original = CFRange(location: Int.max, length: 0)
        XCTAssertFalse(matchesInsertedSelection(original, replacing: original, length: 1, maySelectInsertedText: false))
    }

    func testStandardMenuShortcutsMatchCommandAlone() {
        XCTAssertEqual(standardEditShortcut("V", modifiers: 0), .paste)
        XCTAssertEqual(standardEditShortcut("x", modifiers: 0), .cut)
        XCTAssertEqual(standardEditShortcut("c", modifiers: 0), .copy)
        XCTAssertNil(standardEditShortcut("v", modifiers: 1))
        XCTAssertNil(standardEditShortcut("v", modifiers: 8))
        XCTAssertNil(standardEditShortcut("v", modifiers: nil))
        XCTAssertNil(standardEditShortcut("b", modifiers: 0))
    }

    func testDetachedWebRoutingUsesEditorCapabilities() {
        XCTAssertTrue(prefersDetachedWebPaste(exposesRendererMarkers: true, supportsNativeSelectedText: false))
        XCTAssertFalse(prefersDetachedWebPaste(exposesRendererMarkers: true, supportsNativeSelectedText: true))
        XCTAssertFalse(prefersDetachedWebPaste(exposesRendererMarkers: false, supportsNativeSelectedText: false))
    }

    func testMenuPasteOnlyFallsBackAfterExplicitUnsupportedError() {
        XCTAssertTrue(canUseKeyPasteAfterMenuError(.actionUnsupported))
        XCTAssertTrue(canUseKeyPasteAfterMenuError(.notImplemented))
        XCTAssertFalse(canUseKeyPasteAfterMenuError(.success))
        XCTAssertFalse(canUseKeyPasteAfterMenuError(.cannotComplete))
        XCTAssertFalse(canUseKeyPasteAfterMenuError(.failure))
        XCTAssertFalse(canUseKeyPasteAfterMenuError(.invalidUIElement))
    }

    func testWebPasteVerificationNormalizesLineEndings() {
        XCTAssertEqual(normalizeWebLineEndings("一\r\n🌱\r三\n四"), "一\n🌱\n三\n四")
    }

    func testUnconfirmedWebEditabilityAllowsOnlyTheMenuRoute() {
        XCTAssertEqual(planWritebackCapability(web: true, editable: nil, enabled: nil, writable: false), .menuOnly)
        XCTAssertEqual(planWritebackCapability(web: true, editable: false, enabled: true, writable: true), .denied)
        XCTAssertEqual(planWritebackCapability(web: true, editable: true, enabled: false, writable: true), .denied)
        XCTAssertEqual(planWritebackCapability(web: false, editable: nil, enabled: true, writable: false), .denied)
        XCTAssertEqual(planWritebackCapability(web: false, editable: nil, enabled: true, writable: true), .editable)
    }

    func testUnavailableOffsetsRequireMarkerOrExplicitlyEmptyEditor() {
        let marker = Data([2, 4, 6])
        XCTAssertEqual(webCaretWithoutOffsets(contents: "draft", selectedText: nil, marker: .caret(marker)), .marker(marker))
        XCTAssertEqual(webCaretWithoutOffsets(contents: "", selectedText: "", marker: .unavailable), .emptyEditor)
        XCTAssertNil(webCaretWithoutOffsets(contents: "draft", selectedText: nil, marker: .unavailable))
        XCTAssertNil(webCaretWithoutOffsets(contents: "draft", selectedText: "dr", marker: .caret(marker)))
        XCTAssertNil(webCaretWithoutOffsets(contents: "", selectedText: nil, marker: .selection))
        XCTAssertEqual(webCaretWithoutOffsets(contents: nil, selectedText: nil, marker: .caret(marker)), .marker(marker))
        XCTAssertNil(webCaretWithoutOffsets(contents: nil, selectedText: nil, marker: .unavailable))
        XCTAssertNil(webCaretWithoutOffsets(contents: nil, selectedText: nil, marker: .selection))
    }

    func testWebAreaProxyIsNotTreatedAsTheEditor() {
        XCTAssertFalse(isEditorRole("AXWebArea", allowEditableWebContainers: true))
        XCTAssertTrue(isEditorRole("AXTextArea", allowEditableWebContainers: false))
        XCTAssertTrue(isEditorRole("AXGroup", allowEditableWebContainers: true))
        XCTAssertFalse(isEditorRole("AXGroup", allowEditableWebContainers: false))
    }

    func testVerifiedEmptyEditorCanGainOrLoseExplicitCaretOffsets() {
        let zero = WritebackCaret.offsets(location: 0, length: 0)
        XCTAssertTrue(isEmptyWebCaretTransition(from: .emptyEditor, to: zero))
        XCTAssertTrue(isEmptyWebCaretTransition(from: zero, to: .emptyEditor))
        XCTAssertTrue(isEmptyWebCaretTransition(from: .marker(Data([1])), to: .emptyEditor))
        XCTAssertFalse(isEmptyWebCaretTransition(from: .emptyEditor, to: .offsets(location: 3, length: 0)))
        XCTAssertFalse(isEmptyWebCaretTransition(from: .emptyEditor, to: .offsets(location: 0, length: 1)))
    }

    func testNativeReceiptUsesTheActualEditWhenCursorMetadataLags() {
        let text = String(repeating: "正文🌱中英 mixed。", count: 25)
        let range = CFRange(location: 2, length: 0)
        let before = "前文后文"
        XCTAssertEqual(editorReceipt(text, before: before, after: before, range: range), .unchanged)
        XCTAssertEqual(editorReceipt(text, before: before, after: nil, range: range), .unavailable)
        XCTAssertEqual(editorReceipt(text, before: before, after: "前文" + text + "后文", range: range), .verified)
        XCTAssertEqual(editorReceipt(text, before: before, after: before + text, range: range), .changed)
        XCTAssertEqual(editorReceipt(text, before: before, after: "前文" + text + text + "后文", range: range), .changed)
        XCTAssertEqual(editorReceipt("一\n二", before: "", after: "一\r\n二", range: CFRange(location: 0, length: 0)), .verified)
    }

    func testFormattedReceiptRequiresWholeInsertionAtOriginalCaret() throws {
        let original = "左🌱右"
        let range = CFRange(location: 3, length: 0)
        let text = "这是第一段。\n\n第二段有 Cloud 和英文。"
        for separator in ["\n", "\u{2029}", " ", ""] {
            let actual = "这是第一段。" + separator + "第二段有\u{00A0}Cloud 和英文。"
            let baseline = "左🌱" + actual + "右"
            let receipt = editorReceipt(text, before: original, after: baseline, range: range)
            XCTAssertEqual(receipt, .formatted)
            XCTAssertTrue(receipt.confirmsInsertion)
            let span = try XCTUnwrap(DictatedCorrectionSpan(inserting: text, into: original, at: range.location))
            let observed = try XCTUnwrap(span.withInsertedText(actual))
            XCTAssertEqual(observed.editedText(in: baseline), actual)
            XCTAssertEqual(observed.editedText(in: baseline.replacingOccurrences(of: "Cloud", with: "Claude")),
                           actual.replacingOccurrences(of: "Cloud", with: "Claude"))
        }
        for after in [original, "左🌱这是第一段。右", "左🌱" + text + text + "右",
                      original + text, "左🌱" + text + "改", "左🌱" + text.uppercased() + "右"] {
            XCTAssertFalse(editorReceipt(text, before: original, after: after, range: range).confirmsInsertion)
        }
        XCTAssertFalse(equivalentPasteText("two words", "twowords"))
        XCTAssertFalse(equivalentPasteText("第一段。\n第二段。", "第一段。"))
        XCTAssertFalse(equivalentPasteText(" ", "\n"))
    }

    func testChangedKeyboardPasteDoesNotRequestAnotherPaste() {
        let text = "这是一句测试文字。"
        let caret = CFRange(location: 0, length: 0)
        let receipt = editorReceipt(text, before: "\u{FFFC}", after: text, range: caret)
        XCTAssertEqual(receipt, .changed)
        XCTAssertFalse(receipt.confirmsInsertion)
        XCTAssertEqual(receipt.deliveryResult(replacing: false, fallback: .unknown), .pasteRequested)
        XCTAssertEqual(receipt.deliveryResult(replacing: true, fallback: .unknown), .unknown)

        for after in ["原文", "", "  \n"] {
            let failed = editorReceipt(text, before: "原文", after: after, range: caret)
            XCTAssertEqual(failed.deliveryResult(replacing: false, fallback: .pasteRequested), .unknown)
        }
        for failed in [InsertionReceipt.unavailable, .focusUnavailable] {
            XCTAssertEqual(failed.deliveryResult(replacing: false, fallback: .unknown), .unknown)
        }
    }

    func testCorrectionBaselineRequiresNewUniqueText() {
        let span = newlyVisibleSpan("Cloud", before: "\u{FFFC}", after: "🎤 Cloud。")
        XCTAssertEqual(span?.editedText(in: "🎤 Claude。"), "Claude")
        XCTAssertNil(newlyVisibleSpan("Cloud", before: "Cloud", after: "Cloud。"))
        XCTAssertNil(newlyVisibleSpan("Cloud", before: "", after: "Cloud Cloud"))
        XCTAssertNil(newlyVisibleSpan("Cloud", before: "", after: "Clou"))
    }

    func testWebReceiptCanConfirmTextWhenCaretReadbackIsStale() {
        let caret = CFRange(location: "左🙂".utf16.count, length: 0)
        XCTAssertTrue(confirmsEditorReplacement("中文\n", before: "左🙂右", after: "左🙂中文\r\n右", in: caret))
        XCTAssertFalse(confirmsEditorReplacement("中文", before: "左🙂右", after: "左🙂右中文", in: caret))
        XCTAssertFalse(confirmsEditorReplacement("中文", before: "左🙂右", after: "左🙂中文中文右", in: caret))
        XCTAssertFalse(confirmsEditorReplacement("右", before: "左🙂右", after: "左🙂右",
                                             in: CFRange(location: caret.location, length: 1)))
    }

    func testMarkerOnlyReceiptRequiresOneExactInsertionAndPreservesExistingText() {
        XCTAssertTrue(confirmsOnlyInsertion("说🌱", before: "", after: "说🌱"))
        XCTAssertTrue(confirmsOnlyInsertion("说🌱", before: "left right", after: "left 说🌱right"))
        XCTAssertTrue(confirmsOnlyInsertion("one\ntwo", before: "", after: "one\r\ntwo"))
        XCTAssertFalse(confirmsOnlyInsertion("one", before: "", after: "oneone"))
        XCTAssertFalse(confirmsOnlyInsertion("a", before: "aa", after: "aaa"))
        XCTAssertFalse(confirmsOnlyInsertion("new", before: "old", after: "new"))
        XCTAssertFalse(confirmsOnlyInsertion("new", before: "old", after: "xldnew"))
    }

    private func layoutData(id: String) throws -> CFData {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        let sources = TISCreateInputSourceList(filter, true).takeRetainedValue() as NSArray
        let source = try XCTUnwrap((sources as? [TISInputSource])?.first)
        let property = try XCTUnwrap(TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData))
        return Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
    }
}
