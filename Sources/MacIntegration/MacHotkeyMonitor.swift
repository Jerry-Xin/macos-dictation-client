import ApplicationServices
import Carbon
import DictationContracts
import Foundation
import IOKit

/// Recognizes modifier-only Fn gestures from physical flagsChanged events.
public struct FunctionShortcutGesture {
    public static let functionKey = UInt16(kVK_Function)
    public static let leftShiftKey = UInt16(kVK_Shift)

    private static let fn = ShortcutModifier.function
    private static let fnShift = fn | ShortcutModifier.shift

    private static let fnOnly = ShortcutBinding(keyCode: functionKey, modifiers: fn, label: "Fn")
    private static let fnLeftShift = ShortcutBinding(keyCode: leftShiftKey, modifiers: fnShift, label: "Fn Left Shift")

    public private(set) var isPressed = false
    private var leftShiftPressed = false
    private var rightShiftPressed = false
    private var ordinaryKeysDown: Set<UInt16> = []
    private var candidate: ShortcutBinding?

    public init() {}

    public mutating func flagsChanged(keyCode: UInt16, flags: CGEventFlags) -> ShortcutBinding? {
        updateShiftKeys(keyCode: keyCode, flags: flags)
        let held = Self.modifiers(from: flags)
        if !flags.contains(.maskSecondaryFn) {
            let completed = isPressed && keyCode == Self.functionKey ? candidate : nil
            isPressed = false
            candidate = nil
            return completed
        }

        if keyCode == Self.functionKey {
            guard !isPressed else { return nil }
            isPressed = true
            guard ordinaryKeysDown.isEmpty else { return nil }
            if held == Self.fn {
                candidate = Self.fnOnly
            } else if held == Self.fnShift, leftShiftPressed, !rightShiftPressed {
                candidate = Self.fnLeftShift
            }
        } else if isPressed {
            guard keyCode == Self.leftShiftKey, !rightShiftPressed else {
                candidate = nil
                return nil
            }
            // A released Shift still counts if it overlapped Fn earlier in this gesture.
            if leftShiftPressed, held == Self.fnShift, candidate != nil {
                candidate = Self.fnLeftShift
            }
        }
        return nil
    }

    public mutating func ordinaryKeyPressed(keyCode: UInt16, flags: CGEventFlags) {
        ordinaryKeysDown.insert(keyCode)
        candidate = nil
        if !flags.contains(.maskSecondaryFn) {
            isPressed = false
        }
    }

    public mutating func ordinaryKeyReleased(keyCode: UInt16) {
        ordinaryKeysDown.remove(keyCode)
    }

    /// Some function/navigation keys carry the Fn flag even without a physical Fn press.
    public func ordinaryModifiers(from flags: CGEventFlags) -> UInt8 {
        let modifiers = Self.modifiers(from: flags)
        return isPressed ? modifiers : modifiers & ~Self.fn
    }

    public static func modifiers(from flags: CGEventFlags) -> UInt8 {
        var result: UInt8 = 0
        if flags.contains(.maskControl) { result |= ShortcutModifier.control }
        if flags.contains(.maskAlternate) { result |= ShortcutModifier.option }
        if flags.contains(.maskShift) { result |= ShortcutModifier.shift }
        if flags.contains(.maskCommand) { result |= ShortcutModifier.command }
        if flags.contains(.maskSecondaryFn) { result |= ShortcutModifier.function }
        return result
    }

    static func isSupported(_ shortcut: ShortcutBinding) -> Bool {
        let supported = ShortcutModifier.control | ShortcutModifier.option | ShortcutModifier.shift
            | ShortcutModifier.command | ShortcutModifier.function
        switch Int(shortcut.keyCode) {
        case kVK_Function: return shortcut.modifiers == fn
        case kVK_Shift: return shortcut.modifiers == fnShift
        case kVK_Escape, kVK_RightShift, kVK_Command, kVK_RightCommand, kVK_Control, kVK_RightControl,
             kVK_Option, kVK_RightOption, kVK_CapsLock:
            return false
        default:
            return shortcut.modifiers != 0 && shortcut.modifiers != ShortcutModifier.command
                && shortcut.modifiers & supported == shortcut.modifiers
        }
    }

    private mutating func updateShiftKeys(keyCode: UInt16, flags: CGEventFlags) {
        let left = flags.rawValue & UInt64(NX_DEVICELSHIFTKEYMASK) != 0
        let right = flags.rawValue & UInt64(NX_DEVICERSHIFTKEYMASK) != 0
        if !flags.contains(.maskShift) || left || right {
            leftShiftPressed = left
            rightShiftPressed = right
        } else if keyCode == Self.leftShiftKey {
            leftShiftPressed = true
        } else if keyCode == UInt16(kVK_RightShift) {
            rightShiftPressed = true
        }
    }
}

/// While recording a shortcut in the app, deliver its events in tap order and
/// consume them before system and application shortcuts can act on the same keys.
@MainActor
public enum MacShortcutCaptureRouting {
    public static var receive: ((CGEventType, CGEvent) -> Void)?
}

@MainActor
public final class MacHotkeyMonitor {
    public var cancellationEnabled = false
    public var isCapturingShortcut = false {
        didSet {
            if oldValue != isCapturingShortcut { functionGesture = FunctionShortcutGesture() }
        }
    }
    public var bindings: [DictationMode: [ShortcutBinding]] = [:] {
        didSet {
            if oldValue != bindings {
                updateBindings()
                functionGesture = FunctionShortcutGesture()
            }
        }
    }

    enum EventDecision: Equatable {
        case forward, consume, toggle(DictationMode), cancel
    }

    private struct Chord: Hashable {
        let keyCode: UInt16
        let modifiers: UInt8
    }

    private var modesByChord: [Chord: DictationMode] = [:]
    private var hasFunctionBinding = false
    private var functionGesture = FunctionShortcutGesture()
    private var consumesFunctionRelease = false
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var onToggle: (@MainActor (DictationMode) -> Void)?
    private var onCancel: (@MainActor () -> Void)?
    private var suppressedKeys: Set<UInt16> = []
    private var capturedKeys: Set<UInt16> = []

    public init() {}

    public static var isTrusted: Bool { AXIsProcessTrusted() }

    public static func requestTrust() {
        let option = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        // macOS presents the prompt asynchronously. A false return is not a denial.
        _ = AXIsProcessTrustedWithOptions([option: true] as CFDictionary)
    }

    @discardableResult
    public func start(
        onToggle: @escaping @MainActor (DictationMode) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) -> Bool {
        self.onToggle = onToggle
        self.onCancel = onCancel
        if tap != nil { return true }
        guard Self.isTrusted else { return false }

        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                // The tap source is installed only on the main run loop.
                return MainActor.assumeIsolated {
                    Unmanaged<MacHotkeyMonitor>.fromOpaque(context).takeUnretainedValue()
                        .handle(type, event: event)
                }
            },
            userInfo: context
        ) else { return false }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
        tap = eventTap
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, CFRunLoopMode.commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        return true
    }

    public func stop() {
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, CFRunLoopMode.commonModes)
        }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        runLoopSource = nil
        resetEventState()
        onToggle = nil
        onCancel = nil
        cancellationEnabled = false
    }

    deinit {
        if let tap { CFMachPortInvalidate(tap) }
    }

    private func resetEventState() {
        suppressedKeys.removeAll()
        capturedKeys.removeAll()
        functionGesture = FunctionShortcutGesture()
        consumesFunctionRelease = false
    }

    private func updateBindings() {
        var routes: [Chord: Set<DictationMode>] = [:]
        for (mode, shortcuts) in bindings {
            for shortcut in shortcuts where FunctionShortcutGesture.isSupported(shortcut) {
                let chord = Chord(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers)
                routes[chord, default: []].insert(mode)
            }
        }
        // Ambiguous bindings may come from an old or hand-edited settings file.
        modesByChord = routes.compactMapValues { $0.count == 1 ? $0.first : nil }
        hasFunctionBinding = modesByChord.keys.contains { $0.modifiers & ShortcutModifier.function != 0 }
    }

    func mode(forKeyCode keyCode: UInt16, modifiers flags: CGEventFlags) -> DictationMode? {
        mode(keyCode: keyCode, modifiers: FunctionShortcutGesture.modifiers(from: flags))
    }

    private func mode(keyCode: UInt16, modifiers: UInt8) -> DictationMode? {
        modesByChord[Chord(keyCode: keyCode, modifiers: modifiers)]
    }

    func route(_ type: CGEventType, keyCode: UInt16, flags: CGEventFlags, isRepeat: Bool = false) -> EventDecision {
        if type == .flagsChanged {
            let isFunction = keyCode == FunctionShortcutGesture.functionKey
            let completed = functionGesture.flagsChanged(keyCode: keyCode, flags: flags)
            if let completed, let mode = mode(keyCode: completed.keyCode, modifiers: completed.modifiers) {
                consumesFunctionRelease = false
                return .toggle(mode)
            }
            guard isFunction else { return .forward }
            if flags.contains(.maskSecondaryFn) {
                consumesFunctionRelease = consumesFunctionRelease || hasFunctionBinding
                return consumesFunctionRelease ? .consume : .forward
            }
            let consume = consumesFunctionRelease
            consumesFunctionRelease = false
            return consume ? .consume : .forward
        }

        if type == .keyUp {
            functionGesture.ordinaryKeyReleased(keyCode: keyCode)
            return suppressedKeys.remove(keyCode) == nil ? .forward : .consume
        }
        guard type == .keyDown else { return .forward }
        functionGesture.ordinaryKeyPressed(keyCode: keyCode, flags: flags)
        if suppressedKeys.contains(keyCode) { return .consume }
        guard !isRepeat else { return .forward }

        let modifiers = functionGesture.ordinaryModifiers(from: flags)
        if keyCode == UInt16(kVK_Escape), modifiers == 0, cancellationEnabled {
            suppressedKeys.insert(keyCode)
            return .cancel
        }
        if let mode = mode(keyCode: keyCode, modifiers: modifiers) {
            suppressedKeys.insert(keyCode)
            return .toggle(mode)
        }
        return .forward
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            resetEventState()
            if isCapturingShortcut { MacShortcutCaptureRouting.receive?(type, event) }
            if let tap, Self.isTrusted { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        if WritebackEvent.isOwnPaste(event) { return pass }
        guard let key = UInt16(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return pass }
        if IsSecureEventInputEnabled() {
            resetEventState()
            return pass
        }
        if isCapturingShortcut, let receive = MacShortcutCaptureRouting.receive {
            if type == .flagsChanged, key == FunctionShortcutGesture.functionKey {
                consumesFunctionRelease = event.flags.contains(.maskSecondaryFn)
            } else if type == .keyDown {
                capturedKeys.insert(key)
            } else if type == .keyUp {
                capturedKeys.remove(key)
                suppressedKeys.remove(key)
            }
            receive(type, event)
            return nil
        }
        if type == .keyUp, capturedKeys.remove(key) != nil { return nil }
        if type == .keyDown, capturedKeys.contains(key) { return nil }
        guard !isCapturingShortcut else { return pass }

        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let decision = route(type, keyCode: key, flags: event.flags, isRepeat: isRepeat)
        switch decision {
        case .forward: return pass
        case .consume: return nil
        case .toggle, .cancel:
            // Recording and AX calls run after the event tap returns.
            Task { @MainActor [weak self] in
                guard let self, tap != nil, !isCapturingShortcut, !IsSecureEventInputEnabled() else { return }
                if case .toggle(let mode) = decision { onToggle?(mode) }
                if decision == .cancel, cancellationEnabled { onCancel?() }
            }
            return nil
        }
    }
}
