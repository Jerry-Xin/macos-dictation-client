import AppKit
import ApplicationServices
import Carbon
import DictationContracts
import OSLog

@MainActor
public final class MacTextTargeting: StreamingTextTargeting {
    nonisolated public static let streamingThrottleInterval: TimeInterval = 0.10
    nonisolated public static let maxUnicodeUnitsPerEvent = 20
    nonisolated public static let maxTypedSuffixCharacters = 32

    private let maximumSelectionLength = 4_000
    private let observationLength = 48
    private let precedingScalarLimit = ContextSanitizer.precedingLimit
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "writeback")
    private var snapshot: Snapshot?
    private var deferredEditor: DeferredEditor?
    private var implicitRewriteTarget: ImplicitRewriteSnapshot?
    private var streamingState: StreamingSessionState?
    private var preparedApplication: NSRunningApplication?
    private var delivering = false
    private var correction: (observer: MacCorrectionObservation, focus: Focus, placeholder: String?)?

    /// Test hook allowing unit tests to inspect synthesized CGEvents without posting to the live Mac session.
    public var keyboardEventPoster: ((CGEvent) -> Void)?

    /// Test hook allowing unit tests to exercise live streaming and disturbance circuit-breaking without live AX focus.
    var simulatedStreamingFocusValid: (() -> Bool)?

    /// Original, submitted span, chronological anchor IDs, enter/send/search.
    /// Unmodified submissions are eligible for history without dictionary work.
    public var onSubmission: ((String, String, [UUID], String) -> Void)?
    public var observationSeconds: Int = 60 {
        didSet { if observationSeconds <= 0 { stopObservingCorrection() } }
    }

    var shouldObservePostInsertion: Bool { observationSeconds > 0 }

    public init() {}

    // Give lazy accessibility trees time to initialize before the first hotkey.
    // Only query application metadata here. Capture field contents on demand.
    public func prepareForegroundAccessibility() {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !Self.isCredentialApp(app.bundleIdentifier), !Self.isTerminal(app.bundleIdentifier),
              app != preparedApplication || preparedApplication?.isTerminated == true else { return }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.12)
        if isSettable("AXManualAccessibility", in: element),
           attribute("AXManualAccessibility", in: element) as? Bool != true {
            _ = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        if attribute(kAXRoleAttribute, in: element) != nil {
            preparedApplication = app
        }
    }

    public func capture(includeSelection: Bool) -> FocusAnchor? {
        // Starting another recording in this field is not a submission. Leave
        // the prior observer alive until delivery, including on silent recordings.
        var capturedFocus: Focus?
        defer {
            let focus = capturedFocus ?? snapshot?.focus ?? deferredEditor?.focus
            let sameEditor = focus.map { correction?.focus.matches($0) == true } ?? false
            if !retainsCorrectionObservationOnCapture(sameEditor: sameEditor, includeSelection: includeSelection) {
                stopObservingCorrection()
            }
        }
        snapshot = nil
        deferredEditor = nil
        guard let application = NSWorkspace.shared.frontmostApplication else { return nil }

        let appName = application.localizedName ?? application.bundleIdentifier ?? "Unknown app"
        let bundle = application.bundleIdentifier
        let secured = IsSecureEventInputEnabled() || Self.isCredentialApp(bundle)
        let anchorID = UUID()
        let trusted = AXIsProcessTrusted()
        let unidentified = FocusAnchor(
            id: anchorID,
            appName: appName,
            bundleIdentifier: bundle,
            isEditable: false,
            isProtected: secured
        )
        guard !secured, trusted else {
            logger.notice("capture skipped: permission or protected input anchor=\(anchorID.uuidString, privacy: .public)")
            return unidentified
        }
        guard application.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            logger.notice("capture skipped: own application foreground")
            return unidentified
        }
        guard !Self.isTerminal(bundle) else {
            logger.notice("capture skipped: excluded input environment")
            return unidentified
        }
        var resolvedFocus = focusedField(in: application, diagnosticID: anchorID)
        if resolvedFocus.map({ !looksLikeEditor($0.field) && !isSecureField($0.field) }) ?? true,
           requestRendererAccessibility(in: application, anchorID: anchorID) {
            resolvedFocus = focusedField(in: application, diagnosticID: anchorID)
        }
        guard let focus = resolvedFocus else {
            if includeSelection,
               let readOnly = readReadOnlySelection(in: application, focus: nil, allowMenuCopyFallback: true) {
                logger.info("capture read-only selection without focused field: anchor=\(anchorID.uuidString, privacy: .public) chars=\(readOnly.count, privacy: .public)")
                return FocusAnchor(id: anchorID, appName: appName, bundleIdentifier: bundle, isEditable: false, selectedText: readOnly)
            }
            logger.notice("capture skipped: focused field or window unavailable anchor=\(anchorID.uuidString, privacy: .public)")
            return unidentified
        }

        if isSecureField(focus.field) {
            logger.notice("capture skipped: protected field")
            return FocusAnchor(id: anchorID, appName: appName, bundleIdentifier: bundle, isEditable: false, isProtected: true)
        }
        let web = usesWebEditor(focus)
        let capability = writebackCapability(of: focus.field, web: web)
        guard capability != .denied else {
            if includeSelection,
               let readOnly = readReadOnlySelection(in: application, focus: focus, allowMenuCopyFallback: true) {
                logger.info("capture read-only selection: anchor=\(anchorID.uuidString, privacy: .public) chars=\(readOnly.count, privacy: .public)")
                return FocusAnchor(id: anchorID, appName: appName, bundleIdentifier: bundle, isEditable: false, selectedText: readOnly)
            }
            let role = attribute(kAXRoleAttribute, in: focus.field) as? String
            logger.notice("capture skipped: field is not eligible for editing anchor=\(anchorID.uuidString, privacy: .public) role=\(role ?? "unknown", privacy: .private)")
            return unidentified
        }
        capturedFocus = focus

        guard let state = fieldState(in: focus.field, web: web, includeSelection: includeSelection, diagnosticID: anchorID)
        else {
            logger.notice("capture skipped: caret could not be verified anchor=\(anchorID.uuidString, privacy: .public) web=\(web, privacy: .public)")
            if includeSelection,
               let readOnly = readReadOnlySelection(in: application, focus: focus, allowMenuCopyFallback: true) {
                logger.info("capture unverified-caret selection as read-only: anchor=\(anchorID.uuidString, privacy: .public) chars=\(readOnly.count, privacy: .public)")
                return FocusAnchor(id: anchorID, appName: appName, bundleIdentifier: bundle, isEditable: false, selectedText: readOnly)
            }
            if web, !includeSelection {
                deferredEditor = DeferredEditor(id: anchorID, focus: focus,
                                                contents: boundedEditorContents(in: focus.field, readWebChildren: true))
                return FocusAnchor(id: anchorID, appName: appName, bundleIdentifier: bundle, isEditable: true)
            }
            return unidentified
        }
        if includeSelection,
           (state.selectionText == nil || state.selectionText?.isEmpty == true),
           let externalSelection = readReadOnlySelection(
               in: application,
               focus: focus,
               excludingEditor: focus.field,
               allowMenuCopyFallback: false
           ) {
            logger.info("capture external page selection outside collapsed editor: anchor=\(anchorID.uuidString, privacy: .public) chars=\(externalSelection.count, privacy: .public)")
            return FocusAnchor(
                id: anchorID,
                appName: appName,
                bundleIdentifier: bundle,
                isEditable: false,
                selectedText: externalSelection
            )
        }
        let anchor = FocusAnchor(
            id: anchorID,
            appName: appName,
            bundleIdentifier: bundle,
            isEditable: true,
            selectedText: state.selectionText,
            precedingText: readPrecedingContext(in: focus.field, state: state)
        )
        let menuOnly = capability == .menuOnly || state.caret == .emptyEditor
        let textAtCapture = state.editorContents ?? completeCorrectionContext(state)
            ?? boundedEditorContents(in: focus.field, readWebChildren: web)
        snapshot = Snapshot(id: anchor.id, focus: focus, state: state, web: web, menuOnly: menuOnly,
                            textAtCapture: textAtCapture)
        if shouldObservePostInsertion {
            snapshot?.placeholder = attribute("AXPlaceholderValue", in: focus.field) as? String
        }
        logger.info("capture ready: anchor=\(anchor.id.uuidString, privacy: .public) web=\(web, privacy: .public) menuOnly=\(menuOnly, privacy: .public) caret=\(state.caret.kind, privacy: .public)")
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
            var target = snapshot ?? resolvedDeferredEditor(for: anchor, replaceSelection: replaceSelection),
            target.id == anchor.id
        else { return .previewRequired }

        // Do not allow another attempt from the same captured target.
        snapshot = nil
        deferredEditor = nil
        delivering = true
        defer { delivering = false }

        if replaceSelection {
            guard target.state.selection != nil,
                  let original = target.state.selectionText, !original.isEmpty else { return .previewRequired }
        } else if let selection = target.state.selection, selection.length != 0 {
            return .previewRequired
        }

        guard let focus = validatedFocus(target, includeSelection: replaceSelection) else { return .previewRequired }
        if !replaceSelection, let correction, correction.focus.matches(target.focus),
           let before = target.textAtCapture {
            target.prior = correction.observer.continuation(matching: target.web ? normalizeWebLineEndings(before) : before)
            if target.prior != nil, target.placeholder == nil { target.placeholder = correction.placeholder }
        }
        stopObservingCorrection()
        // A writable AXSelectedText may acknowledge an insertion without ever
        // delivering an edit to the application. Only use it for an explicit replacement.
        if usesSelectedTextReplacement(replacing: replaceSelection, web: target.web,
                                       hasContext: target.state.hasReadableContext),
           isSettable(kAXSelectedTextAttribute, in: focus.field) {
            guard
                let current = validatedFocus(target, includeSelection: replaceSelection),
                !Task.isCancelled
            else { return .previewRequired }
            let status = AXUIElementSetAttributeValue(current.field, kAXSelectedTextAttribute as CFString, text as CFString)
            logger.info("dispatch: selected-text status=\(status.rawValue, privacy: .public)")
            if status == .success {
                return await observeDelivery(text, target: target, transport: .selectedText,
                                             replacing: replaceSelection)
            }
            guard canUsePasteAfterSelectedTextError(status) else { return .unknown }
        }

        return await paste(text, into: target, replaceSelection: replaceSelection)
    }

    private func resolvedDeferredEditor(for anchor: FocusAnchor, replaceSelection: Bool) -> Snapshot? {
        guard !replaceSelection, let original = deferredEditor, original.id == anchor.id,
              AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier == original.focus.pid,
              let current = focusedField(in: app), original.focus.matches(current),
              !isSecureField(current.field) else { return nil }
        let capability = writebackCapability(of: current.field, web: true)
        guard capability != .denied,
              let state = fieldState(in: current.field, web: true, includeSelection: false) else { return nil }
        guard state.selection.map({ $0.length == 0 }) ?? true,
              let contents = state.editorContents ?? boundedEditorContents(in: current.field, readWebChildren: true),
              original.contents.map({ $0 == contents }) ?? contents.isEmpty else { return nil }
        logger.notice("recovered original editor anchor=\(anchor.id.uuidString, privacy: .public)")
        return Snapshot(id: anchor.id, focus: current, state: state, web: true,
                        menuOnly: capability == .menuOnly || state.caret == .emptyEditor, textAtCapture: contents)
    }

    private func paste(_ text: String, into target: Snapshot, replaceSelection: Bool) async -> DeliveryResult {
        // A renderer can accept a menu action before its editor consumes the
        // clipboard. Use the standard keyboard shortcut for a verified caret.
        let preferKeyboard = !replaceSelection && !target.menuOnly
            && CGPreflightPostEventAccess() && PasteShortcut.currentKeyCode() != nil
        let menuItem = preferKeyboard ? nil : pasteMenuItem(pid: target.focus.pid)
        if !preferKeyboard, menuItem == nil { logger.info("prepare: standard Paste menu item unavailable") }
        if target.menuOnly, menuItem == nil { return .previewRequired }
        if menuItem == nil {
            for _ in 0..<8 {
                if Task.isCancelled || !physicalPasteModifiersHeld() { break }
                await waitForDelivery(milliseconds: 25)
            }
        }

        return await withPasteboard(text, valid: {
            self.validatedFocus(target, includeSelection: replaceSelection) != nil
        }) { pasteboard, ownedCount in
            await dispatchPaste(text, into: target, replaceSelection: replaceSelection, menuItem: menuItem,
                                pasteboard: pasteboard, ownedCount: ownedCount)
        }
    }

    private func focusedOrOnlyWindow(in application: AXUIElement) -> AXUIElement? {
        if let window = element(kAXFocusedWindowAttribute, in: application) { return window }
        guard let windows = attribute(kAXWindowsAttribute, in: application) as? [AXUIElement],
              windows.count == 1 else { return nil }
        return windows[0]
    }

    private func withPasteboard(
        _ text: String, valid: () -> Bool, action: @MainActor (NSPasteboard, Int) async -> DeliveryResult
    ) async -> DeliveryResult {
        let pasteboard = NSPasteboard.general
        guard !text.isEmpty else { return .previewRequired }
        MacClipboardPauseGate.shared.beginPause()
        defer { MacClipboardPauseGate.shared.endPause(currentChangeCount: pasteboard.changeCount) }
        let saved: ClipboardSnapshot
        do {
            saved = try await stableClipboard(valid: valid) {
                try ClipboardSnapshot.capture(pasteboard)
            }
        } catch {
            let reason = (error as? ClipboardIssue)?.rawValue ?? "cancelled"
            logger.notice("prepare skipped: clipboard reason=\(reason, privacy: .public)")
            return .previewRequired
        }
        let pending = NSPasteboardItem()
        // Mark temporary writeback pasteboard entries as TransientType so clipboard managers and our own watcher ignore them (`P1-1`).
        _ = pending.setData(Data(), forType: SystemMacPasteboardAdapter.transientType)
        guard pending.setString(text, forType: .string), !Task.isCancelled,
              pasteboard.changeCount == saved.changeCount else { return .previewRequired }
        let cleared = pasteboard.clearContents()
        guard pasteboard.changeCount == cleared else { return .previewRequired }
        guard pasteboard.writeObjects([pending]) else {
            saved.restore(on: pasteboard, ifUnchanged: cleared)
            return .previewRequired
        }

        let ownedCount = pasteboard.changeCount
        defer { saved.restore(on: pasteboard, ifUnchanged: ownedCount) }
        return await action(pasteboard, ownedCount)
    }

    private func dispatchPaste(
        _ text: String, into target: Snapshot, replaceSelection: Bool, menuItem: AXUIElement?,
        pasteboard: NSPasteboard, ownedCount: Int
    ) async -> DeliveryResult {
        if let menuItem, attribute(kAXEnabledAttribute, in: menuItem) as? Bool == true {
            guard canDispatchPaste(to: target, replaceSelection: replaceSelection, clipboard: pasteboard,
                                   ownedCount: ownedCount) else { return .previewRequired }
            let status = AXUIElementPerformAction(menuItem, kAXPressAction as CFString)
            logger.info("dispatch: menu status=\(status.rawValue, privacy: .public)")
            // A timed-out IPC call can still run in the target. Keep the clipboard
            // through the observation window and never post a second command.
            if status == .success || status == .cannotComplete {
                return await observeDelivery(text, target: target, transport: .menu,
                                             replacing: replaceSelection,
                                             unverifiedResult: status == .success ? .pasteRequested : .unknown)
            }
            guard canUseKeyPasteAfterMenuError(status) else { return .unknown }
        }

        if target.menuOnly {
            logger.notice("dispatch skipped: enabled Paste menu action required for this field")
            return .previewRequired
        }
        guard
            CGPreflightPostEventAccess(),
            !physicalPasteModifiersHeld(),
            let keyCode = PasteShortcut.currentKeyCode(),
            let events = makePasteEvents(keyCode: keyCode)
        else {
            logger.notice("dispatch skipped: key injection unavailable")
            return .previewRequired
        }
        guard canDispatchPaste(to: target, replaceSelection: replaceSelection, clipboard: pasteboard,
                               ownedCount: ownedCount) else { return .previewRequired }

        if !replaceSelection || target.web {
            events.down.post(tap: .cgSessionEventTap)
            events.up.post(tap: .cgSessionEventTap)
            logger.notice("dispatch: foreground keyboard paste anchor=\(target.id.uuidString, privacy: .public)")
        } else {
            events.down.postToPid(target.focus.pid)
            events.up.postToPid(target.focus.pid)
            logger.info("dispatch: processKey")
        }
        return await observeDelivery(text, target: target, transport: .processKey,
                                     replacing: replaceSelection)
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

    private func observeDelivery(
        _ text: String, target: Snapshot, transport: WritebackTransport, replacing: Bool,
        unverifiedResult: DeliveryResult = .unknown
    ) async -> DeliveryResult {
        // A browser may consume the clipboard on a later run-loop turn. Keep it until
        // confirmed or until the bounded observation window ends, even if canceled.
        let intervals = transport == .selectedText ? [0, 120] : [120, 200, 350, 550, 700]
        var receipt = InsertionReceipt.unavailable
        for interval in intervals {
            if interval > 0 { await waitForDelivery(milliseconds: interval) }
            let previous = receipt
            receipt = insertionReceipt(text, into: target, maySelectInsertedText: transport == .selectedText)
            if receipt.confirmsInsertion { break }
            // A user may already be editing or sending. Don't hold the clipboard
            // for two seconds when the same editor has changed on both reads.
            if !replacing, previous == .changed, receipt == .changed { break }
        }
        let result = receipt.deliveryResult(replacing: replacing, fallback: unverifiedResult)
        logger.notice("confirm: \(transport.rawValue, privacy: .public) receipt=\(receipt.rawValue, privacy: .public) result=\(String(describing: result), privacy: .public) anchor=\(target.id.uuidString, privacy: .public)")
        if !replacing, !Task.isCancelled, result == .inserted || result == .pasteRequested {
            armCorrectionObservation(for: text, in: target, awaitingPasteReadback: result == .pasteRequested)
        }
        return result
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
        if deferredEditor?.id == anchor.id { deferredEditor = nil }
        if implicitRewriteTarget?.anchor.id == anchor.id { implicitRewriteTarget = nil }
        if streamingState?.anchor.id == anchor.id { teardownStreamingState() }
    }

    public func stopObservingCorrection() {
        let observer = correction?.observer
        correction = nil
        observer?.stop()
    }

    // MARK: - P0-2 Preceding Context (<= 0.3 s, focused element only)

    private func readPrecedingContext(in field: AXUIElement, state: FieldState) -> String? {
        AXUIElementSetMessagingTimeout(field, 0.25)
        if state.caret == .emptyEditor {
            return ""
        }
        if let selection = state.selection {
            if selection.location == 0 {
                return ""
            }
            let maxUTF16 = min(selection.location, precedingScalarLimit * 2)
            let range = CFRange(location: selection.location - maxUTF16, length: maxUTF16)
            if let slice = readText(in: field, range: range, info: textInfo(in: field)) {
                return ContextSanitizer.lastScalars(slice, precedingScalarLimit)
            }
            if let storage = shortValue(in: field), range.location + range.length <= storage.length {
                let slice = storage.substring(with: NSRange(location: range.location, length: range.length))
                return ContextSanitizer.lastScalars(slice, precedingScalarLimit)
            }
            return nil
        }
        if let contents = state.editorContents {
            return contents.isEmpty ? "" : ContextSanitizer.lastScalars(contents, precedingScalarLimit)
        }
        return nil
    }

    // MARK: - P1-2 60 s No-Selection Implicit Voice Rewrite

    public func captureImplicitRewriteSelection() -> (anchor: FocusAnchor, text: String)? {
        implicitRewriteTarget = nil
        guard AXIsProcessTrusted(),
              !IsSecureEventInputEnabled(),
              let correction,
              let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier == correction.focus.pid,
              !Self.isCredentialApp(application.bundleIdentifier),
              !Self.isTerminal(application.bundleIdentifier),
              let current = focusedField(in: application),
              correction.focus.matches(current),
              !isSecureField(current.field) else {
            return nil
        }
        let web = usesWebEditor(current)
        let capability = writebackCapability(of: current.field, web: web)
        guard capability != .denied,
              let active = correction.observer.activeImplicitSelection() else {
            return nil
        }
        let appName = application.localizedName ?? application.bundleIdentifier ?? "Unknown app"
        let anchor = FocusAnchor(
            id: UUID(),
            appName: appName,
            bundleIdentifier: application.bundleIdentifier,
            isEditable: true,
            isProtected: false,
            selectedText: active.currentText
        )
        implicitRewriteTarget = ImplicitRewriteSnapshot(
            anchor: anchor,
            focus: current,
            web: web,
            menuOnly: capability == .menuOnly,
            span: active.span,
            expectedText: active.currentText
        )
        return (anchor, active.currentText)
    }

    public func deliverImplicitRewrite(_ text: String, to anchor: FocusAnchor) async -> DeliveryResult {
        guard !delivering,
              !Task.isCancelled,
              !text.isEmpty,
              let implicit = implicitRewriteTarget,
              implicit.anchor.id == anchor.id else {
            return .previewRequired
        }
        implicitRewriteTarget = nil
        delivering = true
        defer { delivering = false }

        guard AXIsProcessTrusted(),
              !IsSecureEventInputEnabled(),
              let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier == implicit.focus.pid,
              let current = focusedField(in: application),
              implicit.focus.matches(current),
              !isSecureField(current.field),
              let rawContents = boundedEditorContents(in: current.field, readWebChildren: implicit.web) else {
            return .previewRequired
        }
        let normalizedContents = implicit.web ? normalizeWebLineEndings(rawContents) : rawContents
        guard implicit.span.editedText(in: normalizedContents) == implicit.expectedText else {
            logger.notice("implicit rewrite aborted: dictated span changed since capture")
            return .previewRequired
        }
        guard !implicit.web, isSettable(kAXSelectedTextRangeAttribute, in: current.field) else {
            return .previewRequired
        }

        let startOffset = implicit.span.utf16PrefixCount
        let replaceLength = implicit.expectedText.utf16.count
        guard startOffset >= 0,
              replaceLength > 0,
              rawContents.utf16.count >= startOffset + replaceLength else {
            return .previewRequired
        }
        var targetRange = CFRange(location: startOffset, length: replaceLength)
        guard let rangeVal = AXValueCreate(.cfRange, &targetRange),
              AXUIElementSetAttributeValue(current.field, kAXSelectedTextRangeAttribute as CFString, rangeVal) == .success,
              let verifiedRange = selectionRange(in: current.field),
              verifiedRange.location == startOffset,
              verifiedRange.length == replaceLength,
              let state = fieldState(in: current.field, web: false, includeSelection: true),
              state.selectionText == implicit.expectedText else {
            return .previewRequired
        }

        stopObservingCorrection()
        let snap = Snapshot(
            id: anchor.id,
            focus: current,
            state: state,
            web: false,
            menuOnly: implicit.menuOnly,
            textAtCapture: rawContents
        )
        let delivery: DeliveryResult
        if isSettable(kAXSelectedTextAttribute, in: current.field) {
            let status = AXUIElementSetAttributeValue(current.field, kAXSelectedTextAttribute as CFString, text as CFString)
            if status == .success {
                delivery = await observeDelivery(text, target: snap, transport: .selectedText, replacing: true)
            } else if canUsePasteAfterSelectedTextError(status) {
                delivery = await paste(text, into: snap, replaceSelection: true)
            } else {
                delivery = .unknown
            }
        } else {
            delivery = await paste(text, into: snap, replaceSelection: true)
        }
        if delivery == .inserted || delivery == .pasteRequested {
            // Re-arm observation for the rewritten span so further follow-ups remain possible.
            let emptySelection = FieldState(
                caret: .offsets(location: startOffset, length: 0),
                characterCount: rawContents.utf16.count - replaceLength,
                beforeCaret: state.beforeCaret,
                afterCaret: state.afterCaret,
                selectionText: nil,
                editorContents: nil
            )
            var baseUTF16 = Array(rawContents.utf16)
            baseUTF16.removeSubrange(startOffset..<(startOffset + replaceLength))
            let strippedBefore = String(decoding: baseUTF16, as: UTF16.self)
            let postSnap = Snapshot(
                id: anchor.id,
                focus: current,
                state: emptySelection,
                web: false,
                menuOnly: implicit.menuOnly,
                textAtCapture: strippedBefore
            )
            armCorrectionObservation(for: text, in: postSnap, awaitingPasteReadback: delivery == .pasteRequested)
        }
        return delivery
    }

    // MARK: - P0-1 Direct-to-Cursor StreamingTextTargeting

    public func beginStreaming(at anchor: FocusAnchor) -> Bool {
        guard !delivering,
              streamingState == nil,
              anchor.isEditable,
              !anchor.isProtected else {
            return false
        }
        if let simulated = simulatedStreamingFocusValid {
            guard simulated() else { return false }
            let dummyElement = AXUIElementCreateSystemWide()
            let dummyFocus = Focus(pid: ProcessInfo.processInfo.processIdentifier, field: dummyElement, window: dummyElement)
            let dummyState = FieldState(
                caret: .offsets(location: 0, length: 0),
                characterCount: 0,
                beforeCaret: "",
                afterCaret: "",
                selectionText: nil,
                editorContents: ""
            )
            let snap = Snapshot(id: anchor.id, focus: dummyFocus, state: dummyState, web: false, menuOnly: false, textAtCapture: "")
            let state = StreamingSessionState(anchor: anchor, target: snap, simulated: true)
            streamingState = state
            return true
        }
        guard deferredEditor == nil,
              var target = snapshot,
              target.id == anchor.id,
              !target.menuOnly,
              target.state.selection.map({ $0.length == 0 }) ?? true,
              keyboardEventPoster != nil || CGPreflightPostEventAccess(),
              validatedFocus(target, includeSelection: false) != nil else {
            return false
        }
        if let correction, correction.focus.matches(target.focus), let before = target.textAtCapture {
            target.prior = correction.observer.continuation(matching: target.web ? normalizeWebLineEndings(before) : before)
            if target.prior != nil, target.placeholder == nil { target.placeholder = correction.placeholder }
        }
        stopObservingCorrection()
        snapshot = nil
        let state = StreamingSessionState(anchor: anchor, target: target)
        armStreamingDisturbanceMonitors(state)
        streamingState = state
        return true
    }

    public func updateStreaming(_ text: StreamingTranscript) {
        guard let state = streamingState, !state.disturbed, !state.finishing else { return }
        state.latestTranscript = text
        guard state.flushTask == nil else { return }
        scheduleOrRunStreamingFlush(state)
    }

    private func scheduleOrRunStreamingFlush(_ state: StreamingSessionState) {
        guard streamingState === state,
              !state.disturbed,
              !state.finishing,
              state.flushTask == nil,
              state.latestTranscript != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - state.lastFlushAt
        if elapsed >= Self.streamingThrottleInterval {
            state.throttleTimer?.invalidate()
            state.throttleTimer = nil
            flushStreamingTick()
        } else if state.throttleTimer == nil {
            let remaining = max(0.01, Self.streamingThrottleInterval - elapsed)
            let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.streamingState?.throttleTimer = nil
                    self?.flushStreamingTick()
                }
            }
            timer.tolerance = 0.01
            RunLoop.main.add(timer, forMode: .common)
            state.throttleTimer = timer
        }
    }

    public func finishStreaming(_ final: String) async -> DeliveryResult {
        guard let state = streamingState, !state.finishing else { return .previewRequired }
        state.finishing = true
        state.throttleTimer?.invalidate()
        state.throttleTimer = nil
        if let inFlight = state.flushTask {
            await inFlight.value
            if !state.simulated && keyboardEventPoster == nil {
                await waitForDelivery(milliseconds: 2)
            }
        }
        teardownStreamingMonitors(state)
        if streamingState === state {
            streamingState = nil
        }
        guard !Task.isCancelled else { return .previewRequired }

        if final.isEmpty {
            if !state.disturbed, isStreamingFocusValid(state) {
                let undo = state.plan.removeAll()
                if undo.deleteCount > 0 {
                    let events = Self.makeStreamingEvents(deleteCount: undo.deleteCount, insert: "", allowNewlines: false)
                    await postPacedStreamingEvents(events, simulated: state.simulated)
                }
            }
            return .inserted
        }

        guard !state.disturbed, isStreamingFocusValid(state) else {
            logger.notice("streaming finish routed to preview: disturbed=\(state.disturbed, privacy: .public)")
            return .previewRequired
        }

        let previouslyWritten = state.plan.written
        let edit = state.plan.finish(final)
        if edit.isEmpty {
            if !state.simulated {
                armCorrectionObservation(for: final, in: state.target, awaitingPasteReadback: true)
            }
            return .inserted
        }

        delivering = true
        defer { delivering = false }

        // Always finish on the unified CGEvent keyboard pipeline used during live streaming:
        // controlled DOM / Electron / RichText editors can acknowledge AXSelectedText mutations
        // synchronously at delay=0 and then discard or revert them on their next render tick (<105 ms),
        // losing polished characters. Single-line edits stay strictly in paced FIFO Unicode CGEvents
        // (never touching NSPasteboard); multi-line edits drain Backspaces first and paste via Cmd+V.
        guard !state.disturbed,
              isStreamingFocusValid(state),
              state.simulated || keyboardEventPoster != nil || CGPreflightPostEventAccess() else {
            return .previewRequired
        }

        let requiresPaste = !state.simulated && keyboardEventPoster == nil && edit.insert.contains(where: \.isNewline)

        if edit.deleteCount > 0 {
            let deleteEvents = Self.makeStreamingEvents(deleteCount: edit.deleteCount, insert: "", allowNewlines: false)
            await postPacedStreamingEvents(deleteEvents, simulated: state.simulated)
        }

        if !edit.insert.isEmpty {
            if requiresPaste {
                if edit.deleteCount > 0 {
                    await waitForBackspaceDrain(
                        deleteCount: edit.deleteCount,
                        previouslyWritten: previouslyWritten,
                        in: state.target
                    )
                }
                let pasteOutcome = await pasteStreamingSuffix(edit.insert, final: final, into: state.target)
                if pasteOutcome == .inserted || pasteOutcome == .pasteRequested {
                    armCorrectionObservation(for: final, in: state.target, awaitingPasteReadback: true)
                }
                return pasteOutcome
            } else {
                if edit.deleteCount > 0 && !state.simulated && keyboardEventPoster == nil {
                    await waitForDelivery(milliseconds: 2)
                }
                let insertEvents = Self.makeStreamingEvents(
                    deleteCount: 0,
                    insert: edit.insert,
                    allowNewlines: state.simulated
                )
                await postPacedStreamingEvents(insertEvents, simulated: state.simulated)
            }
        }

        if !state.simulated {
            armCorrectionObservation(for: final, in: state.target, awaitingPasteReadback: true)
        }
        return .inserted
    }

    public func abortStreaming(removingText: Bool) async {
        guard let state = streamingState, !state.finishing else { return }
        state.finishing = true
        state.throttleTimer?.invalidate()
        state.throttleTimer = nil
        if let inFlight = state.flushTask {
            await inFlight.value
            if !state.simulated && keyboardEventPoster == nil {
                await waitForDelivery(milliseconds: 2)
            }
        }
        teardownStreamingMonitors(state)
        if streamingState === state {
            streamingState = nil
        }
        if removingText, !state.disturbed, isStreamingFocusValid(state) {
            let undo = state.plan.removeAll()
            if undo.deleteCount > 0 {
                let events = Self.makeStreamingEvents(deleteCount: undo.deleteCount, insert: "", allowNewlines: false)
                await postPacedStreamingEvents(events, simulated: state.simulated)
            }
        }
    }

    public func retractStreamingForBatchFallback() async -> Bool {
        guard let state = streamingState, !state.finishing else { return false }
        state.finishing = true
        state.throttleTimer?.invalidate()
        state.throttleTimer = nil
        if let inFlight = state.flushTask {
            await inFlight.value
            if !state.simulated && keyboardEventPoster == nil {
                await waitForDelivery(milliseconds: 2)
            }
        }
        teardownStreamingMonitors(state)
        if streamingState === state {
            streamingState = nil
        }
        guard !state.disturbed, isStreamingFocusValid(state) else { return false }
        let undo = state.plan.removeAll()
        if undo.deleteCount > 0 {
            let events = Self.makeStreamingEvents(deleteCount: undo.deleteCount, insert: "", allowNewlines: false)
            await postPacedStreamingEvents(events, simulated: state.simulated)
        }
        if !state.simulated {
            snapshot = state.target
        }
        return true
    }

    func simulateStreamingDisturbance(reason: String = "test") {
        noteStreamingDisturbance(reason: reason)
    }

    private func teardownStreamingState() {
        if let state = streamingState {
            state.finishing = true
            state.flushTask?.cancel()
            state.flushTask = nil
            teardownStreamingMonitors(state)
            streamingState = nil
        }
    }

    private func teardownStreamingMonitors(_ state: StreamingSessionState) {
        state.throttleTimer?.invalidate()
        state.throttleTimer = nil
        if let monitor = state.eventMonitor {
            NSEvent.removeMonitor(monitor)
            state.eventMonitor = nil
        }
        if let local = state.localMonitor {
            NSEvent.removeMonitor(local)
            state.localMonitor = nil
        }
    }

    private func armStreamingDisturbanceMonitors(_ state: StreamingSessionState) {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        state.eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let isOwn = event.cgEvent.map { WritebackEvent.isOwn($0) } ?? false
            let type = event.type
            let keyCode = type == .keyDown ? event.keyCode : 0
            MainActor.assumeIsolated {
                self?.handleStreamingMonitorEvent(type: type, keyCode: keyCode, isOwn: isOwn)
            }
        }
        state.localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.noteStreamingDisturbance(reason: "local_mouse_down")
            }
            return event
        }
    }

    private func handleStreamingMonitorEvent(type: NSEvent.EventType, keyCode: UInt16, isOwn: Bool) {
        guard streamingState != nil, !isOwn else { return }
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            noteStreamingDisturbance(reason: "mouse_down")
        case .keyDown:
            noteStreamingDisturbance(reason: "user_key_\(keyCode)")
        default:
            break
        }
    }

    private func noteStreamingDisturbance(reason: String) {
        guard let state = streamingState, !state.disturbed else { return }
        state.disturbed = true
        state.throttleTimer?.invalidate()
        state.throttleTimer = nil
        logger.notice("streaming circuit breaker tripped reason=\(reason, privacy: .public) anchor=\(state.anchor.id.uuidString, privacy: .public)")
    }

    private func flushStreamingTick() {
        guard let state = streamingState,
              !state.disturbed,
              !state.finishing,
              state.flushTask == nil,
              let latest = state.latestTranscript else { return }
        guard isStreamingFocusValid(state) else {
            noteStreamingDisturbance(reason: "focus_invalid")
            return
        }
        guard let edit = state.plan.update(latest.text) else { return }
        let events = Self.makeStreamingEvents(deleteCount: edit.deleteCount, insert: edit.insert, allowNewlines: false)
        if state.simulated || keyboardEventPoster != nil || events.count <= 2 {
            postStreamingEvents(events)
            state.lastFlushAt = ProcessInfo.processInfo.systemUptime
        } else {
            let consumedText = latest.text
            state.flushTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.postPacedStreamingEvents(events, simulated: state.simulated) {
                    state.disturbed || Task.isCancelled
                }
                state.flushTask = nil
                state.lastFlushAt = ProcessInfo.processInfo.systemUptime
                if self.streamingState === state,
                   !state.disturbed,
                   !state.finishing,
                   let newest = state.latestTranscript,
                   newest.text != consumedText {
                    self.scheduleOrRunStreamingFlush(state)
                }
            }
        }
    }

    private func isStreamingFocusValid(_ state: StreamingSessionState) -> Bool {
        if state.simulated {
            return simulatedStreamingFocusValid?() ?? true
        }
        return currentStreamingFocus(state.target) != nil
    }

    private func currentStreamingFocus(_ target: Snapshot) -> Focus? {
        guard AXIsProcessTrusted(),
              !IsSecureEventInputEnabled(),
              let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier == target.focus.pid,
              let current = focusedField(in: application),
              target.focus.matches(current),
              !isSecureField(current.field) else {
            return nil
        }
        let capability = writebackCapability(of: current.field, web: target.web)
        guard capability != .denied, capability != .menuOnly else {
            return nil
        }
        return current
    }

    private func waitForBackspaceDrain(
        deleteCount: Int,
        previouslyWritten: String,
        in target: Snapshot
    ) async {
        guard deleteCount > 0 else { return }
        let remainingPrefix = String(previouslyWritten.dropLast(min(deleteCount, previouslyWritten.count)))
        let expectedCaretUTF16: Int? = {
            guard let initial = target.state.selection, initial.length == 0 else { return nil }
            return initial.location + remainingPrefix.utf16.count
        }()
        // Allow enough time for Electron / Chromium / IM editors to drain queued Backspace events
        // before Cmd+V enters the input queue.
        let budgetMS = max(90, min(650, 45 + deleteCount * 5))
        let stepMS = 25
        var elapsed = 0
        var consecutiveStableCaret = 0
        var lastCaretLocation: Int?

        while elapsed < budgetMS, !Task.isCancelled {
            await waitForDelivery(milliseconds: stepMS)
            elapsed += stepMS
            guard let current = currentStreamingFocus(target) else { return }
            if let expectedCaretUTF16,
               let caret = selectionRange(in: current.field),
               caret.length == 0 {
                if caret.location == expectedCaretUTF16 {
                    // One additional settle tick ensures the target app's JS/UI state caught up.
                    await waitForDelivery(milliseconds: 20)
                    return
                }
                if lastCaretLocation == caret.location {
                    consecutiveStableCaret += 1
                    if consecutiveStableCaret >= 3 && elapsed >= 100 {
                        return
                    }
                } else {
                    consecutiveStableCaret = 0
                    lastCaretLocation = caret.location
                }
            }
        }
    }

    private func awaitStreamingPasteReadback(
        suffix: String,
        final: String,
        into target: Snapshot
    ) async {
        // Keep `suffix` on NSPasteboard until AX read-back confirms insertion or the full
        // browser/Electron grace window (~900 ms) finishes, preventing Cmd+V from ever
        // reading a prematurely restored old clipboard.
        let normalizedSuffix = target.web ? normalizeWebLineEndings(suffix) : suffix
        for delay in [120, 180, 260, 340] {
            await waitForDelivery(milliseconds: delay)
            if Task.isCancelled { continue }
            guard let current = currentStreamingFocus(target) else { return }
            if let contents = boundedEditorContents(in: current.field, readWebChildren: target.web) {
                let normalizedContents = target.web ? normalizeWebLineEndings(contents) : contents
                if let before = target.textAtCapture,
                   editorReceipt(final, before: before, after: contents, range: target.state.selection).confirmsInsertion {
                    return
                }
                if !normalizedSuffix.isEmpty, normalizedContents.contains(normalizedSuffix) {
                    return
                }
            }
        }
    }

    private func pasteStreamingSuffix(_ suffix: String, final: String, into target: Snapshot) async -> DeliveryResult {
        let preferKeyboard = !target.menuOnly && CGPreflightPostEventAccess() && PasteShortcut.currentKeyCode() != nil
        let menuItem = preferKeyboard ? nil : pasteMenuItem(pid: target.focus.pid)
        if menuItem == nil {
            for _ in 0..<8 {
                if Task.isCancelled || !physicalPasteModifiersHeld() { break }
                await waitForDelivery(milliseconds: 25)
            }
        }
        return await withPasteboard(suffix, valid: {
            self.currentStreamingFocus(target) != nil
        }) { pasteboard, ownedCount in
            guard self.currentStreamingFocus(target) != nil,
                  !Task.isCancelled,
                  pasteboard.changeCount == ownedCount,
                  !IsSecureEventInputEnabled(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == target.focus.pid else {
                return .previewRequired
            }
            if let menuItem, self.attribute(kAXEnabledAttribute, in: menuItem) as? Bool == true {
                let status = AXUIElementPerformAction(menuItem, kAXPressAction as CFString)
                if status == .success || status == .cannotComplete {
                    await self.awaitStreamingPasteReadback(suffix: suffix, final: final, into: target)
                    return status == .success ? .inserted : .unknown
                }
                guard canUseKeyPasteAfterMenuError(status) else { return .unknown }
            }
            guard CGPreflightPostEventAccess(),
                  !self.physicalPasteModifiersHeld(),
                  let keyCode = PasteShortcut.currentKeyCode(),
                  let events = self.makePasteEvents(keyCode: keyCode) else {
                return .previewRequired
            }
            events.down.post(tap: .cgSessionEventTap)
            events.up.post(tap: .cgSessionEventTap)
            await self.awaitStreamingPasteReadback(suffix: suffix, final: final, into: target)
            return .inserted
        }
    }

    /// Posts CGEvent key pairs (`keyDown` + `keyUp`) with ~2 ms pacing during real HID injection
    /// (matching Sprint 0's 1.5 ms per-key-pair pacing across AppKit, WebKit, and Electron editors)
    /// so neither Backspace bursts nor chunked Unicode typing events are dropped or coalesced.
    private func postPacedStreamingEvents(
        _ events: [CGEvent],
        simulated: Bool,
        abortWhen: (() -> Bool)? = nil
    ) async {
        if simulated || keyboardEventPoster != nil || events.count <= 2 {
            postStreamingEvents(events)
            return
        }
        let batchSize = 2 // 1 keyDown/keyUp pair per slice
        var index = 0
        while index < events.count {
            if abortWhen?() == true { return }
            let end = min(index + batchSize, events.count)
            for i in index..<end {
                events[i].post(tap: .cgSessionEventTap)
            }
            index = end
            if index < events.count {
                await waitForDelivery(milliseconds: 2)
            }
        }
    }

    private func postStreamingEvents(_ events: [CGEvent]) {
        for event in events {
            if let keyboardEventPoster {
                keyboardEventPoster(event)
            } else {
                event.post(tap: .cgSessionEventTap)
            }
        }
    }

    /// Synthesizes `.privateState` Unicode typing and Backspace CGEvents with cleared flags (`event.flags = []`),
    /// self-event marker, `<= 20` UTF-16 code units per event without splitting surrogate pairs, and newline stripping.
    public static func makeStreamingEvents(
        deleteCount: Int,
        insert: String,
        allowNewlines: Bool = false
    ) -> [CGEvent] {
        guard let source = CGEventSource(stateID: .privateState) else { return [] }
        var events: [CGEvent] = []
        if deleteCount > 0 {
            events.reserveCapacity(deleteCount * 2 + 4)
            for _ in 0..<deleteCount {
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Delete), keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Delete), keyDown: false) else {
                    continue
                }
                down.flags = []
                up.flags = []
                WritebackEvent.markOwn(down)
                WritebackEvent.markOwn(up)
                events.append(down)
                events.append(up)
            }
        }

        let visible: String
        if allowNewlines {
            visible = insert
        } else if let newline = insert.firstIndex(where: \.isNewline) {
            visible = String(insert[..<newline])
        } else {
            visible = insert
        }
        guard !visible.isEmpty else { return events }

        let chunks = utf16Chunks(of: visible, maxUnits: maxUnicodeUnitsPerEvent)
        for var chunk in chunks where !chunk.isEmpty {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                continue
            }
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            WritebackEvent.markOwn(down)
            WritebackEvent.markOwn(up)
            events.append(down)
            events.append(up)
        }
        return events
    }

    static func utf16Chunks(of text: String, maxUnits: Int = maxUnicodeUnitsPerEvent) -> [[UniChar]] {
        let limit = max(2, maxUnits)
        var result: [[UniChar]] = []
        var current: [UniChar] = []
        current.reserveCapacity(limit)

        func flush() {
            if !current.isEmpty {
                result.append(current)
                current = []
                current.reserveCapacity(limit)
            }
        }

        for character in text {
            let units = Array(String(character).utf16)
            if units.count <= limit {
                if current.count + units.count > limit {
                    flush()
                }
                current.append(contentsOf: units)
            } else {
                // Mega-grapheme cluster (> 20 UTF-16 units): split strictly on Unicode.Scalar boundaries so no surrogate pair is ever split.
                for scalar in character.unicodeScalars {
                    let scalarUnits = Array(String(scalar).utf16)
                    if current.count + scalarUnits.count > limit {
                        flush()
                    }
                    current.append(contentsOf: scalarUnits)
                }
            }
        }
        flush()
        return result
    }

    private func armCorrectionObservation(for text: String, in target: Snapshot, awaitingPasteReadback: Bool = false) {
        guard shouldObservePostInsertion else { return }
        let inserted = target.web ? normalizeWebLineEndings(text) : text
        let insertionSpan: DictatedCorrectionSpan?
        var needsReadback = awaitingPasteReadback
        if awaitingPasteReadback, let before = target.textAtCapture,
           let baseline = correctionDraft(at: target).text,
           let observed = newlyVisibleSpan(inserted, before: before, after: baseline) {
            insertionSpan = observed
            needsReadback = false
        } else if awaitingPasteReadback {
            insertionSpan = expectedCorrectionSpan(inserting: inserted, in: target)
        } else if let baseline = correctionDraft(at: target).text {
            // Learn edits relative to the editor's actual paragraph representation.
            if let expected = expectedCorrectionSpan(inserting: inserted, in: target),
               let actual = expected.editedText(in: baseline), equivalentPasteText(inserted, actual) {
                insertionSpan = expected.withInsertedText(actual)
            } else if let offset = correctionOffset(of: inserted, in: baseline, target: target) {
                insertionSpan = DictatedCorrectionSpan(insertedText: inserted, in: baseline, at: offset)
            } else {
                insertionSpan = nil
            }
        } else {
            insertionSpan = nil
        }
        guard let insertion = insertionSpan else {
            logger.notice("correction baseline unavailable anchor=\(target.id.uuidString, privacy: .public) acknowledged_paste=\(awaitingPasteReadback, privacy: .public)")
            return
        }
        let before = target.textAtCapture.map { target.web ? normalizeWebLineEndings($0) : $0 }
        let group = ObservedDictation(insertion: insertion, id: target.id, prior: target.prior, before: before)
        if target.prior != nil {
            logger.notice("correction continuation anchor=\(target.id.uuidString, privacy: .public) segments=\(group.anchorIDs.count, privacy: .public)")
        }
        // Only the observer follows an AX replacement. Never retarget a write.
        var observed = target
        let identity = editorIdentity(target.focus.field)
        let observer = MacCorrectionObservation(
            group: group, observationSeconds: observationSeconds,
            delayedInsertion: needsReadback ? insertion.observationBounds() : nil,
            canRead: {
                AXIsProcessTrusted()
                    && NSRunningApplication(processIdentifier: target.focus.pid)?.isTerminated == false
            },
            readDraft: { [weak self] button in
                guard let self else { return CorrectionEditorRead(failure: .ownerUnavailable) }
                let read = correctionDraft(at: observed, allowingFocusOn: button)
                guard read.status == CorrectionEditorRead.Failure.differentField.rawValue,
                      let identity, let app = NSWorkspace.shared.frontmostApplication,
                      app.processIdentifier == target.focus.pid,
                      let current = focusedField(in: app), CFEqual(current.window, target.focus.window),
                      current.pid == target.focus.pid, !isSecureField(current.field),
                      let replacement = editorIdentity(current.field),
                      identity.matches(replacement) else { return read }
                // Never follow another live editor, even if it has the same label.
                var oldRole: CFTypeRef?
                guard AXUIElementCopyAttributeValue(observed.focus.field, kAXRoleAttribute as CFString, &oldRole) == .invalidUIElement
                else { return CorrectionEditorRead(failure: .temporaryFocus) }
                var candidate = observed
                candidate.focus = current
                let updated = correctionDraft(at: candidate)
                guard let contents = updated.text,
                      correction?.observer.acceptsRebuiltDraft(contents) == true else { return read }
                observed = candidate
                correction?.focus = current
                logger.notice("correction rebound verified anchor=\(target.id.uuidString, privacy: .public)")
                return updated
            },
            readSubmittedDraft: { [weak self] in
                self?.correctionDraft(at: observed, afterSubmission: true) ?? CorrectionEditorRead(failure: .ownerUnavailable)
            },
            submitButtonAtPoint: { [weak self] in self?.correctionSubmitButton(at: $0, in: observed) },
            keyboardSearch: target.web && attribute(kAXSubroleAttribute, in: target.focus.field) as? String == "AXSearchField",
            readPageState: { [weak self] in self?.correctionPageState(in: observed, includeURL: $0) ?? (false, nil) },
            onSubmission: { [weak self] in self?.onSubmission?($0, $1, $2, $3) },
            onEnd: { [weak self] observer in
                if self?.correction?.observer === observer { self?.correction = nil }
            }
        )
        if observer.start() {
            correction = (observer, target.focus, target.placeholder)
        }
    }

    private func expectedCorrectionSpan(inserting text: String, in target: Snapshot) -> DictatedCorrectionSpan? {
        guard let before = target.textAtCapture ?? completeCorrectionContext(target.state) else { return nil }
        if before.isEmpty, target.state.selection == nil {
            return DictatedCorrectionSpan(inserting: text, into: before, at: 0)
        }
        guard let range = target.state.selection, range.length == 0, range.location <= before.utf16.count else {
            return nil
        }
        // An empty serializer is insufficient if the pre-paste AX count was nonzero.
        if let count = target.state.characterCount, count != before.utf16.count { return nil }
        let prefix = String(decoding: before.utf16.prefix(range.location), as: UTF16.self)
        return DictatedCorrectionSpan(inserting: text, into: normalizeWebLineEndings(before),
                                      at: normalizeWebLineEndings(prefix).utf16.count)
    }

    private func correctionOffset(of text: String, in baseline: String, target: Snapshot) -> Int? {
        guard target.web else { return target.state.selection?.location }
        let inserted = normalizeWebLineEndings(text)
        guard let before = target.textAtCapture ?? completeCorrectionContext(target.state) else { return nil }
        guard let range = target.state.selection else {
            return uniqueWebInsertionOffset(inserted, before: before, after: baseline)
        }
        guard range.length == 0, confirmsEditorReplacement(inserted, before: before, after: baseline, in: range) else {
            return nil
        }
        let prefix = String(decoding: before.utf16.prefix(range.location), as: UTF16.self)
        return normalizeWebLineEndings(prefix).utf16.count
    }

    private func completeCorrectionContext(_ state: FieldState) -> String? {
        guard let range = state.selection, range.length == 0,
              let count = state.characterCount, count >= range.location,
              let prefix = state.beforeCaret, prefix.utf16.count == range.location,
              let suffix = state.afterCaret, suffix.utf16.count == count - range.location
        else { return nil }
        return prefix + suffix
    }

    private func correctionDraft(
        at target: Snapshot, allowingFocusOn button: AXUIElement? = nil, afterSubmission: Bool = false
    ) -> CorrectionEditorRead {
        guard AXIsProcessTrusted() else { return CorrectionEditorRead(failure: .permissionDenied) }
        guard let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier == target.focus.pid else {
            return CorrectionEditorRead(failure: .differentApplication)
        }
        guard !IsSecureEventInputEnabled() else { return CorrectionEditorRead(failure: .secure) }
        guard !isSecureField(target.focus.field) else { return CorrectionEditorRead(failure: .secure) }
        if afterSubmission {
            if let current = focusedField(in: application), !target.focus.matches(current),
               isSecureField(current.field) || looksLikeEditor(current.field) {
                return CorrectionEditorRead(failure: .differentField)
            }
            // The submit handler may move focus off the composer. The caller
            // already verified that the original window is still active.
            guard belongsToWindow(target.focus.field, pid: target.focus.pid, window: target.focus.window),
                  looksLikeEditor(target.focus.field) else { return CorrectionEditorRead(failure: .editorIneligible) }
        } else {
            guard let current = focusedField(in: application) else { return CorrectionEditorRead(failure: .focusUnavailable) }
            guard CFEqual(current.window, target.focus.window) else { return CorrectionEditorRead(failure: .differentWindow) }
            guard !isSecureField(current.field) else { return CorrectionEditorRead(failure: .secure) }
            let allowsButtonFocus = button.map {
                CFEqual(current.field, $0) || (!looksLikeEditor(current.field) && !isSecureField(current.field))
            } == true
            guard CFEqual(current.field, target.focus.field) || allowsButtonFocus else {
                return CorrectionEditorRead(failure: looksLikeEditor(current.field) ? .differentField : .temporaryFocus)
            }
            guard writebackCapability(of: target.focus.field, web: target.web) != .denied else {
                return CorrectionEditorRead(failure: .editorIneligible)
            }
        }
        guard let contents = boundedEditorContents(in: target.focus.field, readWebChildren: target.web) else {
            return CorrectionEditorRead(failure: .textUnavailable)
        }
        // Some editors report AXPlaceholderValue as the field's contents on
        // submit. Only trust the placeholder advertised by this same control.
        let placeholder = afterSubmission
            ? (attribute("AXPlaceholderValue", in: target.focus.field) as? String ?? target.placeholder)
            : target.placeholder
        let caretAtStart: Bool
        if afterSubmission {
            if let range = selectionRange(in: target.focus.field) {
                caretAtStart = range.location == 0 && range.length == 0
            } else {
                caretAtStart = true
            }
        } else {
            caretAtStart = false
        }
        return CorrectionEditorRead(text: target.web ? normalizeWebLineEndings(contents) : contents,
                                    placeholder: placeholder, caretAtStart: caretAtStart)
    }

    private func correctionSubmitButton(at point: CGPoint, in target: Snapshot) -> MacCorrectionObservation.SubmitButton? {
        guard let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier == target.focus.pid,
              let current = focusedField(in: application), CFEqual(current.window, target.focus.window)
        else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.12)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              var candidate = hit else { return nil }

        for _ in 0..<6 {
            guard belongsToWindow(candidate, pid: target.focus.pid, window: target.focus.window) else { break }
            if attribute(kAXRoleAttribute, in: candidate) as? String == kAXButtonRole {
                guard
                    CFEqual(current.field, target.focus.field) || CFEqual(current.field, candidate)
                        || (!looksLikeEditor(current.field) && !isSecureField(current.field)),
                    let kind = correctionSubmitButtonKind(candidate),
                    !target.web || sharesWebArea(target.focus.field, candidate, window: target.focus.window),
                    let frame = correctionButtonFrame(candidate), frame.contains(point)
                else { return nil }
                return MacCorrectionObservation.SubmitButton(element: candidate, frame: frame, kind: kind)
            }
            guard let parent = element(kAXParentAttribute, in: candidate),
                  !CFEqual(parent, candidate), !CFEqual(parent, target.focus.window) else { break }
            candidate = parent
        }
        return nil
    }

    private func correctionSubmitButtonKind(_ element: AXUIElement) -> CorrectionSubmitKind? {
        guard attribute(kAXEnabledAttribute, in: element) as? Bool == true else { return nil }
        for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let title = attribute(name, in: element) as? String, let kind = correctionSubmitKind(title) {
                return kind
            }
        }
        return nil
    }

    private func correctionPageState(in target: Snapshot, includeURL: Bool) -> (sameWindow: Bool, url: URL?) {
        guard
            !IsSecureEventInputEnabled(),
            let application = NSWorkspace.shared.frontmostApplication,
            application.processIdentifier == target.focus.pid
        else { return (false, nil) }
        let app = AXUIElementCreateApplication(target.focus.pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        guard let window = element(kAXFocusedWindowAttribute, in: app), CFEqual(window, target.focus.window) else {
            return (false, nil)
        }
        guard includeURL, target.web else { return (true, nil) }
        guard let focus = focusedField(in: application), CFEqual(focus.window, window) else { return (true, nil) }
        let area = attribute(kAXRoleAttribute, in: focus.field) as? String == "AXWebArea"
            ? focus.field : webArea(above: focus.field, window: window)
        guard let area, let value = attribute(kAXURLAttribute, in: area) else { return (true, nil) }
        let url = value as? URL ?? (value as? String).flatMap { URL(string: $0) }
        guard let url, url.absoluteString.utf8.count <= 8_192 else { return (true, nil) }
        return (true, url)
    }

    private func correctionButtonFrame(_ element: AXUIElement) -> CGRect? {
        guard let position = attribute(kAXPositionAttribute, in: element), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = attribute(kAXSizeAttribute, in: element), CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              origin.x.isFinite, origin.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite,
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }

    private func sharesWebArea(_ field: AXUIElement, _ button: AXUIElement, window: AXUIElement) -> Bool {
        guard let fieldArea = webArea(above: field, window: window),
              let buttonArea = webArea(above: button, window: window) else { return false }
        return CFEqual(fieldArea, buttonArea)
    }

    private func editorIdentity(_ field: AXUIElement) -> CorrectionEditorIdentity? {
        guard let role = attribute(kAXRoleAttribute, in: field) as? String,
              let frame = correctionButtonFrame(field) else { return nil }
        return CorrectionEditorIdentity(role: role, identifier: attribute(kAXIdentifierAttribute, in: field) as? String,
                                        parent: element(kAXParentAttribute, in: field), frame: frame)
    }

    private struct Snapshot {
        let id: UUID
        var focus: Focus
        let state: FieldState
        let web: Bool
        let menuOnly: Bool
        let textAtCapture: String?
        var placeholder: String?
        var prior: ObservedDictation?
    }

    private struct DeferredEditor {
        let id: UUID
        let focus: Focus
        let contents: String?
    }

    private struct ImplicitRewriteSnapshot {
        let anchor: FocusAnchor
        let focus: Focus
        let web: Bool
        let menuOnly: Bool
        let span: DictatedCorrectionSpan
        let expectedText: String
    }

    private final class StreamingSessionState {
        let anchor: FocusAnchor
        var target: Snapshot
        let simulated: Bool
        var plan = StreamingTextPlan()
        var latestTranscript: StreamingTranscript?
        var throttleTimer: Timer?
        var flushTask: Task<Void, Never>?
        var lastFlushAt: TimeInterval = 0
        var eventMonitor: Any?
        var localMonitor: Any?
        var disturbed = false
        var finishing = false

        init(anchor: FocusAnchor, target: Snapshot, simulated: Bool = false) {
            self.anchor = anchor
            self.target = target
            self.simulated = simulated
        }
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
        let caret: WritebackCaret
        let characterCount: Int?
        let beforeCaret: String?
        let afterCaret: String?
        let selectionText: String?
        let editorContents: String?

        var selection: CFRange? { caret.range }

        var hasReadableContext: Bool { selection != nil && characterCount != nil && beforeCaret != nil && afterCaret != nil }

        func matches(_ other: Self) -> Bool {
            caret == other.caret
                && characterCount == other.characterCount
                && beforeCaret == other.beforeCaret
                && afterCaret == other.afterCaret
                && selectionText == other.selectionText
                && editorContents == other.editorContents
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
            !isSecureField(current.field)
        else {
            logger.notice("validation failed: focused window or editable field changed")
            return nil
        }
        let capability = writebackCapability(of: current.field, web: target.web)
        guard capability != .denied, capability != .menuOnly || target.menuOnly else {
            logger.notice("validation failed: editing capability changed")
            return nil
        }
        guard let state = fieldState(in: current.field, web: target.web, includeSelection: includeSelection) else {
            logger.notice("validation failed: current caret unavailable")
            return nil
        }
        if target.state.matches(state) { return current }
        if target.web, !includeSelection,
           target.textAtCapture?.isEmpty == true,
           isEmptyWebCaretTransition(from: target.state.caret, to: state.caret),
           (state.editorContents ?? boundedEditorContents(in: current.field, readWebChildren: true))?.isEmpty == true {
            return current
        } else {
            logger.notice("validation failed: caret or field state changed")
            return nil
        }
    }

    private func insertionReceipt(
        _ text: String, into target: Snapshot, maySelectInsertedText: Bool
    ) -> InsertionReceipt {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier == target.focus.pid,
              let current = focusedField(in: application), target.focus.matches(current),
              !isSecureField(current.field) else { return .focusUnavailable }

        // Native-looking editors can update AXValue before exporting the new
        // caret or character count. An exact text delta already proves delivery.
        var receipt = InsertionReceipt.unavailable
        if let before = target.textAtCapture {
            let after = boundedEditorContents(in: current.field, readWebChildren: target.web)
            receipt = editorReceipt(text, before: before, after: after, range: target.state.selection)
            if receipt.confirmsInsertion { return receipt }
            // A stale count can truncate a range read even when AXValue is current.
            if let value = shortValue(in: current.field) as String?, value != after {
                let direct = editorReceipt(text, before: before, after: value, range: target.state.selection)
                if direct.confirmsInsertion { return direct }
                if direct == .changed { receipt = direct }
            }
        }
        let expected = target.web ? normalizeWebLineEndings(text) : text
        if confirmAgainstOffsets(expected, original: target.state, in: current.field,
                                 maySelectInsertedText: maySelectInsertedText) {
            return .verified
        }
        return receipt
    }

    private func confirmAgainstOffsets(
        _ text: String, original: FieldState, in field: AXUIElement, maySelectInsertedText: Bool
    ) -> Bool {
        let length = text.utf16.count
        guard let originalSelection = original.selection,
              let selection = selectionRange(in: field),
              length <= maximumSelectionLength,
              matchesInsertedSelection(selection, replacing: originalSelection, length: length,
                                       maySelectInsertedText: maySelectInsertedText)
        else { return false }
        let start = originalSelection.location

        let info = textInfo(in: field)
        if let oldCount = original.characterCount {
            let replacedLength = originalSelection.length
            guard oldCount >= replacedLength, oldCount - replacedLength <= Int.max - length,
                  info.count == oldCount - replacedLength + length else { return false }
        }
        let prefixStart = max(0, start - observationLength)
        if let before = original.beforeCaret,
           readText(in: field, range: CFRange(location: prefixStart, length: start - prefixStart), info: info) != before {
            return false
        }
        if let after = original.afterCaret,
           readText(in: field, range: CFRange(location: start + length, length: after.utf16.count), info: info) != after {
            return false
        }
        return readText(in: field, range: CFRange(location: start, length: length), info: info) == text
    }

    private func requestRendererAccessibility(in application: NSRunningApplication, anchorID: UUID) -> Bool {
        let pid = application.processIdentifier
        guard !IsSecureEventInputEnabled(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return false
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        // Some renderers activate their basic accessibility tree when an
        // assistive client reads the application's standard role attribute.
        let canReadAppRole = attribute(kAXRoleAttribute, in: app) != nil
        var enabledManual = false
        if isSettable("AXManualAccessibility", in: app) {
            if attribute("AXManualAccessibility", in: app) as? Bool == true {
                enabledManual = true
            } else if AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
                enabledManual = true
            }
        }
        let name = "AXEnhancedUserInterface"
        if attribute(name, in: app) as? Bool == true { return true }
        let receiver = isSettable(name, in: app)
            ? app
            : element(kAXFocusedWindowAttribute, in: app).flatMap { isSettable(name, in: $0) ? $0 : nil }
        guard let receiver else { return canReadAppRole || enabledManual }
        if attribute(name, in: receiver) as? Bool == true { return true }
        let status = AXUIElementSetAttributeValue(receiver, name as CFString, kCFBooleanTrue)
        logger.notice("capture requested enhanced accessibility anchor=\(anchorID.uuidString, privacy: .public) status=\(status.rawValue, privacy: .public)")
        return canReadAppRole || enabledManual || status == .success
    }

    private func focusedField(in application: NSRunningApplication, diagnosticID: UUID? = nil) -> Focus? {
        let pid = application.processIdentifier
        let applicationElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(applicationElement, 0.12)
        let reportedByApp = element(kAXFocusedUIElementAttribute, in: applicationElement)
        let initial = reportedByApp ?? systemFocusedElement()
        let window = element(kAXFocusedWindowAttribute, in: applicationElement)
            ?? initial.flatMap { element(kAXWindowAttribute, in: $0) }
            ?? focusedOrOnlyWindow(in: applicationElement)
        guard let window, belongsToWindow(window, pid: pid, window: window) else {
            if let diagnosticID {
                logger.notice("capture could not identify target window anchor=\(diagnosticID.uuidString, privacy: .public)")
            }
            return nil
        }
        var reported = initial
        if let field = reported, !belongsToWindow(field, pid: pid, window: window) {
            reported = reportedByApp == nil ? nil : systemFocusedElement()
        }
        if (reported.map { belongsToWindow($0, pid: pid, window: window) } ?? false) == false {
            reported = element(kAXFocusedUIElementAttribute, in: window)
            if let diagnosticID, let reported, belongsToWindow(reported, pid: pid, window: window) {
                logger.notice("capture read focus from target window anchor=\(diagnosticID.uuidString, privacy: .public)")
            }
        }
        guard let reported, belongsToWindow(reported, pid: pid, window: window) else {
            let windowFocus = Focus(pid: pid, field: window, window: window)
            if let editor = focusedEditorDescendant(of: windowFocus) {
                return Focus(pid: pid, field: editor, window: window)
            }
            if let diagnosticID {
                logger.notice("capture found window but no focused editor anchor=\(diagnosticID.uuidString, privacy: .public)")
            }
            return nil
        }

        var focus = Focus(pid: pid, field: reported, window: window)
        // Some Chromium accessibility wrappers expose the renderer focus through
        // a second AXFocusedUIElement instead of as the app's direct field.
        for _ in 0..<5 {
            if looksLikeEditor(focus.field) || isSecureField(focus.field) { return focus }
            guard let child = element(kAXFocusedUIElementAttribute, in: focus.field), !CFEqual(child, focus.field),
                  belongsToWindow(child, pid: pid, window: window) else { break }
            focus = Focus(pid: pid, field: child, window: window)
        }
        if looksLikeEditor(focus.field) || isSecureField(focus.field) { return focus }

        if let systemFocus = systemFocusedElement(), belongsToWindow(systemFocus, pid: pid, window: window),
           looksLikeEditor(systemFocus) || isSecureField(systemFocus) {
            return Focus(pid: pid, field: systemFocus, window: window)
        }
        if let ancestor = enclosingEditor(of: focus) {
            return Focus(pid: pid, field: ancestor, window: window)
        }
        if let editor = editorAtWebSelection(in: focus) {
            return Focus(pid: pid, field: editor, window: window)
        }
        if let descendant = focusedEditorDescendant(of: focus) {
            return Focus(pid: pid, field: descendant, window: window)
        }
        return focus
    }

    private func systemFocusedElement() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.12)
        return element(kAXFocusedUIElementAttribute, in: system)
    }

    private func editorAtWebSelection(in focus: Focus) -> AXUIElement? {
        let area = attribute(kAXRoleAttribute, in: focus.field) as? String == "AXWebArea"
            ? focus.field : webArea(above: focus.field, window: focus.window)
        guard let area, let range = selectedMarkerRange(in: area),
              let start = markerElement(AXTextMarkerRangeCopyStartMarker(range), in: area),
              let end = markerElement(AXTextMarkerRangeCopyEndMarker(range), in: area)
        else { return nil }
        var candidate = start
        for _ in 0..<24 {
            guard !CFEqual(candidate, area), belongsToWindow(candidate, pid: focus.pid, window: focus.window) else { return nil }
            if isSecureField(candidate) { return candidate }
            if looksLikeEditor(candidate), isWithin(end, ancestor: candidate) { return candidate }
            guard let parent = element(kAXParentAttribute, in: candidate), !CFEqual(parent, candidate) else { return nil }
            candidate = parent
        }
        return nil
    }

    private func belongsToWindow(_ field: AXUIElement, pid: pid_t, window: AXUIElement) -> Bool {
        var owner: pid_t = 0
        guard AXUIElementGetPid(field, &owner) == .success, owner == pid else { return false }
        if let fieldWindow = element(kAXWindowAttribute, in: field) { return CFEqual(fieldWindow, window) }
        return true   // Renderer proxies can omit AXWindow; their app supplies the focused window.
    }

    private func focusedEditorDescendant(of focus: Focus) -> AXUIElement? {
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(220)
        var pending = children(of: focus.field, limit: 16)
        var index = 0
        while index < pending.count, index < 64, clock.now < deadline {
            let candidate = pending[index]
            index += 1
            let secure = isSecureField(candidate)
            if (secure || looksLikeEditor(candidate)),
               attribute(kAXFocusedAttribute, in: candidate) as? Bool == true,
               belongsToWindow(candidate, pid: focus.pid, window: focus.window) {
                return candidate
            }
            if !secure, pending.count < 64 { pending += children(of: candidate, limit: min(12, 64 - pending.count)) }
        }
        return nil
    }

    private func enclosingEditor(of focus: Focus) -> AXUIElement? {
        let role = attribute(kAXRoleAttribute, in: focus.field) as? String
        guard role == kAXStaticTextRole || role == "AXInlineTextBox" || role == "AXParagraph" else { return nil }
        var current = focus.field
        for _ in 0..<8 {
            guard let parent = element(kAXParentAttribute, in: current),
                  !CFEqual(parent, current), !CFEqual(parent, focus.window),
                  belongsToWindow(parent, pid: focus.pid, window: focus.window),
                  attribute(kAXRoleAttribute, in: parent) as? String != "AXWebArea" else { return nil }
            if isSecureField(parent) { return parent }
            guard attribute("AXEditable", in: parent) as? Bool != false,
                  attribute(kAXEnabledAttribute, in: parent) as? Bool != false else { return nil }
            if looksLikeEditor(parent) { return parent }
            current = parent
        }
        return nil
    }

    private func looksLikeEditor(_ field: AXUIElement) -> Bool {
        let role = attribute(kAXRoleAttribute, in: field) as? String
        return isTextEntryRole(role) || (isEditorRole(role, allowEditableWebContainers: true)
                                       && attribute("AXEditable", in: field) as? Bool == true)
    }

    private func usesWebEditor(_ focus: Focus) -> Bool {
        if webArea(above: focus.field, window: focus.window) != nil { return true }
        let role = attribute(kAXRoleAttribute, in: focus.field) as? String
        if !isTextEntryRole(role), looksLikeEditor(focus.field) { return true }
        guard isTextEntryRole(role) else { return false }
        // Some renderers export a detached editor with no AXWebArea parent.
        var names: CFArray?
        let exposesRendererMarkers = AXUIElementCopyParameterizedAttributeNames(focus.field, &names) == .success
            && (names as? [String])?.contains("AXTextMarkerRangeForUIElement") == true
        return prefersDetachedWebPaste(
            exposesRendererMarkers: exposesRendererMarkers,
            supportsNativeSelectedText: exposesRendererMarkers && isSettable(kAXSelectedTextAttribute, in: focus.field)
        )
    }

    private func webArea(above field: AXUIElement, window: AXUIElement? = nil) -> AXUIElement? {
        var current = field
        for _ in 0..<32 {
            guard let parent = element(kAXParentAttribute, in: current),
                  !CFEqual(current, parent), window.map({ !CFEqual(parent, $0) }) ?? true else { return nil }
            if attribute(kAXRoleAttribute, in: parent) as? String == "AXWebArea" { return parent }
            current = parent
        }
        return nil
    }

    private func isWithin(_ element: AXUIElement, ancestor: AXUIElement) -> Bool {
        var current = element
        for _ in 0..<24 {
            if CFEqual(current, ancestor) { return true }
            guard let parent = self.element(kAXParentAttribute, in: current), !CFEqual(current, parent) else { return false }
            current = parent
        }
        return false
    }

    private func isUsableSelection(_ text: String?) -> String? {
        guard let text,
              !text.isEmpty,
              text.utf16.count <= maximumSelectionLength,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return text
    }

    private func readSelectionFromElement(_ candidate: AXUIElement) -> String? {
        guard !isSecureField(candidate) else { return nil }
        if let range = selectionRange(in: candidate),
           range.length > 0,
           range.length <= maximumSelectionLength,
           let ranged = isUsableSelection(readText(in: candidate, range: range, info: textInfo(in: candidate))) {
            return ranged
        }
        if let direct = isUsableSelection(attribute(kAXSelectedTextAttribute, in: candidate) as? String) {
            return direct
        }
        if let markerRange = selectedMarkerRange(in: candidate),
           let marked = isUsableSelection(
               parameterizedAttribute("AXStringForTextMarkerRange", in: candidate, parameter: markerRange) as? String
           ) {
            return marked
        }
        return nil
    }

    /// Reads user-selected text from read-only surfaces (web pages, Electron/WebView chat bubbles, PDFs,
    /// static text views, or custom canvases with an enabled Edit > Copy menu item) when `includeSelection`
    /// is requested by Command Bar or selection-aware voice tasks.
    private func readReadOnlySelection(
        in application: NSRunningApplication,
        focus: Focus?,
        excludingEditor: AXUIElement? = nil,
        allowMenuCopyFallback: Bool
    ) -> String? {
        let pid = application.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.12)

        func isExcluded(_ el: AXUIElement) -> Bool {
            if let excludingEditor, CFEqual(el, excludingEditor) { return true }
            return false
        }

        let reportedByApp = element(kAXFocusedUIElementAttribute, in: appElement)
        let sysFocused: AXUIElement? = {
            guard let el = systemFocusedElement() else { return nil }
            var owner: pid_t = 0
            return AXUIElementGetPid(el, &owner) == .success && owner == pid ? el : nil
        }()
        let window = focus?.window
            ?? element(kAXFocusedWindowAttribute, in: appElement)
            ?? reportedByApp.flatMap { element(kAXWindowAttribute, in: $0) }
            ?? focusedOrOnlyWindow(in: appElement)
        let windowFocused = window.flatMap { element(kAXFocusedUIElementAttribute, in: $0) }

        var seeds: [AXUIElement] = []
        for candidate in [focus?.field, reportedByApp, sysFocused, windowFocused].compactMap({ $0 }) {
            if !seeds.contains(where: { CFEqual($0, candidate) }) {
                seeds.append(candidate)
            }
        }

        // 1. Direct focused elements
        for seed in seeds where !isExcluded(seed) {
            if let found = readSelectionFromElement(seed) {
                return found
            }
        }

        // 2. Walk up ancestors up to 32 hops (reaches deeply nested Electron/React AXWebArea containers)
        for seed in seeds {
            var current = seed
            for _ in 0..<32 {
                guard let parent = element(kAXParentAttribute, in: current),
                      !CFEqual(parent, current) else { break }
                if let window, CFEqual(parent, window) { break }
                if !isExcluded(parent), let found = readSelectionFromElement(parent) {
                    return found
                }
                current = parent
            }
        }

        // 3. Bounded depth-first search in the focused window for AXWebArea / text containers (<= 160 nodes, <= 80 ms)
        if let window {
            let clock = ContinuousClock()
            let deadline = clock.now + .milliseconds(80)
            var stack: [(element: AXUIElement, depth: Int)] = [(window, 0)]
            var visited = 0
            while let (node, depth) = stack.popLast(), visited < 160, clock.now < deadline {
                visited += 1
                let role = attribute(kAXRoleAttribute, in: node) as? String
                if role == kAXMenuBarRole || role == kAXToolbarRole { continue }
                if depth > 0,
                   !isExcluded(node),
                   (role == "AXWebArea" || role == kAXStaticTextRole || isTextEntryRole(role)),
                   let found = readSelectionFromElement(node) {
                    return found
                }
                guard depth < 24 else { continue }
                let kids = children(of: node, limit: 16)
                for child in kids.reversed() {
                    stack.append((child, depth + 1))
                }
            }
        }

        // 4. Universal read-only fallback for custom-rendered views (e.g. WeChat 4.2 message canvas):
        // press Edit > Copy ONLY when the app explicitly reports Copy as enabled, inside ClipboardPauseGate,
        // and immediately restore the user's previous clipboard snapshot.
        if allowMenuCopyFallback,
           excludingEditor == nil,
           !IsSecureEventInputEnabled(),
           NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
           let copyItem = copyMenuItem(pid: pid),
           attribute(kAXEnabledAttribute, in: copyItem) as? Bool == true {
            return readSelectionViaEnabledCopyMenuItem(copyItem)
        }
        return nil
    }

    private func readSelectionViaEnabledCopyMenuItem(_ copyItem: AXUIElement) -> String? {
        let pasteboard = NSPasteboard.general
        MacClipboardPauseGate.shared.beginPause()
        defer { MacClipboardPauseGate.shared.endPause(currentChangeCount: pasteboard.changeCount) }
        guard let saved = try? ClipboardSnapshot.capture(pasteboard) else { return nil }
        let beforeCount = pasteboard.changeCount
        let status = AXUIElementPerformAction(copyItem, kAXPressAction as CFString)
        guard status == .success || status == .cannotComplete else { return nil }
        var copiedCount = pasteboard.changeCount
        for _ in 0..<4 where copiedCount == beforeCount {
            usleep(15_000) // 15 ms * 4 = 60 ms max
            copiedCount = pasteboard.changeCount
        }
        guard copiedCount != beforeCount else { return nil }
        let copied = isUsableSelection(pasteboard.string(forType: .string))
        saved.restore(on: pasteboard, ifUnchanged: copiedCount)
        return copied
    }

    private func copyMenuItem(pid: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.12)
        guard let bar = element(kAXMenuBarAttribute, in: application) else { return nil }
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(220)
        let menus = children(of: bar, limit: 16)
        var remaining: [AXUIElement] = []

        for menu in menus where clock.now < deadline {
            let title = attribute(kAXTitleAttribute, in: menu) as? String
            if ["Edit", "编辑", "編輯"].contains(title) {
                return copyMenuItem(in: menu, pid: pid, before: deadline)
            }
            remaining.append(menu)
        }
        for menu in remaining where clock.now < deadline {
            if let candidate = copyMenuItem(in: menu, pid: pid, before: deadline) {
                return candidate
            }
        }
        return nil
    }

    private func copyMenuItem(
        in menuBarItem: AXUIElement, pid: pid_t, before deadline: ContinuousClock.Instant
    ) -> AXUIElement? {
        let clock = ContinuousClock()
        guard let menu = children(of: menuBarItem, limit: 2).first(where: {
            attribute(kAXRoleAttribute, in: $0) as? String == kAXMenuRole
        }) else { return nil }
        for item in children(of: menu, limit: 32) {
            guard clock.now < deadline else { return nil }
            guard let character = attribute(kAXMenuItemCmdCharAttribute, in: item) as? String,
                  standardEditShortcut(character,
                      modifiers: attribute(kAXMenuItemCmdModifiersAttribute, in: item) as? Int) == .copy,
                  attribute(kAXRoleAttribute, in: item) as? String == kAXMenuItemRole else { continue }
            var owner: pid_t = 0
            guard AXUIElementGetPid(item, &owner) == .success, owner == pid, isLeafMenuItem(item) else { continue }
            return item
        }
        return nil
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

    private func writebackCapability(of field: AXUIElement, web: Bool) -> WritebackCapability {
        let role = attribute(kAXRoleAttribute, in: field) as? String
        let editable = attribute("AXEditable", in: field) as? Bool
        guard
            isEditorRole(role, allowEditableWebContainers: web && editable == true),
            !([kAXTitleAttribute, kAXDescriptionAttribute].contains { name in
                let label = attribute(name, in: field) as? String
                return label?.range(of: "terminal", options: .caseInsensitive) != nil
            })
        else { return .denied }

        let enabled = attribute(kAXEnabledAttribute, in: field) as? Bool
        let writable = editable == nil && enabled != false
            && (isSettable(kAXValueAttribute, in: field) || isSettable(kAXSelectedTextAttribute, in: field))
        return planWritebackCapability(web: web, editable: editable, enabled: enabled, writable: writable)
    }

    private func isSecureField(_ field: AXUIElement) -> Bool {
        attribute(kAXSubroleAttribute, in: field) as? String == kAXSecureTextFieldSubrole
            || attribute(kAXRoleAttribute, in: field) as? String == kAXSecureTextFieldSubrole
    }

    private func fieldState(
        in field: AXUIElement, web: Bool, includeSelection: Bool, diagnosticID: UUID? = nil
    ) -> FieldState? {
        guard let selection = selectionRange(in: field) else {
            return web ? webFieldState(in: field, diagnosticID: diagnosticID) : nil
        }
        let info = textInfo(in: field)
        let start = max(0, selection.location - observationLength)
        let end = selection.location + selection.length
        if let count = info.count, end > count {
            if let diagnosticID {
                logger.notice("capture caret offsets exceeded reported count anchor=\(diagnosticID.uuidString, privacy: .public) collapsed=\(selection.length == 0, privacy: .public)")
            }
            // Web renderers can update their exported count and offsets on
            // different frames. Fall back to independent caret information.
            guard web, selection.length == 0 else { return nil }
            return webFieldState(in: field, diagnosticID: diagnosticID)
        }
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
            caret: .offsets(location: selection.location, length: selection.length),
            characterCount: info.count,
            beforeCaret: readText(in: field, range: before, info: info),
            afterCaret: after.flatMap { readText(in: field, range: $0, info: info) },
            selectionText: selectedText,
            editorContents: nil
        )
    }

    private func webFieldState(in field: AXUIElement, diagnosticID: UUID?) -> FieldState? {
        let marker = textMarkerSelection(in: field)
        let selectedText = attribute(kAXSelectedTextAttribute, in: field) as? String
        let contents = boundedEditorContents(in: field, readWebChildren: true)
        guard let caret = webCaretWithoutOffsets(contents: contents, selectedText: selectedText, marker: marker) else {
            if let diagnosticID {
                logger.notice("capture text marker could not verify caret anchor=\(diagnosticID.uuidString, privacy: .public) editor_readable=\(contents != nil, privacy: .public) editor_empty=\(contents?.isEmpty == true, privacy: .public) has_selected_text=\(selectedText?.isEmpty == false, privacy: .public) marker=\(marker.kind, privacy: .public)")
            }
            return nil
        }
        return FieldState(caret: caret, characterCount: nil, beforeCaret: nil, afterCaret: nil,
                          selectionText: nil, editorContents: contents)
    }

    private func textMarkerSelection(in field: AXUIElement) -> WebTextMarkerSelection {
        if let range = selectedMarkerRange(in: field) { return classifyMarkerRange(range, in: field) }
        guard let area = webArea(above: field), let range = selectedMarkerRange(in: area),
              let start = markerElement(AXTextMarkerRangeCopyStartMarker(range), in: area), isWithin(start, ancestor: field),
              let end = markerElement(AXTextMarkerRangeCopyEndMarker(range), in: area), isWithin(end, ancestor: field)
        else { return .unavailable }
        return classifyMarkerRange(range, in: area)
    }

    private func selectedMarkerRange(in field: AXUIElement) -> AXTextMarkerRange? {
        guard let value = attribute("AXSelectedTextMarkerRange", in: field),
              CFGetTypeID(value) == AXTextMarkerRangeGetTypeID() else { return nil }
        return (value as! AXTextMarkerRange)
    }

    private func markerElement(_ marker: AXTextMarker, in area: AXUIElement) -> AXUIElement? {
        guard let value = parameterizedAttribute("AXUIElementForTextMarker", in: area, parameter: marker),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func classifyMarkerRange(_ range: AXTextMarkerRange, in owner: AXUIElement) -> WebTextMarkerSelection {
        let start = AXTextMarkerRangeCopyStartMarker(range)
        let end = AXTextMarkerRangeCopyEndMarker(range)
        let length = AXTextMarkerGetLength(start)
        let endLength = AXTextMarkerGetLength(end)
        guard (1...1_024).contains(length), (1...1_024).contains(endLength) else { return .unavailable }
        let startBytes = AXTextMarkerGetBytePtr(start)
        let endBytes = AXTextMarkerGetBytePtr(end)
        let bytes = Data(bytes: startBytes, count: length)
        if bytes == Data(bytes: endBytes, count: endLength) { return .caret(bytes) }
        // A caret can have two serialized positions at a text-node boundary.
        // Require the renderer to return an actual empty string for the range.
        let reportedSelection = parameterizedAttribute("AXStringForTextMarkerRange", in: owner, parameter: range) as? String
        return reportedSelection?.isEmpty == true ? .caret(bytes) : .selection
    }

    private func boundedEditorContents(in field: AXUIElement, readWebChildren: Bool = false) -> String? {
        let count = attribute(kAXNumberOfCharactersAttribute, in: field) as? Int
        if let count, count > maximumSelectionLength { return nil }
        let value = shortValue(in: field)
        if let value, value.length > 0, count == value.length || count == nil { return value as String }
        if let count, count > 0 {
            guard count <= maximumSelectionLength else { return nil }
            let info = FieldText(count: count, shortValue: value)
            let wholeRange = CFRange(location: 0, length: count)
            if let content = readText(in: field, range: wholeRange, info: info) {
                return content
            }
            var range = wholeRange
            if let parameter = AXValueCreate(.cfRange, &range),
               let attributed = parameterizedAttribute(kAXAttributedStringForRangeParameterizedAttribute,
                                                        in: field, parameter: parameter) as? NSAttributedString,
               attributed.length == count { return attributed.string }
        }
        // Chromium exposes the editor's own text marker range even when AXValue
        // or a numeric range is omitted. Request the field, never the whole web area.
        guard let range = parameterizedAttribute("AXTextMarkerRangeForUIElement", in: field, parameter: field),
              CFGetTypeID(range) == AXTextMarkerRangeGetTypeID(),
              let count = parameterizedAttribute("AXLengthForTextMarkerRange", in: field, parameter: range) as? Int,
              (0...maximumSelectionLength).contains(count),
              let text = parameterizedAttribute("AXStringForTextMarkerRange", in: field, parameter: range) as? String,
              text.utf16.count == count else {
            if readWebChildren, let text = editorChildText(in: field) { return text }
            if let value, value.length > 0 { return value as String }
            return count == 0 || (count == nil && value?.length == 0) ? "" : nil
        }
        if text.isEmpty, readWebChildren, let childText = editorChildText(in: field) { return childText }
        return text
    }

    private func editorChildText(in field: AXUIElement) -> String? {
        // A renderer may expose the draft as text nodes beneath the editor
        // while leaving the editor's own AXValue empty. Keep the read strictly
        // inside the captured editor and stop at any nested control.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.08
        var count = 0
        var text = ""
        func visit(_ parent: AXUIElement) -> Bool {
            var childCount: CFIndex = 0
            guard AXUIElementGetAttributeValueCount(parent, kAXChildrenAttribute as CFString, &childCount) == .success,
                  childCount >= 0, childCount <= 32 - count else { return false }
            if childCount == 0 { return true }
            let nodes = children(of: parent, limit: childCount)
            guard nodes.count == childCount else { return false }
            for child in nodes {
                count += 1
                guard count <= 32, ProcessInfo.processInfo.systemUptime <= deadline,
                      let role = attribute(kAXRoleAttribute, in: child) as? String else { return false }
                switch role {
                case kAXStaticTextRole, "AXInlineTextBox":
                    guard let value = shortValue(in: child), text.utf16.count + value.length <= maximumSelectionLength
                    else { return false }
                    text += value as String
                case kAXGroupRole, "AXParagraph":
                    guard !isSecureField(child), visit(child) else { return false }
                default:
                    return false
                }
            }
            return true
        }
        return visit(field) && !text.isEmpty ? text : nil
    }

    private func parameterizedAttribute(_ name: String, in field: AXUIElement, parameter: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(field, name as CFString, parameter, &value) == .success ? value : nil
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
        let value = attribute(kAXValueAttribute, in: field)
        let text = (value as? NSString) ?? (value as? NSAttributedString)?.string as NSString?
        guard let text, text.length <= maximumSelectionLength else { return nil }
        return text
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

enum WritebackCapability {
    case denied, editable, menuOnly
}

func planWritebackCapability(web: Bool, editable: Bool?, enabled: Bool?, writable: Bool) -> WritebackCapability {
    guard editable != false, enabled != false else { return .denied }
    if editable == true || writable { return .editable }
    return web ? .menuOnly : .denied
}

func isTextEntryRole(_ role: String?) -> Bool {
    role == kAXTextAreaRole || role == kAXTextFieldRole || role == kAXComboBoxRole
}

func isEditorRole(_ role: String?, allowEditableWebContainers: Bool) -> Bool {
    isTextEntryRole(role) || (allowEditableWebContainers && (role == kAXGroupRole || role == "AXLayoutArea"))
}

enum WritebackCaret: Equatable {
    case offsets(location: Int, length: Int)
    case marker(Data)
    case emptyEditor

    var range: CFRange? {
        guard case let .offsets(location, length) = self else { return nil }
        return CFRange(location: location, length: length)
    }

    var kind: String {
        switch self {
        case .offsets: "offsets"
        case .marker: "marker"
        case .emptyEditor: "empty"
        }
    }
}

enum WebTextMarkerSelection {
    case unavailable, selection, caret(Data)

    var kind: String {
        switch self {
        case .unavailable: "unavailable"
        case .selection: "selection"
        case .caret: "caret"
        }
    }
}

// The caret encodings may change while the same verified empty editor remains focused.
func isEmptyWebCaretTransition(from original: WritebackCaret, to current: WritebackCaret) -> Bool {
    switch (original, current) {
    case (.emptyEditor, .offsets(0, 0)), (.offsets(0, 0), .emptyEditor),
         (.emptyEditor, .marker), (.marker, .emptyEditor): true
    default: false
    }
}

func webCaretWithoutOffsets(contents: String?, selectedText: String?, marker: WebTextMarkerSelection) -> WritebackCaret? {
    guard selectedText?.isEmpty != false else { return nil }
    switch marker {
    case .caret(let bytes): return .marker(bytes)
    case .selection: return nil
    case .unavailable: return contents?.isEmpty == true ? .emptyEditor : nil
    }
}

enum InsertionReceipt: String {
    case verified, formatted, unchanged, changed, cleared, unavailable, focusUnavailable

    var confirmsInsertion: Bool { self == .verified || self == .formatted }

    func deliveryResult(replacing: Bool, fallback: DeliveryResult) -> DeliveryResult {
        switch self {
        case .verified, .formatted: return .inserted
        case .unchanged, .cleared: return .unknown
        // The same editor changed after a single paste, but its serialization
        // differs. Keep the draft accessible without prompting a second paste.
        case .changed: return replacing ? .unknown : .pasteRequested
        case .unavailable, .focusUnavailable: return fallback
        }
    }
}

func editorReceipt(_ text: String, before: String, after: String?, range: CFRange?) -> InsertionReceipt {
    guard let after else { return .unavailable }
    let expected = normalizeWebLineEndings(text)
    if normalizeWebLineEndings(before) == normalizeWebLineEndings(after) { return .unchanged }
    if after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .cleared }
    if let range {
        if confirmsEditorReplacement(expected, before: before, after: after, in: range) { return .verified }
        guard range.length == 0,
              let span = DictatedCorrectionSpan(inserting: text, into: before, at: range.location),
              let actual = span.editedText(in: after) else { return .changed }
        return equivalentPasteText(text, actual) ? .formatted : .changed
    }
    if confirmsOnlyInsertion(expected, before: before, after: after) { return .verified }
    if before.isEmpty, equivalentPasteText(expected, after) { return .formatted }
    return .changed
}

// A placeholder or an attachment may disappear from AXValue on first input.
// Anchor learning only to a complete, unique, newly visible transcript.
func newlyVisibleSpan(_ text: String, before: String, after: String) -> DictatedCorrectionSpan? {
    guard !text.isEmpty, !before.contains(text),
          let first = after.range(of: text),
          first == after.range(of: text, options: .backwards) else { return nil }
    return DictatedCorrectionSpan(insertedText: text, in: after, at: first.lowerBound.utf16Offset(in: after))
}

// Some editors serialize paragraph breaks as a single separator or expose
// adjacent paragraphs without their line breaks. Compare only the new span.
func equivalentPasteText(_ expected: String, _ actual: String) -> Bool {
    func words(_ value: String) -> [Substring] {
        value.split { $0.isWhitespace || $0 == "\u{200B}" || $0 == "\u{FEFF}" }
    }
    let actualWords = words(actual)
    guard !actualWords.isEmpty else { return false }
    if words(expected) == actualWords { return true }
    guard expected.contains(where: { $0.isNewline }) else { return false }
    let joinedParagraphs = expected.filter { !$0.isNewline }
    return words(joinedParagraphs) == actualWords
}

func confirmsEditorReplacement(_ text: String, before: String, after: String, in range: CFRange) -> Bool {
    var expected = Array(before.utf16)
    guard !text.isEmpty, range.location >= 0, range.length >= 0,
          range.location <= expected.count, range.length <= expected.count - range.location else { return false }

    let actual = normalizeWebLineEndings(after)
    guard actual != normalizeWebLineEndings(before) else { return false }
    expected.replaceSubrange(range.location..<(range.location + range.length), with: text.utf16)
    return normalizeWebLineEndings(String(decoding: expected, as: UTF16.self)) == actual
}

func confirmsOnlyInsertion(_ text: String, before: String, after: String) -> Bool {
    uniqueWebInsertionOffset(text, before: before, after: after) != nil
}

func uniqueWebInsertionOffset(_ text: String, before: String, after: String) -> Int? {
    let original = Array(normalizeWebLineEndings(before).utf16)
    let updated = Array(normalizeWebLineEndings(after).utf16)
    let insertion = Array(text.utf16)
    guard !insertion.isEmpty, updated.count - original.count == insertion.count else { return nil }

    let prefix = zip(original, updated).prefix { $0 == $1 }.count
    let suffix = zip(original.reversed(), updated.reversed()).prefix { $0 == $1 }.count
    let first = original.count - suffix
    guard first <= prefix else { return nil }
    var matched: Int?
    for start in first...prefix where updated[start..<(start + insertion.count)].elementsEqual(insertion) {
        if matched != nil { return nil }
        matched = start
    }
    return matched
}

func correctionSubmitKind(_ label: String) -> CorrectionSubmitKind? {
    switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "send", "send message", "send prompt", "发送", "发送消息", "发送提示词", "传送", "傳送", "傳送訊息":
        return .send
    case "search", "搜索", "搜尋", "搜索一下":
        return .search
    default:
        return nil
    }
}

private enum WritebackTransport: String {
    case selectedText, menu, processKey
}

enum WritebackEvent {
    private static let marker = Int64.random(in: 1...Int64.max)

    static func markOwn(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: marker)
    }

    static func isOwn(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }

    static func markPaste(_ event: CGEvent) {
        markOwn(event)
    }

    static func isOwnPaste(_ event: CGEvent) -> Bool {
        isOwn(event)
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

func prefersDetachedWebPaste(exposesRendererMarkers: Bool, supportsNativeSelectedText: Bool) -> Bool {
    exposesRendererMarkers && !supportsNativeSelectedText
}

func retainsCorrectionObservationOnCapture(sameEditor: Bool, includeSelection: Bool) -> Bool {
    _ = includeSelection
    return sameEditor
}

func normalizeWebLineEndings(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
}

func canUseKeyPasteAfterMenuError(_ error: AXError) -> Bool {
    error == .actionUnsupported || error == .notImplemented
}

func usesSelectedTextReplacement(replacing: Bool, web: Bool, hasContext: Bool) -> Bool {
    replacing && !web && hasContext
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

enum ClipboardIssue: String, Error {
    case changed, unavailable, protected, oversized, unsupported, focusLost
    var retryable: Bool { self == .changed || self == .unavailable }
}

/// Retry only the read. No mutation or paste command can run in this loop.
@MainActor func stableClipboard<T>(valid: () -> Bool, read: () throws -> T) async throws -> T {
    try Task.checkCancellation()
    guard valid() else { throw ClipboardIssue.focusLost }
    do { return try read() }
    catch let issue as ClipboardIssue where issue.retryable {
        try await Task.sleep(for: .milliseconds(65))
        guard valid() else { throw ClipboardIssue.focusLost }
        return try read()
    }
}

private struct ClipboardSnapshot {
    let changeCount: Int
    let items: [NSPasteboardItem]

    static func capture(_ pasteboard: NSPasteboard) throws -> Self {
        let changeCount = pasteboard.changeCount
        let maximumBytes = 16 * 1024 * 1024
        var bytes = 0
        var saved: [NSPasteboardItem] = []
        guard let originals = pasteboard.pasteboardItems else { throw ClipboardIssue.unavailable }
        for original in originals {
            let types = original.types
            guard !types.isEmpty else { throw ClipboardIssue.unavailable }
            guard !types.contains(where: { type in
                type.rawValue == "org.nspasteboard.ConcealedType"
                    || type.rawValue == "org.nspasteboard.TransientType"
            }) else { throw ClipboardIssue.protected }
            let copy = NSPasteboardItem()
            for type in types {
                guard let data = original.data(forType: type) else { throw ClipboardIssue.unavailable }
                guard data.count <= maximumBytes - bytes else { throw ClipboardIssue.oversized }
                guard copy.setData(data, forType: type) else { throw ClipboardIssue.unsupported }
                bytes += data.count
            }
            saved.append(copy)
        }
        guard pasteboard.changeCount == changeCount else { throw ClipboardIssue.changed }
        return Self(changeCount: changeCount, items: saved)
    }

    func restore(on pasteboard: NSPasteboard, ifUnchanged ownedCount: Int) {
        guard pasteboard.changeCount == ownedCount else { return }
        pasteboard.clearContents()
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }
}

struct CorrectionEditorIdentity {
    let role: String
    let identifier: String?
    let parent: AXUIElement?
    let frame: CGRect

    func matches(_ other: Self) -> Bool {
        guard role == other.role, identifier == other.identifier,
              abs(frame.minX - other.frame.minX) <= 3, abs(frame.minY - other.frame.minY) <= 3,
              abs(frame.width - other.frame.width) <= 3, abs(frame.height - other.frame.height) <= 3
        else { return false }
        if let identifier, !identifier.isEmpty { return true }
        guard let parent, let next = other.parent else { return false }
        return CFEqual(parent, next)
    }
}
