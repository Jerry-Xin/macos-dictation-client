import ApplicationServices
import Carbon
import DictationContracts
import Foundation

@MainActor
public final class MacHotkeyMonitor {
    public var cancellationEnabled = false
    public var isCapturingShortcut = false
    public var bindings: [DictationMode: [ShortcutBinding]] = [:] {
        didSet { updateBindings() }
    }

    private struct Chord: Hashable {
        let keyCode: UInt16
        let modifiers: UInt8
    }

    private var modesByChord: [Chord: DictationMode] = [:]
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var onToggle: (@MainActor (DictationMode) -> Void)?
    private var onCancel: (@MainActor () -> Void)?
    private var suppressedKeys: Set<Int64> = []

    public init() {}

    public static var isTrusted: Bool { AXIsProcessTrusted() }

    public static func requestTrust() -> Bool {
        let option = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([option: true] as CFDictionary)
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
        if let tap {
            CFMachPortInvalidate(tap)
        }
        tap = nil
        runLoopSource = nil
        suppressedKeys.removeAll()
        onToggle = nil
        onCancel = nil
        cancellationEnabled = false
    }

    deinit {
        if let tap {
            CFMachPortInvalidate(tap)
        }
    }

    private func updateBindings() {
        let supported = ShortcutModifier.control | ShortcutModifier.option | ShortcutModifier.shift
            | ShortcutModifier.command | ShortcutModifier.function
        var routes: [Chord: Set<DictationMode>] = [:]
        for (mode, shortcuts) in bindings {
            for shortcut in shortcuts where shortcut.keyCode != UInt16(kVK_Escape)
                && shortcut.modifiers != 0 && shortcut.modifiers != ShortcutModifier.command
                && shortcut.modifiers & supported == shortcut.modifiers {
                let chord = Chord(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers)
                routes[chord, default: []].insert(mode)
            }
        }
        // Ambiguous bindings may come from an old or hand-edited settings file.
        modesByChord = routes.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    func mode(forKeyCode keyCode: UInt16, modifiers flags: CGEventFlags) -> DictationMode? {
        modesByChord[Chord(keyCode: keyCode, modifiers: Self.modifiers(from: flags))]
    }

    private static func modifiers(from flags: CGEventFlags) -> UInt8 {
        var result: UInt8 = 0
        if flags.contains(.maskControl) { result |= ShortcutModifier.control }
        if flags.contains(.maskAlternate) { result |= ShortcutModifier.option }
        if flags.contains(.maskShift) { result |= ShortcutModifier.shift }
        if flags.contains(.maskCommand) { result |= ShortcutModifier.command }
        if flags.contains(.maskSecondaryFn) { result |= ShortcutModifier.function }
        return result
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            suppressedKeys.removeAll()
            if let tap, Self.isTrusted { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp, suppressedKeys.remove(key) != nil {
            return nil
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        if suppressedKeys.contains(key) { return nil }
        guard
            !isCapturingShortcut,
            !IsSecureEventInputEnabled(),
            event.getIntegerValueField(.keyboardEventAutorepeat) == 0
        else { return Unmanaged.passUnretained(event) }

        let action: (@MainActor () -> Void)?
        if key == Int64(kVK_Escape), Self.modifiers(from: event.flags) == 0, cancellationEnabled {
            action = onCancel
        } else if let code = UInt16(exactly: key), let mode = mode(forKeyCode: code, modifiers: event.flags), let onToggle {
            action = { onToggle(mode) }
        } else {
            action = nil
        }

        guard let action else { return Unmanaged.passUnretained(event) }
        suppressedKeys.insert(key)
        // Recording and AX calls run after the event tap returns.
        Task { @MainActor [weak self] in
            guard let self, tap != nil, !isCapturingShortcut, !IsSecureEventInputEnabled() else { return }
            action()
        }
        return nil
    }
}
