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

struct CorrectionDraftState {
    let span: DictatedCorrectionSpan
    private(set) var awaitingPasteReadback: Bool
    private var latest: (text: String, time: TimeInterval)?
    private var lastEditInputAt: TimeInterval = 0

    init(span: DictatedCorrectionSpan, awaitingPasteReadback: Bool) {
        self.span = span
        self.awaitingPasteReadback = awaitingPasteReadback
    }

    mutating func noteEditInput(at time: TimeInterval) {
        lastEditInputAt = time
    }

    @discardableResult
    mutating func observe(_ contents: String, at time: TimeInterval) -> String? {
        // A submit event can clear the field before its observation callback.
        // Keep the last near-in-time read for that event.
        guard !contents.isEmpty else { return nil }
        guard let edited = span.editedText(in: contents),
              !awaitingPasteReadback || span.matchesDelayedBaseline(contents, mayContainUserEdit: lastEditInputAt > 0)
        else {
            latest = nil
            return nil
        }
        awaitingPasteReadback = false
        latest = (edited, time)
        return edited
    }

    func recentDraft(before time: TimeInterval) -> String? {
        guard let latest, latest.time >= lastEditInputAt,
              time >= latest.time, time - latest.time <= 0.4 else { return nil }
        return latest.text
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

    private enum Submission: String {
        case enter, click
    }

    private struct Click {
        let button: SubmitButton
        let timestamp: TimeInterval
        let draft: String?
        let searchOrigin: URL?
    }

    private struct PendingSubmission {
        let deadline: TimeInterval
        let draft: String?
        let correctedText: String?
        let searchOrigin: URL?
    }

    private let pid: pid_t
    private let span: DictatedCorrectionSpan
    private let readDraft: (AXUIElement?) -> String?
    private let readSubmittedDraft: () -> String?
    private let submitButtonAtPoint: (CGPoint) -> SubmitButton?
    private let readPageState: (_ includeURL: Bool) -> (sameWindow: Bool, url: URL?)
    private let keyboardSearch: Bool
    private let onCorrection: (String, String) -> Void
    private let onEnd: (MacCorrectionObservation) -> Void
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "correction")
    private let anchorID: String
    private let expiry: TimeInterval
    private var monitor: Any?
    private var timer: Timer?
    private var draft: CorrectionDraftState
    private var foregroundPaused = false
    private var sawNonemptyDraft = false
    private var searchPageAtSample: URL?
    private var click: Click?
    private var pending: PendingSubmission?

    init(
        anchorID: UUID,
        pid: pid_t,
        span: DictatedCorrectionSpan,
        awaitingPasteReadback: Bool,
        readDraft: @escaping (AXUIElement?) -> String?,
        readSubmittedDraft: @escaping () -> String?,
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
        self.readSubmittedDraft = readSubmittedDraft
        self.submitButtonAtPoint = submitButtonAtPoint
        self.keyboardSearch = keyboardSearch
        self.readPageState = readPageState
        self.onCorrection = onCorrection
        self.onEnd = onEnd
        draft = CorrectionDraftState(span: span, awaitingPasteReadback: awaitingPasteReadback)
        expiry = ProcessInfo.processInfo.systemUptime + 45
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
        let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        logger.info("observation armed anchor=\(self.anchorID, privacy: .public) awaiting_readback=\(self.draft.awaitingPasteReadback, privacy: .public)")
        return true
    }

    func stop(reason: String = "scope closed") {
        guard let monitor else { return }
        logger.info("observation ended: \(reason, privacy: .public) anchor=\(self.anchorID, privacy: .public)")
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        timer?.invalidate()
        timer = nil
        click = nil
        pending = nil
        searchPageAtSample = nil
        onEnd(self)
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        timer?.invalidate()
    }

    private func sample() {
        guard monitor != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now <= expiry else {
            let reason = draft.awaitingPasteReadback
                ? (sawNonemptyDraft ? "paste readback did not match dictated span" : "original editor reported no readable draft")
                : "expired"
            stop(reason: reason)
            return
        }
        guard mayReadOriginalApp() else { return }

        if let pending {
            checkSubmission(pending, now: now)
            return
        }
        if let click {
            if now - click.timestamp > 0.8 { self.click = nil }
            return
        }

        if let contents = readDraft(nil) { observeDraft(contents, at: now) }
        if keyboardSearch { searchPageAtSample = readPageState(true).url }
    }

    private func checkSubmission(_ submission: PendingSubmission, now: TimeInterval) {
        guard now <= submission.deadline else {
            // Return can confirm an IME selection or insert a newline. Resume
            // watching the original editor if the app never submitted it.
            pending = nil
            logger.info("submit attempt unconfirmed; observing again anchor=\(self.anchorID, privacy: .public)")
            return
        }
        let page = readPageState(submission.searchOrigin != nil)
        guard page.sameWindow else {
            pending = nil
            return
        }
        if let corrected = submission.correctedText, let origin = submission.searchOrigin,
           let destination = page.url,
           confirmsSubmittedSearch(span.fullDraft(containing: corrected), from: origin, to: destination) {
            finish(corrected, evidence: "search navigation")
            return
        }
        guard let contents = readSubmittedDraft() else { return }
        if contents.isEmpty {
            if let corrected = submission.correctedText {
                finish(corrected, evidence: "original editor cleared")
            } else {
                stop(reason: "submitted without an eligible edited draft")
            }
        } else if let updated = observeDraft(contents, at: now), updated != submission.draft {
            pending = nil
        }
    }

    private func handle(_ event: NSEvent) {
        guard monitor != nil, mayReadOriginalApp() else { return }
        let modifiers: NSEvent.ModifierFlags = [.command, .option, .shift, .control, .function]
        let unmodified = event.modifierFlags.intersection(modifiers).isEmpty
        switch event.type {
        case .keyDown:
            let key = Int(event.keyCode)
            if unmodified, !event.isARepeat, key == kVK_Return || key == kVK_ANSI_KeypadEnter {
                let before = draftBeforeSubmission(at: event.timestamp, button: nil)
                beginSubmission(.enter, draft: before, searchOrigin: searchPageAtSample)
            } else {
                pending = nil
                click = nil
                if key != kVK_Escape { draft.noteEditInput(at: event.timestamp) }
            }
        case .leftMouseDown:
            pending = nil
            click = nil
            if unmodified, event.clickCount == 1, let point = event.cgEvent?.location,
               let button = submitButtonAtPoint(point) {
                let before = draftBeforeSubmission(at: event.timestamp, button: button.element)
                let origin = button.kind == .search ? readPageState(true).url : nil
                click = Click(button: button, timestamp: event.timestamp, draft: before, searchOrigin: origin)
            }
        case .leftMouseUp:
            guard let click else { return }
            self.click = nil
            guard unmodified, event.timestamp - click.timestamp <= 0.8, let point = event.cgEvent?.location,
                  click.button.frame.contains(point) else { return }
            beginSubmission(.click, draft: click.draft, searchOrigin: click.searchOrigin)
        default: break
        }
    }

    @discardableResult
    private func observeDraft(_ contents: String, at time: TimeInterval) -> String? {
        let wasAwaiting = draft.awaitingPasteReadback
        if !contents.isEmpty { sawNonemptyDraft = true }
        let result = draft.observe(contents, at: time)
        if wasAwaiting, result != nil {
            logger.notice("acknowledged paste readback verified anchor=\(self.anchorID, privacy: .public)")
        }
        return result
    }

    private func draftBeforeSubmission(at time: TimeInterval, button: AXUIElement?) -> String? {
        if let contents = readDraft(button), !contents.isEmpty {
            return observeDraft(contents, at: ProcessInfo.processInfo.systemUptime)
        }
        // A rapid second Return can arrive just after an IME commit. Prefer
        // the last matching read if the composer has already been cleared.
        if let recent = draft.recentDraft(before: time) { return recent }
        return pending.flatMap { time <= $0.deadline ? $0.correctedText : nil }
    }

    private func beginSubmission(_ action: Submission, draft: String?, searchOrigin: URL?) {
        let trimmed = draft?.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = span.insertedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let corrected = trimmed.flatMap {
            DictionaryCorrection.learnedTerm(original: original, edited: $0) == nil ? nil : $0
        }
        pending = PendingSubmission(
            deadline: ProcessInfo.processInfo.systemUptime + (searchOrigin == nil ? 1.0 : 1.7),
            draft: draft, correctedText: corrected, searchOrigin: searchOrigin
        )
        logger.info("submit attempt anchor=\(self.anchorID, privacy: .public) via=\(action.rawValue, privacy: .public) eligible_draft=\(corrected != nil, privacy: .public)")
    }

    private func finish(_ corrected: String, evidence: String) {
        logger.notice("submission verified: \(evidence, privacy: .public) anchor=\(self.anchorID, privacy: .public)")
        stop(reason: "submission verified")
        onCorrection(span.insertedText, corrected)
    }

    private func mayReadOriginalApp() -> Bool {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else {
            stop(reason: "secure input or permission changed")
            return false
        }
        let isOriginal = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        if foregroundPaused == isOriginal {
            foregroundPaused = !isOriginal
            let status = isOriginal ? "resumed" : "paused"
            logger.info("correction observation \(status, privacy: .public) anchor=\(self.anchorID, privacy: .public)")
        }
        if !isOriginal { click = nil }
        return isOriginal
    }
}
