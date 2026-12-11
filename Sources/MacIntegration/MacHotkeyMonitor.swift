import ApplicationServices
import Carbon
import Foundation

@MainActor
public final class MacHotkeyMonitor {
    public var cancellationEnabled = false

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var onToggle: (@MainActor () -> Void)?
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
        onToggle: @escaping @MainActor () -> Void,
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
            !IsSecureEventInputEnabled(),
            event.getIntegerValueField(.keyboardEventAutorepeat) == 0
        else { return Unmanaged.passUnretained(event) }

        let modifiers = event.flags.intersection([.maskAlternate, .maskControl, .maskCommand, .maskShift])
        let action: (@MainActor () -> Void)?
        switch (key, modifiers) {
        case (Int64(kVK_Space), [.maskAlternate, .maskControl]):
            action = onToggle
        case (Int64(kVK_Escape), []) where cancellationEnabled:
            action = onCancel
        default:
            action = nil
        }

        guard let action else { return Unmanaged.passUnretained(event) }
        suppressedKeys.insert(key)
        // Recording and AX calls run after the event tap returns.
        Task { @MainActor in action() }
        return nil
    }
}
