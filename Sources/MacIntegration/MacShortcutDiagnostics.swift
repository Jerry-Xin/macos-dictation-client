import AppKit
import Carbon
import CoreGraphics
import Darwin
import DictationContracts
import Foundation
import IOKit

/// Actionable diagnosis when macOS global shortcuts cannot fire even though the user expects them to.
public enum MacShortcutBlockingIssue: Equatable, Sendable {
    /// App is running inside a mounted `.dmg` (`/Volumes/...`) or Gatekeeper App Translocation temporary path,
    /// causing macOS TCC Accessibility / Input Monitoring grants to bind to an ephemeral path.
    case translocatedOrDiskImage(bundlePath: String)
    /// `AXIsProcessTrusted()` is `true`, yet `CGEvent.tapCreate(.cgSessionEventTap, ...)` returned `nil`
    /// (stale TCC Accessibility entry after reinstall/move, or Input Monitoring denied on macOS 27+).
    case eventTapCreationFailed(inputMonitoringAllowed: Bool)
    /// Another process is holding macOS `Secure Event Input` (`EnableSecureEventInput`), causing WindowServer
    /// and HeyType to suspend all global shortcut delivery.
    case secureInputLocked(ownerPID: Int32?, ownerAppName: String?)
}

/// Result of a live key-signal diagnostic probe in Settings -> Shortcuts.
public enum MacShortcutProbeObservation: Equatable, Sendable {
    /// macOS delivered `.maskSecondaryFn` / `kVK_Function` to HeyType's global event tap.
    case receivedFunctionSignal(summary: String)
    /// macOS delivered an unmodified ordinary key (e.g. user held external keyboard `Fn` + `Space`,
    /// and the keyboard firmware swallowed `Fn` and only sent bare `Space` to macOS).
    case receivedBareKeyWithoutFunction(keyLabel: String)
    /// macOS delivered a valid non-Fn modifier shortcut (e.g. `Right Option` or `⌥Space`).
    case receivedNonFunctionShortcut(summary: String)
}

/// Evaluates global shortcut health without polling expensive IOKit properties when everything is healthy.
public struct MacShortcutHealthEvaluator: Sendable {
    /// Minimum continuous duration (seconds) before flagging Secure Input when HeyType is not frontmost.
    public static let backgroundSecureInputGraceSeconds: TimeInterval = 8.0

    private var secureInputStartedAt: TimeInterval?

    public init() {}

    public mutating func evaluate(
        bundlePath: String,
        accessibilityTrusted: Bool,
        eventTapHealthy: Bool,
        inputMonitoringAllowed: Bool,
        secureInputEnabled: Bool,
        isOwnAppFrontmost: Bool,
        isWorkspaceVisible: Bool,
        now: TimeInterval,
        resolveSecureInputOwner: () -> (pid: Int32?, appName: String?) = MacShortcutHealthEvaluator.systemSecureInputOwner
    ) -> MacShortcutBlockingIssue? {
        if !secureInputEnabled {
            secureInputStartedAt = nil
        } else if secureInputStartedAt == nil {
            secureInputStartedAt = now
        }

        if Self.isTranslocatedOrDiskImagePath(bundlePath) {
            return .translocatedOrDiskImage(bundlePath: bundlePath)
        }

        // Only flag eventTapCreationFailed once Accessibility itself reports trusted;
        // when Accessibility is not yet trusted, the standard Accessibility onboarding prompt handles it.
        if accessibilityTrusted, !eventTapHealthy {
            return .eventTapCreationFailed(inputMonitoringAllowed: inputMonitoringAllowed)
        }

        if accessibilityTrusted, secureInputEnabled {
            let heldSeconds = now - (secureInputStartedAt ?? now)
            // Avoid false alarms when the user is briefly typing a password in another app;
            // DO alert immediately when HeyType itself is frontmost (user opened HeyType to see why shortcuts failed)
            // or when Secure Input remains stuck while HeyType's window is open.
            if isOwnAppFrontmost || (isWorkspaceVisible && heldSeconds >= Self.backgroundSecureInputGraceSeconds) {
                let owner = resolveSecureInputOwner()
                // Ignore if our own process ever owns Secure Input (e.g. an API key secure text field is focused).
                if owner.pid != getpid() {
                    return .secureInputLocked(ownerPID: owner.pid, ownerAppName: owner.appName)
                }
            }
        }

        return nil
    }

    public static func isTranslocatedOrDiskImagePath(_ path: String) -> Bool {
        let normalized = (path as NSString).standardizingPath
        return normalized.contains("/AppTranslocation/") || normalized.hasPrefix("/Volumes/")
    }

    /// Queries IORegistry `IOConsoleUsers` for `kCGSSessionSecureInputPID` and resolves its localized app/process name.
    public static func systemSecureInputOwner() -> (pid: Int32?, appName: String?) {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != MACH_PORT_NULL else { return (nil, nil) }
        defer { IOObjectRelease(root) }

        guard let users = IORegistryEntryCreateCFProperty(
            root,
            "IOConsoleUsers" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? [[String: Any]] else {
            return (nil, nil)
        }

        for entry in users {
            if let number = entry["kCGSSessionSecureInputPID"] as? NSNumber {
                let pid = number.int32Value
                guard pid > 0 else { continue }
                if let app = NSRunningApplication(processIdentifier: pid) {
                    let name = app.localizedName ?? app.bundleIdentifier
                    if let name, !name.isEmpty {
                        return (pid, name)
                    }
                }
                if let procName = processName(for: pid) {
                    return (pid, procName)
                }
                return (pid, nil)
            }
        }
        return (nil, nil)
    }

    private static func processName(for pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(cString: buffer)
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? nil : last
    }

    /// Classifies a raw keyboard event received during the interactive 5-second shortcut signal probe.
    public static func classifyProbeEvent(
        type: CGEventType,
        keyCode: UInt16,
        flags: CGEventFlags
    ) -> MacShortcutProbeObservation? {
        if type == .flagsChanged {
            if keyCode == UInt16(kVK_Function), flags.contains(.maskSecondaryFn) {
                return .receivedFunctionSignal(summary: "Fn")
            }
            if keyCode == UInt16(kVK_RightOption), flags.contains(.maskAlternate) {
                return .receivedNonFunctionShortcut(summary: "Right Option")
            }
            if keyCode == UInt16(kVK_RightCommand), flags.contains(.maskCommand) {
                return .receivedNonFunctionShortcut(summary: "Right Command")
            }
            return nil
        }

        guard type == .keyDown else { return nil }
        let mods = FunctionShortcutGesture.modifiers(from: flags)
        if keyCode == UInt16(kVK_Escape), mods == 0 {
            return nil
        }
        let keyLabel = describeKey(keyCode)
        if flags.contains(.maskSecondaryFn) {
            let extraMods = describeModifiers(mods & ~ShortcutModifier.function)
            return .receivedFunctionSignal(summary: "Fn + \(extraMods)\(keyLabel)")
        }
        if mods == 0 {
            return .receivedBareKeyWithoutFunction(keyLabel: keyLabel)
        }
        return .receivedNonFunctionShortcut(summary: describeModifiers(mods) + keyLabel)
    }

    private static func describeModifiers(_ modifiers: UInt8) -> String {
        var parts: [String] = []
        if modifiers & ShortcutModifier.control != 0 { parts.append("⌃") }
        if modifiers & ShortcutModifier.option != 0 { parts.append("⌥") }
        if modifiers & ShortcutModifier.shift != 0 { parts.append("⇧") }
        if modifiers & ShortcutModifier.command != 0 { parts.append("⌘") }
        return parts.joined()
    }

    private static func describeKey(_ keyCode: UInt16) -> String {
        switch Int(keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return, kVK_ANSI_KeypadEnter: return "Return"
        case kVK_Tab: return "Tab"
        case kVK_Delete: return "Backspace"
        case kVK_ForwardDelete: return "Delete"
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default: return "keyCode \(keyCode)"
        }
    }
}
