import Carbon
import XCTest

@testable import MacIntegration

final class PasteShortcutTests: XCTestCase {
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

    private func layoutData(id: String) throws -> CFData {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        let sources = TISCreateInputSourceList(filter, true).takeRetainedValue() as NSArray
        let source = try XCTUnwrap((sources as? [TISInputSource])?.first)
        let property = try XCTUnwrap(TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData))
        return Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
    }
}
