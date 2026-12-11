import AppKit
import ApplicationServices
import Carbon
import DictationContracts
import OSLog

@MainActor
public final class MacTextTargeting: TextTargeting {
    private let maximumSelectionLength = 4_000
    private let observationLength = 48
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "writeback")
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
        guard !secured, AXIsProcessTrusted() else {
            logger.notice("capture skipped: permission or protected input")
            return unidentified
        }
        guard let focus = focusedField(in: application) else {
            logger.notice("capture skipped: focused field or window unavailable")
            return unidentified
        }

        if isSecureField(focus.field) {
            logger.notice("capture skipped: protected field")
            return FocusAnchor(appName: appName, bundleIdentifier: bundle, isEditable: false, isProtected: true)
        }
        guard
            application.processIdentifier != ProcessInfo.processInfo.processIdentifier,
            !Self.isTerminal(bundle),
            isEditable(focus.field),
            let selection = selectionRange(in: focus.field)
        else {
            logger.notice("capture skipped: editable field or caret unavailable")
            return unidentified
        }

        guard let state = fieldState(in: focus.field, selection: selection, includeSelection: includeSelection)
        else {
            logger.notice("capture skipped: field offsets unavailable")
            return unidentified
        }
        let anchor = FocusAnchor(
            appName: appName,
            bundleIdentifier: bundle,
            isEditable: true,
            selectedText: state.selectionText
        )
        let web = prefersWebPaste(bundleIdentifier: bundle, hasWebAreaAncestor: hasWebAreaAncestor(of: focus))
        snapshot = Snapshot(id: anchor.id, focus: focus, state: state, web: web)
        logger.info("capture ready: web=\(web, privacy: .public)")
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

        guard let focus = validatedFocus(target, includeSelection: replaceSelection) else { return .previewRequired }
        if !target.web, target.state.hasReadableContext, isSettable(kAXSelectedTextAttribute, in: focus.field) {
            guard
                let current = validatedFocus(target, includeSelection: replaceSelection),
                !Task.isCancelled
            else { return .previewRequired }
            let status = AXUIElementSetAttributeValue(current.field, kAXSelectedTextAttribute as CFString, text as CFString)
            logger.info("dispatch: selected-text status=\(status.rawValue, privacy: .public)")
            if status == .success {
                return await observeDelivery(text, target: target, transport: .selectedText)
            }
            guard canUsePasteAfterSelectedTextError(status) else { return .unknown }
        }

        return await paste(text, into: target, replaceSelection: replaceSelection)
    }

    private func paste(_ text: String, into target: Snapshot, replaceSelection: Bool) async -> DeliveryResult {
        let menuItem = target.web ? pasteMenuItem(pid: target.focus.pid) : nil
        if target.web, menuItem == nil { logger.info("prepare: standard Paste menu item unavailable") }
        if menuItem == nil, target.web {
            for _ in 0..<8 {
                if Task.isCancelled || !physicalPasteModifiersHeld() { break }
                await waitForDelivery(milliseconds: 25)
            }
        }

        let pasteboard = NSPasteboard.general
        guard let saved = ClipboardSnapshot.capture(pasteboard) else {
            logger.notice("prepare skipped: clipboard snapshot unavailable")
            return .previewRequired
        }
        guard canDispatchPaste(to: target, replaceSelection: replaceSelection, clipboard: pasteboard,
                               ownedCount: saved.changeCount) else { return .previewRequired }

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

        if let menuItem, attribute(kAXEnabledAttribute, in: menuItem) as? Bool == true {
            guard canDispatchPaste(to: target, replaceSelection: replaceSelection, clipboard: pasteboard,
                                   ownedCount: ownedCount) else { return .previewRequired }
            let status = AXUIElementPerformAction(menuItem, kAXPressAction as CFString)
            logger.info("dispatch: menu status=\(status.rawValue, privacy: .public)")
            if status == .success { return await observeDelivery(text, target: target, transport: .menu) }
            guard canUseKeyPasteAfterMenuError(status) else { return .unknown }
        }

        guard
            CGPreflightPostEventAccess(),
            !target.web || !physicalPasteModifiersHeld(),
            let keyCode = PasteShortcut.currentKeyCode(),
            let events = makePasteEvents(keyCode: keyCode)
        else {
            logger.notice("dispatch skipped: key injection unavailable")
            return .previewRequired
        }
        guard canDispatchPaste(to: target, replaceSelection: replaceSelection, clipboard: pasteboard,
                               ownedCount: ownedCount) else { return .previewRequired }

        events.down.postToPid(target.focus.pid)
        events.up.postToPid(target.focus.pid)
        logger.info("dispatch: processKey")
        return await observeDelivery(text, target: target, transport: .processKey)
    }

    private func canDispatchPaste(
        to target: Snapshot, replaceSelection: Bool, clipboard: NSPasteboard, ownedCount: Int
    ) -> Bool {
        guard validatedFocus(target, includeSelection: replaceSelection) != nil else { return false }
        guard
            !Task.isCancelled,
            clipboard.changeCount == ownedCount,
            !IsSecureEventInputEnabled(),
            NSWorkspace.shared.frontmostApplication?.processIdentifier == target.focus.pid
        else {
            logger.notice("dispatch skipped: foreground, secure input, clipboard, or cancellation changed")
            return false
        }
        return true
    }

    private func observeDelivery(_ text: String, target: Snapshot, transport: WritebackTransport) async -> DeliveryResult {
        // A browser may consume the clipboard on a later run-loop turn. Keep it until
        // confirmed or until the bounded observation window ends, even if canceled.
        let intervals = transport == .selectedText ? [0, 120] : target.web ? [180, 250, 400] : [450]
        for interval in intervals {
            if interval > 0 { await waitForDelivery(milliseconds: interval) }
            if confirmInsertion(text, into: target, maySelectInsertedText: transport == .selectedText) {
                logger.info("confirm: \(transport.rawValue, privacy: .public) verified")
                return .inserted
            }
        }
        logger.notice("confirm: \(transport.rawValue, privacy: .public) unknown")
        return .unknown
    }

    private func waitForDelivery(milliseconds: Int) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(milliseconds)) {
                continuation.resume()
            }
        }
    }

    public func discard(_ anchor: FocusAnchor) {
        if snapshot?.id == anchor.id { snapshot = nil }
    }

    private struct Snapshot {
        let id: UUID
        let focus: Focus
        let state: FieldState
        let web: Bool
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

        var hasReadableContext: Bool { characterCount != nil && beforeCaret != nil && afterCaret != nil }

        func matches(_ other: Self) -> Bool {
            selection.location == other.selection.location
                && selection.length == other.selection.length
                && characterCount == other.characterCount
                && beforeCaret == other.beforeCaret
                && afterCaret == other.afterCaret
                && selectionText == other.selectionText
        }
    }

    private func validatedFocus(_ target: Snapshot, includeSelection: Bool) -> Focus? {
        guard
            AXIsProcessTrusted(),
            !IsSecureEventInputEnabled(),
            let application = NSWorkspace.shared.frontmostApplication,
            application.processIdentifier == target.focus.pid
        else {
            logger.notice("validation failed: permission, secure input, or frontmost application changed")
            return nil
        }
        guard
            let current = focusedField(in: application),
            target.focus.matches(current),
            !isSecureField(current.field),
            isEditable(current.field)
        else {
            logger.notice("validation failed: focused window or editable field changed")
            return nil
        }
        guard
            let range = selectionRange(in: current.field),
            let state = fieldState(in: current.field, selection: range, includeSelection: includeSelection),
            target.state.matches(state)
        else {
            logger.notice("validation failed: caret or field state changed")
            return nil
        }
        return current
    }

    private func confirmInsertion(_ text: String, into target: Snapshot, maySelectInsertedText: Bool) -> Bool {
        guard
            !IsSecureEventInputEnabled(),
            let application = NSWorkspace.shared.frontmostApplication,
            application.processIdentifier == target.focus.pid,
            let current = focusedField(in: application),
            target.focus.matches(current),
            !isSecureField(current.field),
            let selection = selectionRange(in: current.field)
        else { return false }

        // Web editors normalize line endings on paste. Native controls continue
        // to be verified against the exact supplied text and UTF-16 offsets.
        let expected = target.web ? normalizeWebLineEndings(text) : text
        let length = expected.utf16.count
        let original = target.state
        let start = original.selection.location
        guard
            length <= maximumSelectionLength,
            matchesInsertedSelection(selection, replacing: original.selection, length: length,
                                     maySelectInsertedText: maySelectInsertedText)
        else { return false }

        let info = textInfo(in: current.field)
        if let oldCount = original.characterCount {
            let replacedLength = original.selection.length
            guard oldCount >= replacedLength, oldCount - replacedLength <= Int.max - length,
                  info.count == oldCount - replacedLength + length else { return false }
        }
        let prefixStart = max(0, start - observationLength)
        if let before = original.beforeCaret,
           readText(in: current.field, range: CFRange(location: prefixStart, length: start - prefixStart), info: info) != before {
            return false
        }
        if let after = original.afterCaret,
           readText(in: current.field, range: CFRange(location: start + length, length: after.utf16.count), info: info) != after {
            return false
        }
        return readText(in: current.field, range: CFRange(location: start, length: length), info: info) == expected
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

    private func hasWebAreaAncestor(of focus: Focus) -> Bool {
        var current = focus.field
        for _ in 0..<12 {
            guard let parent = element(kAXParentAttribute, in: current),
                  !CFEqual(current, parent), !CFEqual(parent, focus.window) else { return false }
            if attribute(kAXRoleAttribute, in: parent) as? String == "AXWebArea" { return true }
            current = parent
        }
        return false
    }

    private func pasteMenuItem(pid: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.12)
        guard let bar = element(kAXMenuBarAttribute, in: application) else { return nil }
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(300)
        let menus = children(of: bar, limit: 16)
        var remaining: [AXUIElement] = []

        for menu in menus where clock.now < deadline {
            let title = attribute(kAXTitleAttribute, in: menu) as? String
            if ["Edit", "编辑", "編輯"].contains(title) {
                return pasteMenuItem(in: menu, pid: pid, requireCutAndCopy: false, before: deadline)
            }
            remaining.append(menu)
        }

        var result: AXUIElement?
        for menu in remaining {
            guard clock.now < deadline else { return nil }
            if let candidate = pasteMenuItem(in: menu, pid: pid, requireCutAndCopy: true, before: deadline) {
                guard result == nil else { return nil }
                result = candidate
            }
        }
        return result
    }

    private func pasteMenuItem(
        in menuBarItem: AXUIElement, pid: pid_t, requireCutAndCopy: Bool, before deadline: ContinuousClock.Instant
    ) -> AXUIElement? {
        let clock = ContinuousClock()
        guard let menu = children(of: menuBarItem, limit: 2).first(where: {
            attribute(kAXRoleAttribute, in: $0) as? String == kAXMenuRole
        }) else { return nil }

        var cut = false
        var copy = false
        var paste: AXUIElement?
        for item in children(of: menu, limit: 32) {
            guard clock.now < deadline else { return nil }
            guard let character = attribute(kAXMenuItemCmdCharAttribute, in: item) as? String,
                  let shortcut = standardEditShortcut(character,
                      modifiers: attribute(kAXMenuItemCmdModifiersAttribute, in: item) as? Int)
            else { continue }
            switch shortcut {
            case .cut: cut = true
            case .copy: copy = true
            case .paste:
                guard attribute(kAXRoleAttribute, in: item) as? String == kAXMenuItemRole else { continue }
                var owner: pid_t = 0
                guard AXUIElementGetPid(item, &owner) == .success, owner == pid, paste == nil, isLeafMenuItem(item)
                else { return nil }
                paste = item
            }
        }
        return !requireCutAndCopy || (cut && copy) ? paste : nil
    }

    private func isLeafMenuItem(_ item: AXUIElement) -> Bool {
        var count: CFIndex = 0
        let status = AXUIElementGetAttributeValueCount(item, kAXChildrenAttribute as CFString, &count)
        return (status == .success && count == 0) || status == .attributeUnsupported || status == .noValue
    }

    private func children(of element: AXUIElement, limit: Int) -> [AXUIElement] {
        var children: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, limit, &children) == .success
        else { return [] }
        return children as? [AXUIElement] ?? []
    }

    private func physicalPasteModifiersHeld() -> Bool {
        let mask: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
        return !CGEventSource.flagsState(.hidSystemState).intersection(mask).isEmpty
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
        if let editable = attribute("AXEditable", in: field) as? Bool { return editable }
        return isSettable(kAXValueAttribute, in: field) || isSettable(kAXSelectedTextAttribute, in: field)
    }

    private func isSecureField(_ field: AXUIElement) -> Bool {
        attribute(kAXSubroleAttribute, in: field) as? String == kAXSecureTextFieldSubrole
            || attribute(kAXRoleAttribute, in: field) as? String == kAXSecureTextFieldSubrole
    }

    private func fieldState(in field: AXUIElement, selection: CFRange, includeSelection: Bool) -> FieldState? {
        let info = textInfo(in: field)
        let start = max(0, selection.location - observationLength)
        let end = selection.location + selection.length
        if let count = info.count, end > count { return nil }
        let before = CFRange(location: start, length: selection.location - start)
        let after = info.count.map { CFRange(location: end, length: min(observationLength, $0 - end)) }
        let selectedText: String? = if includeSelection, selection.length > 0, selection.length <= maximumSelectionLength {
            readText(in: field, range: selection, info: info)
                ?? (attribute(kAXSelectedTextAttribute, in: field) as? String)
                    .flatMap { $0.utf16.count == selection.length ? $0 : nil }
        } else {
            nil
        }

        return FieldState(
            selection: selection,
            characterCount: info.count,
            beforeCaret: readText(in: field, range: before, info: info),
            afterCaret: after.flatMap { readText(in: field, range: $0, info: info) },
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

    private struct FieldText {
        let count: Int?
        let shortValue: NSString?
    }

    private func textInfo(in field: AXUIElement) -> FieldText {
        if let count = attribute(kAXNumberOfCharactersAttribute, in: field) as? Int, count >= 0 {
            return FieldText(count: count, shortValue: nil)
        }
        // Single-line controls can omit AXNumberOfCharacters. Only read AXValue
        // without a reported size for these controls, never for a document editor.
        let role = attribute(kAXRoleAttribute, in: field) as? String
        let value = role == kAXTextFieldRole || role == kAXComboBoxRole ? shortValue(in: field) : nil
        return FieldText(count: value?.length, shortValue: value)
    }

    private func readText(in field: AXUIElement, range: CFRange, info: FieldText) -> String? {
        if range.length == 0 { return "" }
        var range = range
        guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }
        var value: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(
            field, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &value
        ) == .success, let text = value as? String, text.utf16.count == range.length {
            return text
        }

        // Read whole values only when the size of the editable control is bounded.
        guard
            let count = info.count,
            count <= maximumSelectionLength,
            range.location <= count, range.length <= count - range.location,
            let storage = info.shortValue ?? shortValue(in: field),
            storage.length == count
        else { return nil }
        return storage.substring(with: NSRange(location: range.location, length: range.length))
    }

    private func shortValue(in field: AXUIElement) -> NSString? {
        guard let value = attribute(kAXValueAttribute, in: field) as? NSString,
              value.length <= maximumSelectionLength else { return nil }
        return value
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
        WritebackEvent.markPaste(down)
        WritebackEvent.markPaste(up)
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

private enum WritebackTransport: String {
    case selectedText, menu, processKey
}

enum WritebackEvent {
    private static let marker = Int64.random(in: 1...Int64.max)

    static func markPaste(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: marker)
    }

    static func isOwnPaste(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }
}

enum StandardEditShortcut: Equatable {
    case cut, copy, paste
}

func standardEditShortcut(_ character: String, modifiers: Int?) -> StandardEditShortcut? {
    // In AX menu attributes Command is implicit; zero means Command alone.
    guard modifiers == 0 else { return nil }
    switch character.lowercased() {
    case "x": return .cut
    case "c": return .copy
    case "v": return .paste
    default: return nil
    }
}

func prefersWebPaste(bundleIdentifier: String?, hasWebAreaAncestor: Bool) -> Bool {
    // Codex's Chromium composer can be exposed without its renderer ancestors.
    hasWebAreaAncestor || bundleIdentifier?.lowercased() == "com.openai.codex"
}

func normalizeWebLineEndings(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
}

func canUseKeyPasteAfterMenuError(_ error: AXError) -> Bool {
    error == .actionUnsupported || error == .notImplemented
}

func canUsePasteAfterSelectedTextError(_ error: AXError) -> Bool {
    // A timeout or other transport failure does not tell us whether the write happened.
    error == .attributeUnsupported || error == .notImplemented
}

func matchesInsertedSelection(
    _ selection: CFRange, replacing original: CFRange, length: Int, maySelectInsertedText: Bool
) -> Bool {
    guard length > 0, original.location >= 0, original.location <= Int.max - length else { return false }
    return (selection.location == original.location + length && selection.length == 0)
        || (maySelectInsertedText && selection.location == original.location && selection.length == length)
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
