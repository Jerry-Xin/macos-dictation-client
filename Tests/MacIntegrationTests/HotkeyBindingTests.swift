import Carbon
import CoreGraphics
import DictationContracts
import XCTest

@testable import MacIntegration

final class HotkeyBindingTests: XCTestCase {
    @MainActor func testRoutesMultipleShortcutsAndFunctionModifiers() {
        let hotkeys = MacHotkeyMonitor()
        hotkeys.bindings = [
            .dictate: [binding(kVK_Space, ShortcutModifier.control | ShortcutModifier.option)],
            .translate: [
                binding(kVK_ANSI_T, ShortcutModifier.control | ShortcutModifier.shift),
                binding(kVK_Space, ShortcutModifier.function),
            ],
        ]
        XCTAssertEqual(hotkeys.mode(forKeyCode: UInt16(kVK_Space), modifiers: [.maskControl, .maskAlternate, .maskAlphaShift]), .dictate)
        XCTAssertEqual(hotkeys.mode(forKeyCode: UInt16(kVK_ANSI_T), modifiers: [.maskControl, .maskShift]), .translate)
        XCTAssertEqual(hotkeys.mode(forKeyCode: UInt16(kVK_Space), modifiers: .maskSecondaryFn), .translate)
        XCTAssertNil(hotkeys.mode(forKeyCode: UInt16(kVK_Space), modifiers: .maskControl))
    }

    @MainActor func testConflictingAndReservedBindingsAreIgnored() {
        let hotkeys = MacHotkeyMonitor()
        let shared = binding(kVK_Space, ShortcutModifier.control)
        hotkeys.bindings = [
            .dictate: [shared],
            .translate: [shared, binding(kVK_ANSI_V, ShortcutModifier.command)],
            .ask: [binding(kVK_ANSI_C, 0), binding(kVK_Escape, ShortcutModifier.control)],
        ]
        XCTAssertNil(hotkeys.mode(forKeyCode: UInt16(kVK_Space), modifiers: .maskControl))
        XCTAssertNil(hotkeys.mode(forKeyCode: UInt16(kVK_ANSI_V), modifiers: .maskCommand))
        XCTAssertNil(hotkeys.mode(forKeyCode: UInt16(kVK_ANSI_C), modifiers: []))
        XCTAssertNil(hotkeys.mode(forKeyCode: UInt16(kVK_Escape), modifiers: .maskControl))
    }

    private func binding(_ code: Int, _ modifiers: UInt8) -> ShortcutBinding {
        ShortcutBinding(keyCode: UInt16(code), modifiers: modifiers, label: "Test")
    }
}
