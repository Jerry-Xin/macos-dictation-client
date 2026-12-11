import AppKit
import ApplicationServices
import Carbon
import DictationContracts

@MainActor
public final class MacTextTargeting: TextTargeting {
    private let maximumSelectionLength = 4_000
    private let observationLength = 48
    private var snapshot: Snapshot?
    private var delivering = false

    public init() {}

    public func capture(includeSelection: Bool) -> FocusAnchor? {
        snapshot = nil
        guard let application = NSWorkspace.shared.frontmostApplication else { return nil }

        let appName = application.localizedName ?? application.bundleIdentifier ?? "Unknown app"
        let bundle = application.bundleIdentifier
        let secured = IsSecureEventInputEnabled() || Self.isCredentialApp(bundle)
        let unidentified = FocusAnchor(
            appName: appName,
            bundleIdentifier: bundle,
            isEditable: false,
            isProtected: secured
        )
        guard !secured, AXIsProcessTrusted(), let focus = focusedField(in: application) else {
            return unidentified
        }

        if isSecureField(focus.field) {
            return FocusAnchor(appName: appName, bundleIdentifier: bundle, isEditable: false, isProtected: true)
        }
        guard
            application.processIdentifier != ProcessInfo.processInfo.processIdentifier,
            !Self.isTerminal(bundle),
            isEditable(focus.field),
            let selection = selectionRange(in: focus.field)
        else { return unidentified }

        let state = fieldState(in: focus.field, selection: selection, includeSelection: includeSelection)
        let anchor = FocusAnchor(
            appName: appName,
            bundleIdentifier: bundle,
            isEditable: true,
            selectedText: state.selectionText
        )
        snapshot = Snapshot(id: anchor.id, focus: focus, state: state)
        return anchor
    }

    public func deliver(
        _ text: String,
        to anchor: FocusAnchor,
        replaceSelection: Bool
    ) async -> DeliveryResult {
        guard
            !delivering,
            !Task.isCancelled,
            !text.isEmpty,
            !anchor.isProtected,
            anchor.isEditable,
            let target = snapshot,
            target.id == anchor.id
        else { return .previewRequired }

        // Do not allow another attempt from the same captured target.
        snapshot = nil
        delivering = true
        defer { delivering = false }

        if replaceSelection {
            guard let original = target.state.selectionText, !original.isEmpty else { return .previewRequired }
        } else if target.state.selection.length != 0 {
            return .previewRequired
        }

        guard
            validate(target, includeSelection: replaceSelection),
            let keyCode = PasteShortcut.currentKeyCode(),
            let events = makePasteEvents(keyCode: keyCode)
        else { return .previewRequired }

        let pasteboard = NSPasteboard.general
        guard
            let saved = ClipboardSnapshot.capture(pasteboard),
            validate(target, includeSelection: replaceSelection),
            !Task.isCancelled,
            pasteboard.changeCount == saved.changeCount
        else { return .previewRequired }

        let pending = NSPasteboardItem()
        guard pending.setString(text, forType: .string) else { return .previewRequired }
        let cleared = pasteboard.clearContents()
        guard pasteboard.changeCount == cleared else { return .previewRequired }
        guard pasteboard.writeObjects([pending]) else {
            saved.restore(on: pasteboard, ifUnchanged: cleared)
            return .previewRequired
        }

        let ownedCount = pasteboard.changeCount
        defer { saved.restore(on: pasteboard, ifUnchanged: ownedCount) }
        guard
            PasteShortcut.currentKeyCode() == keyCode,
            validate(target, includeSelection: replaceSelection),
            NSWorkspace.shared.frontmostApplication?.processIdentifier == target.focus.pid,
            !IsSecureEventInputEnabled(),
            !Task.isCancelled,
            pasteboard.changeCount == ownedCount
        else { return .previewRequired }

        events.down.postToPid(target.focus.pid)
        events.up.postToPid(target.focus.pid)

        // The target reads the pasteboard asynchronously. Preserve the data even if
        // the calling task is canceled after the events have already been sent.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(280)) {
                continuation.resume()
            }
        }
        return confirmInsertion(text, into: target) ? .inserted : .unknown
    }

    public func discard(_ anchor: FocusAnchor) {
        if snapshot?.id == anchor.id { snapshot = nil }
    }

    private struct Snapshot {
        let id: UUID
        let focus: Focus
        let state: FieldState
    }

    private struct Focus {
        let pid: pid_t
        let field: AXUIElement
        let window: AXUIElement

        func matches(_ other: Self) -> Bool {
            pid == other.pid && CFEqual(field, other.field) && CFEqual(window, other.window)
        }
    }

    private struct FieldState {
        let selection: CFRange
        let characterCount: Int?
        let beforeCaret: String?
        let afterCaret: String?
        let selectionText: String?

        func matches(_ other: Self) -> Bool {
            selection.location == other.selection.location
                && selection.length == other.selection.length
                && characterCount == other.characterCount
                && beforeCaret == other.beforeCaret
                && afterCaret == other.afterCaret
                && selectionText == other.selectionText
        }
    }

    private func validate(_ target: Snapshot, includeSelection: Bool) -> Bool {
        guard
            AXIsProcessTrusted(),
            !IsSecureEventInputEnabled(),
            let application = NSWorkspace.shared.frontmostApplication,
            application.processIdentifier == target.focus.pid,
            let current = focusedField(in: application),
            target.focus.matches(current),
            !isSecureField(current.field),
            isEditable(current.field),
            let range = selectionRange(in: current.field)
        else { return false }

        return target.state.matches(
            fieldState(in: current.field, selection: range, includeSelection: includeSelection)
        )
    }

    private func confirmInsertion(_ text: String, into target: Snapshot) -> Bool {
        guard
            !IsSecureEventInputEnabled(),
            let application = NSWorkspace.shared.frontmostApplication,
            application.processIdentifier == target.focus.pid,
            let current = focusedField(in: application),
            target.focus.matches(current),
            !isSecureField(current.field),
            let selection = selectionRange(in: current.field)
        else { return false }

        let length = text.utf16.count
        let start = target.state.selection.location
        guard
            length <= maximumSelectionLength,
            start <= Int.max - length,
            selection.location == start + length,
            selection.length == 0
        else { return false }

        if let oldCount = target.state.characterCount, let newCount = characterCount(in: current.field) {
            let replacedLength = target.state.selection.length
            guard oldCount >= replacedLength, oldCount - replacedLength <= Int.max - length else { return false }
            if newCount != oldCount - replacedLength + length { return false }
        }
        return readText(in: current.field, range: CFRange(location: start, length: length)) == text
    }

    private func focusedField(in application: NSRunningApplication) -> Focus? {
        let pid = application.processIdentifier
        let applicationElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(applicationElement, 0.12)
        guard let field = element(kAXFocusedUIElementAttribute, in: applicationElement) else { return nil }
        AXUIElementSetMessagingTimeout(field, 0.12)

        var owner: pid_t = 0
        guard AXUIElementGetPid(field, &owner) == .success, owner == pid else { return nil }
        guard let window = element(kAXWindowAttribute, in: field)
            ?? element(kAXFocusedWindowAttribute, in: applicationElement)
        else { return nil }
        return Focus(pid: pid, field: field, window: window)
    }

    private func isEditable(_ field: AXUIElement) -> Bool {
        let role = attribute(kAXRoleAttribute, in: field) as? String
        guard
            role == kAXTextAreaRole || role == kAXTextFieldRole || role == kAXComboBoxRole,
            !([kAXTitleAttribute, kAXDescriptionAttribute].contains { name in
                let label = attribute(name, in: field) as? String
                return label?.range(of: "terminal", options: .caseInsensitive) != nil
            })
        else { return false }

        if let enabled = attribute(kAXEnabledAttribute, in: field) as? Bool, !enabled { return false }
        return isSettable(kAXValueAttribute, in: field) || isSettable(kAXSelectedTextAttribute, in: field)
            || attribute("AXEditable", in: field) as? Bool == true
    }

    private func isSecureField(_ field: AXUIElement) -> Bool {
        attribute(kAXSubroleAttribute, in: field) as? String == kAXSecureTextFieldSubrole
            || attribute(kAXRoleAttribute, in: field) as? String == kAXSecureTextFieldSubrole
    }

    private func fieldState(in field: AXUIElement, selection: CFRange, includeSelection: Bool) -> FieldState {
        let count = characterCount(in: field)
        let start = max(0, selection.location - observationLength)
        let end = selection.location + selection.length
        let before = CFRange(location: start, length: selection.location - start)
        let after = count.map { CFRange(location: end, length: min(observationLength, max(0, $0 - end))) }
        let selectedText: String? = if includeSelection, selection.length > 0, selection.length <= maximumSelectionLength {
            readText(in: field, range: selection)
                ?? (attribute(kAXSelectedTextAttribute, in: field) as? String)
                    .flatMap { $0.utf16.count <= maximumSelectionLength ? $0 : nil }
        } else {
            nil
        }

        return FieldState(
            selection: selection,
            characterCount: count,
            beforeCaret: readText(in: field, range: before),
            afterCaret: after.flatMap { readText(in: field, range: $0) },
            selectionText: selectedText
        )
    }

    private func attribute(_ name: String, in element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func element(_ name: String, in parent: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, in: parent), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func selectionRange(in field: AXUIElement) -> CFRange? {
        guard
            let value = attribute(kAXSelectedTextRangeAttribute, in: field),
            CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        guard
            AXValueGetValue(value as! AXValue, .cfRange, &range),
            range.location >= 0,
            range.length >= 0,
            range.location <= Int.max - range.length
        else { return nil }
        return range
    }

    private func characterCount(in field: AXUIElement) -> Int? {
        guard
            let count = attribute(kAXNumberOfCharactersAttribute, in: field) as? Int,
            count >= 0
        else { return nil }
        return count
    }

    private func readText(in field: AXUIElement, range: CFRange) -> String? {
        if range.length == 0 { return "" }
        var range = range
        guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(
            field, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &value
        ) == .success {
            return value as? String
        }

        // Some small text fields only expose AXValue. Avoid reading a whole document.
        guard
            let count = characterCount(in: field),
            count <= maximumSelectionLength,
            range.location + range.length <= count,
            let contents = attribute(kAXValueAttribute, in: field) as? String
        else { return nil }
        let storage = contents as NSString
        guard range.location + range.length <= storage.length else { return nil }
        return storage.substring(with: NSRange(location: range.location, length: range.length))
    }

    private func isSettable(_ name: String, in element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    private func makePasteEvents(keyCode: CGKeyCode) -> (down: CGEvent, up: CGEvent)? {
        guard
            let source = CGEventSource(stateID: .privateState),
            let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return (down, up)
    }

    private static func isTerminal(_ identifier: String?) -> Bool {
        guard let identifier = identifier?.lowercased() else { return false }
        return [
            "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable",
            "com.mitchellh.ghostty", "io.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm",
            "org.wezfurlong.wezterm"
        ].contains(identifier)
    }

    private static func isCredentialApp(_ identifier: String?) -> Bool {
        guard let identifier = identifier?.lowercased() else { return false }
        return identifier == "com.apple.passwords" || identifier == "com.apple.keychainaccess"
            || identifier.hasPrefix("com.1password.") || identifier.hasPrefix("com.agilebits.")
            || identifier.hasPrefix("com.bitwarden.")
    }
}

private struct ClipboardSnapshot {
    let changeCount: Int
    let items: [NSPasteboardItem]

    static func capture(_ pasteboard: NSPasteboard) -> Self? {
        let changeCount = pasteboard.changeCount
        let maximumBytes = 16 * 1024 * 1024
        var bytes = 0
        var saved: [NSPasteboardItem] = []
        guard let originals = pasteboard.pasteboardItems else { return nil }
        for original in originals {
            let types = original.types
            guard !types.isEmpty, !types.contains(where: { type in
                type.rawValue == "org.nspasteboard.ConcealedType"
                    || type.rawValue == "org.nspasteboard.TransientType"
            }) else { return nil }
            let copy = NSPasteboardItem()
            for type in types {
                guard
                    let data = original.data(forType: type),
                    data.count <= maximumBytes - bytes,
                    copy.setData(data, forType: type)
                else { return nil }
                bytes += data.count
            }
            saved.append(copy)
        }
        guard pasteboard.changeCount == changeCount else { return nil }
        return Self(changeCount: changeCount, items: saved)
    }

    func restore(on pasteboard: NSPasteboard, ifUnchanged ownedCount: Int) {
        guard pasteboard.changeCount == ownedCount else { return }
        pasteboard.clearContents()
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }
}
