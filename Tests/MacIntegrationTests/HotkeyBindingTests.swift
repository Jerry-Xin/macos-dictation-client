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

    @MainActor func testFnAloneFiresOnReleaseExactlyOnce() {
        let global = fnDefaults()
        let fn = UInt16(kVK_Function)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .toggle(.dictate))
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .forward)

        global.bindings = [:]
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .forward)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .forward)
    }

    @MainActor func testLeftShiftOverlapWorksInBothOrders() {
        let global = fnDefaults()
        let fn = UInt16(kVK_Function)
        let leftShift = UInt16(kVK_Shift)
        let together: CGEventFlags = [.maskShift, .maskSecondaryFn]

        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: leftShift, flags: together), .forward)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: leftShift, flags: .maskSecondaryFn), .forward)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .toggle(.translate))

        XCTAssertEqual(global.route(.flagsChanged, keyCode: leftShift, flags: .maskShift), .forward)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: together), .consume)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskShift), .toggle(.translate))
        XCTAssertEqual(global.route(.flagsChanged, keyCode: leftShift, flags: []), .forward)
    }

    @MainActor func testFnOrdinaryKeyConsumesRepeatWithoutAlsoFiringFnAlone() {
        let global = fnDefaults()
        let fn = UInt16(kVK_Function)
        let space = UInt16(kVK_Space)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        XCTAssertEqual(global.route(.keyDown, keyCode: space, flags: .maskSecondaryFn), .toggle(.ask))
        XCTAssertEqual(global.route(.keyDown, keyCode: space, flags: .maskSecondaryFn, isRepeat: true), .consume)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .consume)
        XCTAssertEqual(global.route(.keyDown, keyCode: space, flags: [], isRepeat: true), .consume)
        XCTAssertEqual(global.route(.keyUp, keyCode: space, flags: []), .consume)
        XCTAssertEqual(global.route(.keyDown, keyCode: space, flags: []), .forward)
        XCTAssertEqual(global.route(.keyUp, keyCode: space, flags: []), .forward)
    }

    @MainActor func testRightShiftAndOtherKeysDoNotBecomeAnFnTap() {
        let global = fnDefaults()
        let fn = UInt16(kVK_Function)
        let rightShift = UInt16(kVK_RightShift)
        let letter = UInt16(kVK_ANSI_A)

        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: rightShift, flags: [.maskSecondaryFn, .maskShift]), .forward)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: rightShift, flags: .maskSecondaryFn), .forward)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .consume)

        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        XCTAssertEqual(global.route(.keyDown, keyCode: letter, flags: .maskSecondaryFn), .forward)
        XCTAssertEqual(global.route(.keyUp, keyCode: letter, flags: .maskSecondaryFn), .forward)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .consume)

        XCTAssertEqual(global.route(.keyDown, keyCode: letter, flags: []), .forward)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        XCTAssertEqual(global.route(.keyUp, keyCode: letter, flags: .maskSecondaryFn), .forward)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .consume)
    }

    @MainActor func testFnGestureDoesNotSurviveCaptureOrRebinding() {
        let global = fnDefaults()
        let fn = UInt16(kVK_Function)
        let space = UInt16(kVK_Space)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        global.isCapturingShortcut = true
        global.isCapturingShortcut = false
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .consume)

        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        global.bindings = [.ask: [binding(kVK_Function, ShortcutModifier.function)]]
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .consume)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        XCTAssertEqual(global.route(.flagsChanged, keyCode: fn, flags: []), .toggle(.ask))
        XCTAssertEqual(global.route(.keyDown, keyCode: space, flags: .maskSecondaryFn), .forward)
    }

    @MainActor private func fnDefaults() -> MacHotkeyMonitor {
        let global = MacHotkeyMonitor()
        global.bindings = [
            .dictate: [binding(kVK_Function, ShortcutModifier.function)],
            .translate: [binding(kVK_Shift, ShortcutModifier.function | ShortcutModifier.shift)],
            .ask: [binding(kVK_Space, ShortcutModifier.function)],
        ]
        return global
    }

    private func binding(_ code: Int, _ modifiers: UInt8) -> ShortcutBinding {
        ShortcutBinding(keyCode: UInt16(code), modifiers: modifiers, label: "Test")
    }
}
