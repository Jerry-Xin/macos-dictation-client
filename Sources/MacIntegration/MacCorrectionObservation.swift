import AppKit
import ApplicationServices
import Carbon
import DictationContracts
import OSLog

/// Maps edits to the inserted segment. Existing text before and after it must stay intact.
struct DictatedCorrectionSpan {
    let insertedText: String
    private let prefix: [UInt16]
    private let suffix: [UInt16]

    init?(insertedText: String, in baseline: String, at offset: Int) {
        let inserted = Array(insertedText.utf16)
        let contents = Array(baseline.utf16)
        guard !inserted.isEmpty, offset >= 0, offset <= contents.count,
              inserted.count <= contents.count - offset,
              contents[offset..<(offset + inserted.count)].elementsEqual(inserted)
        else { return nil }
        self.insertedText = insertedText
        prefix = Array(contents.prefix(offset))
        suffix = Array(contents.dropFirst(offset + inserted.count))
    }

    init?(inserting text: String, into contents: String, at offset: Int) {
        let buffer = Array(contents.utf16)
        guard !text.isEmpty, (0...buffer.count).contains(offset) else { return nil }
        // Refuse a caret that bisects a grapheme, including a surrogate pair.
        let index = contents.utf16.index(contents.utf16.startIndex, offsetBy: offset)
        guard String.Index(index, within: contents) != nil else { return nil }
        insertedText = text
        prefix = Array(buffer.prefix(offset))
        suffix = Array(buffer.dropFirst(offset))
    }

    func editedText(in contents: String) -> String? {
        let value = Array(contents.utf16)
        guard value.count >= prefix.count + suffix.count,
              value.prefix(prefix.count).elementsEqual(prefix),
              value.suffix(suffix.count).elementsEqual(suffix)
        else { return nil }
        let middle = value[prefix.count..<(value.count - suffix.count)]
        return String(decoding: middle, as: UTF16.self)
    }

    func fullDraft(containing editedText: String) -> String {
        var contents = prefix
        contents.append(contentsOf: editedText.utf16)
        contents.append(contentsOf: suffix)
        return String(decoding: contents, as: UTF16.self)
    }

    func matchesDelayedBaseline(_ draft: String, mayContainUserEdit: Bool) -> Bool {
        guard let edited = editedText(in: draft) else { return false }
        if edited == insertedText { return true }
        // An edit can arrive before the AX renderer exposes the original paste.
        // Require independent evidence from the same draft around the edited term.
        guard mayContainUserEdit,
              DictionaryCorrection.learnedTerm(original: insertedText, edited: edited) != nil else { return false }
        if edited.lowercased() == insertedText.lowercased() { return true }
        let head = zip(insertedText, edited).prefix { $0 == $1 }.count
        let tail = zip(insertedText.dropFirst(head).reversed(), edited.dropFirst(head).reversed())
            .prefix { $0 == $1 }.count
        return head + tail >= 10
    }
}

enum CorrectionSubmitKind: Equatable {
    case send, search
}

func confirmsSubmittedSearch(_ text: String, from previous: URL, to current: URL) -> Bool {
    guard previous != current, let scheme = previous.scheme?.lowercased(), ["http", "https"].contains(scheme),
          current.scheme?.lowercased() == scheme, let host = previous.host?.lowercased(),
          current.host?.lowercased() == host, previous.port == current.port else { return false }
    let expected = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !expected.isEmpty else { return false }
    func hasQuery(_ url: URL) -> Bool {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems ?? []
        return items.contains { item in
            ["q", "query", "search", "search_query"].contains(item.name.lowercased())
                && item.value?.replacingOccurrences(of: "+", with: " ").removingPercentEncoding == expected
        }
    }
    return !hasQuery(previous) && hasQuery(current)
}

@MainActor
final class MacCorrectionObservation {
    struct SubmitButton {
        let element: AXUIElement
        let frame: CGRect
        let kind: CorrectionSubmitKind
    }

    private enum Submission {
        case enter
        case click(SubmitButton)

        var button: AXUIElement? {
            if case .click(let button) = self { return button.element }
            return nil
        }
    }

    private struct Click {
        let button: SubmitButton
        let timestamp: TimeInterval
        let draft: String?
        let searchOrigin: URL?
    }

    private struct PendingSubmission {
        let action: Submission
        let deadline: TimeInterval
        let correctedText: String
        let searchOrigin: URL?
    }

    private let pid: pid_t
    private let span: DictatedCorrectionSpan
    private let readDraft: (AXUIElement?) -> String?
    private let submitButtonAtPoint: (CGPoint) -> SubmitButton?
    private let readPageState: (_ includeURL: Bool) -> (sameWindow: Bool, url: URL?)
    private let keyboardSearch: Bool
    private let onCorrection: (String, String) -> Void
    private let onEnd: (MacCorrectionObservation) -> Void
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "correction")
    private let anchorID: String
    private let expiry: TimeInterval
    private var baselineDeadline: TimeInterval?
    private var sawNonemptyDraft = false
    private var monitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var timer: Timer?
    private var observedText: String
    private var changedAt: TimeInterval = 0
    private var lastEditInputAt: TimeInterval = 0
    private var searchPageAtSample: URL?
    private var click: Click?
    private var pending: PendingSubmission?

    init(
        anchorID: UUID,
        pid: pid_t,
        span: DictatedCorrectionSpan,
        awaitingPasteReadback: Bool,
        readDraft: @escaping (AXUIElement?) -> String?,
        submitButtonAtPoint: @escaping (CGPoint) -> SubmitButton?,
        keyboardSearch: Bool,
        readPageState: @escaping (Bool) -> (sameWindow: Bool, url: URL?),
        onCorrection: @escaping (String, String) -> Void,
        onEnd: @escaping (MacCorrectionObservation) -> Void
    ) {
        self.anchorID = anchorID.uuidString
        self.pid = pid
        self.span = span
        self.readDraft = readDraft
        self.submitButtonAtPoint = submitButtonAtPoint
        self.keyboardSearch = keyboardSearch
        self.readPageState = readPageState
        self.onCorrection = onCorrection
        self.onEnd = onEnd
        observedText = span.insertedText
        let now = ProcessInfo.processInfo.systemUptime
        expiry = now + 45
        if awaitingPasteReadback { baselineDeadline = now + 3 }
    }

    func start() -> Bool {
        guard let monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .leftMouseUp],
            handler: { [weak self] event in MainActor.assumeIsolated { self?.handle(event) } }
        ) else {
            logger.notice("observation skipped: system event monitor unavailable anchor=\(self.anchorID, privacy: .public)")
            return false
        }
        self.monitor = monitor
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self else { return }
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if application?.processIdentifier != self.pid { self.stop(reason: "foreground app changed") }
            }
        }
        let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        logger.info("observation armed anchor=\(self.anchorID, privacy: .public) awaiting_readback=\(self.baselineDeadline != nil, privacy: .public)")
        return true
    }

    func stop(reason: String = "scope closed") {
        guard let monitor else { return }
        logger.info("observation ended: \(reason, privacy: .public) anchor=\(self.anchorID, privacy: .public)")
        NSEvent.removeMonitor(monitor)
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        self.monitor = nil
        activationObserver = nil
        timer?.invalidate()
        timer = nil
        click = nil
        pending = nil
        searchPageAtSample = nil
        observedText = ""
        onEnd(self)
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        timer?.invalidate()
    }

    private func sample() {
        guard monitor != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now <= expiry else {
            stop(reason: "expired")
            return
        }
        guard sameForegroundApp() else {
            stop(reason: "foreground or permission changed")
            return
        }

        if let deadline = baselineDeadline {
            if now > deadline {
                stop(reason: sawNonemptyDraft ? "paste readback did not match dictated span" : "original editor reported no readable draft")
            } else if !readPageState(false).sameWindow {
                stop(reason: "paste readback window changed")
            } else if let contents = readDraft(nil), !contents.isEmpty {
                sawNonemptyDraft = true
                if span.matchesDelayedBaseline(contents, mayContainUserEdit: lastEditInputAt > 0),
                   let edited = span.editedText(in: contents) {
                    baselineDeadline = nil
                    observedText = edited
                    if edited != span.insertedText { changedAt = now }
                    logger.notice("acknowledged paste readback verified anchor=\(self.anchorID, privacy: .public)")
                }
            }
            return
        }

        if let pending {
            guard now <= pending.deadline else {
                stop(reason: "submission unconfirmed")
                return
            }
            let page = readPageState(pending.searchOrigin != nil)
            guard page.sameWindow else {
                stop(reason: "submission window changed")
                return
            }
            if let origin = pending.searchOrigin, let destination = page.url,
               confirmsSubmittedSearch(span.fullDraft(containing: pending.correctedText), from: origin, to: destination) {
                finish(pending, evidence: "search navigation")
            } else if readDraft(pending.action.button)?.isEmpty == true {
                finish(pending, evidence: "original editor cleared")
            }
            return
        }

        if let click {
            // The pointer can focus the button before its mouse-up activates it.
            if now - click.timestamp > 0.8 { stop(reason: "submit click expired") }
            return
        }

        guard let contents = readDraft(nil), !contents.isEmpty,
              let revised = span.editedText(in: contents) else {
            stop(reason: "original editor or dictated span changed outside bounds")
            return
        }
        if revised != observedText {
            observedText = revised
            changedAt = now
        }
        if keyboardSearch { searchPageAtSample = readPageState(true).url }
    }

    private func handle(_ event: NSEvent) {
        guard monitor != nil, sameForegroundApp() else {
            stop(reason: "foreground or permission changed")
            return
        }
        let modifiers: NSEvent.ModifierFlags = [.command, .option, .shift, .control, .function]
        let unmodified = event.modifierFlags.intersection(modifiers).isEmpty
        switch event.type {
        case .keyDown:
            let key = Int(event.keyCode)
            if pending != nil || click != nil || key == kVK_Escape {
                stop(reason: "additional input or Escape")
            } else if unmodified, !event.isARepeat, key == kVK_Return || key == kVK_ANSI_KeypadEnter {
                guard baselineDeadline == nil else {
                    stop(reason: "submitted before paste readback")
                    return
                }
                beginSubmission(.enter, at: event.timestamp, searchOrigin: searchPageAtSample)
            } else {
                // Track only the timing of possible edits. Never inspect typed characters.
                lastEditInputAt = event.timestamp
            }
        case .leftMouseDown:
            if pending != nil || click != nil {
                stop(reason: "additional click")
            } else if unmodified, event.clickCount == 1, let point = event.cgEvent?.location,
                      let button = submitButtonAtPoint(point) {
                let contents = readDraft(button.element)
                if baselineDeadline != nil {
                    guard let contents,
                          span.matchesDelayedBaseline(contents, mayContainUserEdit: lastEditInputAt > 0) else {
                        stop(reason: "submit control clicked before paste readback")
                        return
                    }
                    baselineDeadline = nil
                }
                let draft = contents.flatMap { span.editedText(in: $0) }
                let origin = button.kind == .search ? readPageState(true).url : nil
                click = Click(button: button, timestamp: event.timestamp, draft: draft, searchOrigin: origin)
            }
        case .leftMouseUp:
            guard let click else { return }
            self.click = nil
            guard unmodified, event.timestamp - click.timestamp <= 0.8, let point = event.cgEvent?.location,
                  click.button.frame.contains(point) else {
                stop(reason: "click was not released on submit control")
                return
            }
            beginSubmission(.click(click.button), at: click.timestamp,
                            knownDraft: click.draft, searchOrigin: click.searchOrigin)
        default: break
        }
    }

    private func beginSubmission(
        _ action: Submission, at timestamp: TimeInterval, knownDraft: String? = nil, searchOrigin: URL?
    ) {
        let corrected = knownDraft ?? observedText
        let trimmed = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard knownDraft != nil || (changedAt > lastEditInputAt && changedAt <= timestamp),
              !trimmed.isEmpty, trimmed != span.insertedText.trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            stop(reason: "submission had no current edited draft")
            return
        }
        pending = PendingSubmission(
            action: action, deadline: ProcessInfo.processInfo.systemUptime + (searchOrigin == nil ? 1.0 : 1.7),
            correctedText: corrected, searchOrigin: searchOrigin
        )
        logger.info("submission candidate observed anchor=\(self.anchorID, privacy: .public)")
    }

    private func finish(_ submission: PendingSubmission, evidence: String) {
        let finalText = submission.correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
        logger.info("submission verified: \(evidence, privacy: .public) anchor=\(self.anchorID, privacy: .public)")
        stop(reason: "submission verified")
        onCorrection(span.insertedText, finalText)
    }

    private func sameForegroundApp() -> Bool {
        AXIsProcessTrusted() && !IsSecureEventInputEnabled()
            && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }
}
