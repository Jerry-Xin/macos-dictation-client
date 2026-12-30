import AppKit
import ApplicationServices
import Carbon
import DictationContracts
import Foundation
import IOKit
import OSLog

/// Detects potential Fn shortcut conflict with Feishu / Lark desktop (`143+` built-in `[按住 fn 说话]`).
public enum FeishuConflictDetector {
    public static let feishuBundleIdentifiers = [
        "com.electron.lark",
        "com.bytedance.macos.feishu",
        "com.bytedance.ee.lark",
        "com.larksuite.larkapp",
    ]

    public static func usesPlainFn(_ shortcuts: [DictationMode: [ShortcutBinding]]) -> Bool {
        shortcuts.values.joined().contains {
            Int($0.keyCode) == kVK_Function && $0.modifiers == ShortcutModifier.function
        }
    }

    public static func isFeishuInstalledOrRunning() -> Bool {
        let running = NSWorkspace.shared.runningApplications.contains { app in
            guard let id = app.bundleIdentifier?.lowercased() else { return false }
            return feishuBundleIdentifiers.contains(id)
        }
        if running { return true }
        for id in feishuBundleIdentifiers {
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil {
                return true
            }
        }
        let paths = ["/Applications/Feishu.app", "/Applications/Lark.app"]
        return paths.contains { FileManager.default.fileExists(atPath: $0) }
    }
}

/// Recognizes modifier-only Fn / Right Option / Right Command gestures from physical flagsChanged events.
public struct FunctionShortcutGesture {
    public static let functionKey = UInt16(kVK_Function)
    public static let leftShiftKey = UInt16(kVK_Shift)
    public static let rightOptionKey = UInt16(kVK_RightOption)
    public static let rightCommandKey = UInt16(kVK_RightCommand)

    private static let fn = ShortcutModifier.function
    private static let fnShift = fn | ShortcutModifier.shift

    public static let fnOnly = ShortcutBinding(keyCode: functionKey, modifiers: fn, label: "Fn")
    public static let fnLeftShift = ShortcutBinding(keyCode: leftShiftKey, modifiers: fnShift, label: "Fn + Left Shift")
    public static let rightOption = ShortcutBinding(keyCode: rightOptionKey, modifiers: ShortcutModifier.option, label: "Right Option")
    public static let rightCommand = ShortcutBinding(keyCode: rightCommandKey, modifiers: ShortcutModifier.command, label: "Right Command")

    public private(set) var isPressed = false
    private var activeSoloModifierKey: UInt16?
    private var leftShiftPressed = false
    private var rightShiftPressed = false
    private var ordinaryKeysDown: Set<UInt16> = []
    private var candidate: ShortcutBinding?

    public init() {}

    public mutating func flagsChanged(keyCode: UInt16, flags: CGEventFlags) -> ShortcutBinding? {
        updateShiftKeys(keyCode: keyCode, flags: flags)
        let held = Self.modifiers(from: flags)

        // Handle Right Option / Right Command solo modifier gestures (for Feishu conflict one-click rebind).
        if keyCode == Self.rightOptionKey || keyCode == Self.rightCommandKey {
            let expectedFlag: CGEventFlags = keyCode == Self.rightOptionKey ? .maskAlternate : .maskCommand
            let expectedMod: UInt8 = keyCode == Self.rightOptionKey ? ShortcutModifier.option : ShortcutModifier.command
            let binding = keyCode == Self.rightOptionKey ? Self.rightOption : Self.rightCommand
            if !flags.contains(expectedFlag) {
                let completed = (activeSoloModifierKey == keyCode && !isPressed) ? candidate : nil
                if activeSoloModifierKey == keyCode {
                    activeSoloModifierKey = nil
                    candidate = nil
                }
                return completed
            }
            guard !isPressed, activeSoloModifierKey == nil, ordinaryKeysDown.isEmpty, held == expectedMod else {
                candidate = nil
                activeSoloModifierKey = nil
                return nil
            }
            activeSoloModifierKey = keyCode
            candidate = binding
            return nil
        }

        if activeSoloModifierKey != nil {
            // Any other modifier pressed alongside Right Option / Right Command cancels the solo tap.
            candidate = nil
            activeSoloModifierKey = nil
        }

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
        activeSoloModifierKey = nil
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

    public static func isHoldCapable(_ shortcut: ShortcutBinding) -> Bool {
        switch Int(shortcut.keyCode) {
        case kVK_Function: return shortcut.modifiers == fn
        case kVK_Shift: return shortcut.modifiers == fnShift
        case kVK_RightOption: return shortcut.modifiers == ShortcutModifier.option
        case kVK_RightCommand: return shortcut.modifiers == ShortcutModifier.command
        default: return false
        }
    }

    public static func isSupported(_ shortcut: ShortcutBinding) -> Bool {
        let supported = ShortcutModifier.control | ShortcutModifier.option | ShortcutModifier.shift
            | ShortcutModifier.command | ShortcutModifier.function
        switch Int(shortcut.keyCode) {
        case kVK_Function: return shortcut.modifiers == fn
        case kVK_Shift: return shortcut.modifiers == fnShift
        case kVK_RightOption: return shortcut.modifiers == ShortcutModifier.option
        case kVK_RightCommand: return shortcut.modifiers == ShortcutModifier.command
        case kVK_Escape, kVK_RightShift, kVK_Command, kVK_Control, kVK_RightControl,
             kVK_Option, kVK_CapsLock:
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
    public static let comboDisambiguationInterval: TimeInterval = 0.160
    public static let holdLockThreshold: TimeInterval = 0.280
    public static let defaultCommandBarShortcut = ShortcutBinding(
        keyCode: UInt16(kVK_ANSI_Slash),
        modifiers: ShortcutModifier.function,
        label: "Fn + /"
    )

    public var cancellationEnabled = false
    /// Kept in sync by the host app so Hybrid / Hold-to-Talk knows whether a press should stop a locked recording.
    public var isRecordingActive = false
    public var triggerGesture: ShortcutTriggerGesture = .tapToToggle {
        didSet {
            if oldValue != triggerGesture { cancelPendingHold(downgradeToLock: false) }
        }
    }
    public var commandBarShortcut: ShortcutBinding? = MacHotkeyMonitor.defaultCommandBarShortcut
    public var commandBarEnabled = false

    public var isCapturingShortcut = false {
        didSet {
            if oldValue != isCapturingShortcut {
                cancelPendingHold(downgradeToLock: false)
                functionGesture = FunctionShortcutGesture()
            }
        }
    }
    /// Optional 5-second diagnostic signal probe callback used by Settings -> Shortcuts to verify whether
    /// physical keys (especially external-keyboard `Fn`) actually reach HeyType's event tap.
    public var diagnosticProbeReceiver: ((CGEventType, UInt16, CGEventFlags) -> Bool)? {
        didSet {
            cancelPendingHold(downgradeToLock: false)
            functionGesture = FunctionShortcutGesture()
        }
    }
    public var bindings: [DictationMode: [ShortcutBinding]] = [:] {
        didSet {
            if oldValue != bindings {
                cancelPendingHold(downgradeToLock: false)
                updateBindings()
                functionGesture = FunctionShortcutGesture()
            }
        }
    }

    enum EventDecision: Equatable {
        case forward
        case consume
        case toggle(DictationMode)
        case start(DictationMode)
        case stopHold(DictationMode)
        case commandBar
        case cancel
    }

    private struct Chord: Hashable {
        let keyCode: UInt16
        let modifiers: UInt8
    }

    private struct PendingHold {
        let triggerKeyCode: UInt16
        let requiredFlag: CGEventFlags
        var expectedModifiers: UInt8
        var mode: DictationMode
        let pressedAt: TimeInterval
        let hidTrackedAtPress: Bool
        var startedRecording: Bool
        var downgradedToLock: Bool
    }

    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Queries hardware HID modifier state upstream of `.cgSessionEventTap` (returning `nil` from our session tap
    /// suppresses `.combinedSessionState` updates, so `.combinedSessionState` would falsely report released at 160 ms).
    var physicalFlagsProvider: () -> CGEventFlags = { CGEventSource.flagsState(.hidSystemState) }

    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "hotkey")

    private var modesByChord: [Chord: DictationMode] = [:]
    private var hasFunctionBinding = false
    private var functionGesture = FunctionShortcutGesture()
    private var consumesFunctionRelease = false
    private var pendingHold: PendingHold?
    private var holdTimer: Timer?
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var onToggle: (@MainActor (DictationMode) -> Void)?
    private var onStartHold: (@MainActor (DictationMode) -> Void)?
    private var onStopHold: (@MainActor (DictationMode) -> Void)?
    private var onCommandBar: (@MainActor () -> Void)?
    private var onCancel: (@MainActor () -> Void)?
    private var suppressedKeys: Set<UInt16> = []
    private var capturedKeys: Set<UInt16> = []

    public init() {}

    public static var isTrusted: Bool { AXIsProcessTrusted() }

    public static var isInputMonitoringAllowed: Bool { CGPreflightListenEventAccess() }

    @discardableResult
    public static func requestInputMonitoring() -> Bool { CGRequestListenEventAccess() }

    public static func requestTrust() {
        let option = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([option: true] as CFDictionary)
    }

    /// Reports whether the active `CGEventTap` Mach port is still valid and enabled in WindowServer.
    public var isEventTapHealthy: Bool {
        guard let tap else { return false }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }

    /// Re-enables a disabled event tap if its Mach port is still valid; returns `false` if the tap must be recreated.
    @discardableResult
    public func ensureHealthyIfStarted() -> Bool {
        guard let tap else { return false }
        guard CFMachPortIsValid(tap) else {
            if let runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, CFRunLoopMode.commonModes)
            }
            self.tap = nil
            self.runLoopSource = nil
            return false
        }
        if !CGEvent.tapIsEnabled(tap: tap), Self.isTrusted {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    @discardableResult
    public func start(
        onToggle: @escaping @MainActor (DictationMode) -> Void,
        onStartHold: (@MainActor (DictationMode) -> Void)? = nil,
        onStopHold: (@MainActor (DictationMode) -> Void)? = nil,
        onCommandBar: (@MainActor () -> Void)? = nil,
        onCancel: @escaping @MainActor () -> Void
    ) -> Bool {
        self.onToggle = onToggle
        self.onStartHold = onStartHold
        self.onStopHold = onStopHold
        self.onCommandBar = onCommandBar
        self.commandBarEnabled = onCommandBar != nil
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
        cancelPendingHold(downgradeToLock: false)
        resetEventState()
        onToggle = nil
        onStartHold = nil
        onStopHold = nil
        onCommandBar = nil
        onCancel = nil
        commandBarEnabled = false
        cancellationEnabled = false
    }

    deinit {
        holdTimer?.invalidate()
        if let tap { CFMachPortInvalidate(tap) }
    }

    /// Resets transient key state when the event tap is temporarily disabled by macOS (`P0-3`).
    /// If a hold-to-talk recording has already started, downgrades it to a locked recording so audio is never lost.
    func resetEventState() {
        suppressedKeys.removeAll()
        capturedKeys.removeAll()
        functionGesture = FunctionShortcutGesture()
        consumesFunctionRelease = false
        cancelPendingHold(downgradeToLock: true)
    }

    private func cancelPendingHold(downgradeToLock: Bool) {
        holdTimer?.invalidate()
        holdTimer = nil
        if downgradeToLock, var active = pendingHold, active.startedRecording {
            active.downgradedToLock = true
            // Clear pendingHold so releasing the physical key later will not stop the locked recording.
            pendingHold = nil
        } else {
            pendingHold = nil
        }
    }

    private func updateBindings() {
        var routes: [Chord: Set<DictationMode>] = [:]
        for (mode, shortcuts) in bindings {
            for shortcut in shortcuts where FunctionShortcutGesture.isSupported(shortcut) {
                let chord = Chord(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers)
                routes[chord, default: []].insert(mode)
            }
        }
        modesByChord = routes.compactMapValues { $0.count == 1 ? $0.first : nil }
        hasFunctionBinding = modesByChord.keys.contains { $0.modifiers & ShortcutModifier.function != 0 }
    }

    func mode(forKeyCode keyCode: UInt16, modifiers flags: CGEventFlags) -> DictationMode? {
        mode(keyCode: keyCode, modifiers: FunctionShortcutGesture.modifiers(from: flags))
    }

    private func mode(keyCode: UInt16, modifiers: UInt8) -> DictationMode? {
        modesByChord[Chord(keyCode: keyCode, modifiers: modifiers)]
    }

    private func isCommandBarChord(keyCode: UInt16, modifiers: UInt8) -> Bool {
        guard commandBarEnabled, let shortcut = commandBarShortcut else { return false }
        return shortcut.keyCode == keyCode && shortcut.modifiers == modifiers
    }

    /// Fires the 160 ms disambiguation timer if due, returning `.start(mode)` when the modifier is still physically held.
    @discardableResult
    func fireDisambiguationTimerIfDue(at now: TimeInterval? = nil) -> EventDecision? {
        let timestamp = now ?? clock()
        guard var hold = pendingHold, !hold.startedRecording,
              timestamp - hold.pressedAt >= Self.comboDisambiguationInterval - 0.0005 else {
            return nil
        }
        holdTimer?.invalidate()
        holdTimer = nil

        // Calibrate physical modifier state via `.hidSystemState` only when the hardware HID table reported the
        // modifier at press time (some keyboards / virtual HID drivers emit `flagsChanged` with `.maskSecondaryFn`
        // without setting it in `HIDSystemState`).
        if hold.hidTrackedAtPress, !physicalFlagsProvider().contains(hold.requiredFlag) {
            logger.notice("hold disambiguation aborted: physical modifier already released")
            pendingHold = nil
            functionGesture = FunctionShortcutGesture()
            consumesFunctionRelease = false
            return nil
        }
        hold.startedRecording = true
        pendingHold = hold
        isRecordingActive = true
        logger.notice("hold recording started mode=\(hold.mode.rawValue, privacy: .public)")
        return .start(hold.mode)
    }

    private func scheduleHoldTimer() {
        holdTimer?.invalidate()
        let timer = Timer(timeInterval: Self.comboDisambiguationInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let decision = self.fireDisambiguationTimerIfDue() else { return }
                self.dispatchDecision(decision)
            }
        }
        timer.tolerance = 0.008
        RunLoop.main.add(timer, forMode: .common)
        holdTimer = timer
    }

    func route(_ type: CGEventType, keyCode: UInt16, flags: CGEventFlags, isRepeat: Bool = false) -> EventDecision {
        let now = clock()

        if type == .flagsChanged {
            let isFunction = keyCode == FunctionShortcutGesture.functionKey
            let isSoloMod = isFunction
                || keyCode == FunctionShortcutGesture.rightOptionKey
                || keyCode == FunctionShortcutGesture.rightCommandKey

            // Check if Fn + Left Shift overlapped while waiting in 160 ms disambiguation window
            if keyCode == FunctionShortcutGesture.leftShiftKey,
               var hold = pendingHold,
               hold.triggerKeyCode == FunctionShortcutGesture.functionKey,
               !hold.startedRecording,
               flags.contains(.maskSecondaryFn),
               flags.contains(.maskShift),
               let shiftMode = mode(keyCode: FunctionShortcutGesture.leftShiftKey, modifiers: ShortcutModifier.function | ShortcutModifier.shift) {
                hold.mode = shiftMode
                hold.expectedModifiers = ShortcutModifier.function | ShortcutModifier.shift
                pendingHold = hold
            } else if let hold = pendingHold,
                      !hold.startedRecording,
                      keyCode != hold.triggerKeyCode,
                      flags.contains(hold.requiredFlag) {
                let currentMods = FunctionShortcutGesture.modifiers(from: flags)
                if currentMods & ~hold.expectedModifiers != 0 {
                    cancelPendingHold(downgradeToLock: false)
                }
            }

            let completed = functionGesture.flagsChanged(keyCode: keyCode, flags: flags)

            // Handle release when a Hold / Hybrid gesture is active for this modifier key
            if let hold = pendingHold, hold.triggerKeyCode == keyCode, !flags.contains(hold.requiredFlag) {
                holdTimer?.invalidate()
                holdTimer = nil
                pendingHold = nil
                consumesFunctionRelease = false

                if hold.startedRecording {
                    if hold.downgradedToLock {
                        return .consume
                    }
                    let heldDuration = now - hold.pressedAt
                    if triggerGesture == .holdToTalk || heldDuration >= Self.holdLockThreshold {
                        isRecordingActive = false
                        logger.notice("hold recording stopped mode=\(hold.mode.rawValue, privacy: .public) held_ms=\(Int(heldDuration * 1000), privacy: .public)")
                        return .stopHold(hold.mode)
                    }
                    // Hybrid press between 160 ms and 280 ms: keep recording locked!
                    return .consume
                } else {
                    // Released before 160 ms disambiguation timer fired
                    if triggerGesture == .hybrid, let completed, let resolved = mode(keyCode: completed.keyCode, modifiers: completed.modifiers) {
                        isRecordingActive = true
                        return .toggle(resolved)
                    }
                    return .consume
                }
            }

            if let completed, let resolved = mode(keyCode: completed.keyCode, modifiers: completed.modifiers) {
                consumesFunctionRelease = false
                if isRecordingActive { isRecordingActive = false }
                return .toggle(resolved)
            }

            // Press edge for Hold-to-Talk / Hybrid when not already in a locked recording
            if triggerGesture != .tapToToggle, !isRecordingActive, pendingHold == nil, isSoloMod {
                let reqFlag: CGEventFlags = isFunction ? .maskSecondaryFn : (keyCode == FunctionShortcutGesture.rightOptionKey ? .maskAlternate : .maskCommand)
                let reqMod: UInt8 = isFunction ? ShortcutModifier.function : (keyCode == FunctionShortcutGesture.rightOptionKey ? ShortcutModifier.option : ShortcutModifier.command)
                if flags.contains(reqFlag), FunctionShortcutGesture.modifiers(from: flags) == reqMod,
                   let boundMode = mode(keyCode: keyCode, modifiers: reqMod) {
                    pendingHold = PendingHold(
                        triggerKeyCode: keyCode,
                        requiredFlag: reqFlag,
                        expectedModifiers: reqMod,
                        mode: boundMode,
                        pressedAt: now,
                        hidTrackedAtPress: physicalFlagsProvider().contains(reqFlag),
                        startedRecording: false,
                        downgradedToLock: false
                    )
                    scheduleHoldTimer()
                    if isFunction {
                        consumesFunctionRelease = true
                    }
                    return .consume
                } else if isFunction, flags.contains(.maskSecondaryFn), flags.contains(.maskShift),
                          let shiftMode = mode(keyCode: FunctionShortcutGesture.leftShiftKey, modifiers: ShortcutModifier.function | ShortcutModifier.shift) {
                    pendingHold = PendingHold(
                        triggerKeyCode: FunctionShortcutGesture.functionKey,
                        requiredFlag: .maskSecondaryFn,
                        expectedModifiers: ShortcutModifier.function | ShortcutModifier.shift,
                        mode: shiftMode,
                        pressedAt: now,
                        hidTrackedAtPress: physicalFlagsProvider().contains(.maskSecondaryFn),
                        startedRecording: false,
                        downgradedToLock: false
                    )
                    scheduleHoldTimer()
                    consumesFunctionRelease = true
                    return .consume
                }
            }

            guard isFunction else { return .forward }
            if flags.contains(.maskSecondaryFn) {
                consumesFunctionRelease = consumesFunctionRelease || hasFunctionBinding || (commandBarEnabled && (commandBarShortcut?.modifiers ?? 0) & ShortcutModifier.function != 0)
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

        // Calibration: if physical modifier was released behind our back (e.g. system alert swallowed flagsChanged), clear stale Fn state.
        let calibratedFlags: CGEventFlags
        if functionGesture.isPressed, !flags.contains(.maskSecondaryFn), !physicalFlagsProvider().contains(.maskSecondaryFn) {
            calibratedFlags = flags
        } else {
            calibratedFlags = flags
        }

        let modifiersBeforeClear = functionGesture.ordinaryModifiers(from: calibratedFlags)
        functionGesture.ordinaryKeyPressed(keyCode: keyCode, flags: calibratedFlags)

        if let hold = pendingHold {
            if !hold.startedRecording {
                // Ordinary key pressed within 160 ms disambiguation window: cancel hold and evaluate combo chord!
                cancelPendingHold(downgradeToLock: false)
            } else {
                // Ordinary key pressed AFTER hold recording already started: downgrade to locked recording without losing audio!
                cancelPendingHold(downgradeToLock: true)
            }
        }

        if suppressedKeys.contains(keyCode) { return .consume }
        guard !isRepeat else { return .forward }

        if keyCode == UInt16(kVK_Escape), modifiersBeforeClear == 0, cancellationEnabled {
            suppressedKeys.insert(keyCode)
            isRecordingActive = false
            return .cancel
        }
        if isCommandBarChord(keyCode: keyCode, modifiers: modifiersBeforeClear) {
            suppressedKeys.insert(keyCode)
            return .commandBar
        }
        if let resolved = mode(keyCode: keyCode, modifiers: modifiersBeforeClear) {
            suppressedKeys.insert(keyCode)
            return .toggle(resolved)
        }
        return .forward
    }

    private func dispatchDecision(_ decision: EventDecision) {
        Task { @MainActor [weak self] in
            guard let self, tap != nil, !isCapturingShortcut, !IsSecureEventInputEnabled() else { return }
            switch decision {
            case .toggle(let mode):
                onToggle?(mode)
            case .start(let mode):
                if let onStartHold { onStartHold(mode) } else { onToggle?(mode) }
            case .stopHold(let mode):
                if let onStopHold { onStopHold(mode) } else { onToggle?(mode) }
            case .commandBar:
                onCommandBar?()
            case .cancel:
                if cancellationEnabled { onCancel?() }
            case .forward, .consume:
                break
            }
        }
    }

    private func handle(_ type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            resetEventState()
            if isCapturingShortcut { MacShortcutCaptureRouting.receive?(type, event) }
            if let tap, Self.isTrusted { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        if WritebackEvent.isOwn(event) { return pass }
        guard let key = UInt16(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return pass }
        if IsSecureEventInputEnabled() {
            resetEventState()
            return pass
        }
        if !isCapturingShortcut, let probe = diagnosticProbeReceiver {
            if probe(type, key, event.flags) {
                return nil
            }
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
        case .forward:
            return pass
        case .consume:
            return nil
        case .toggle, .start, .stopHold, .commandBar, .cancel:
            dispatchDecision(decision)
            return nil
        }
    }
}
