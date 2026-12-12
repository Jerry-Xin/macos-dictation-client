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

    func withInsertedText(_ text: String) -> DictatedCorrectionSpan? {
        DictatedCorrectionSpan(insertedText: text, in: fullDraft(containing: text), at: prefix.count)
    }

    /// An AX attachment or a trailing editor paragraph may disappear on the next edit.
    /// Never relax a boundary containing visible text from before dictation.
    func observationBounds() -> DictatedCorrectionSpan {
        let left = String(decoding: prefix, as: UTF16.self)
        let right = String(decoding: suffix, as: UTF16.self)
        let leading = correctionText(left).isEmpty ? "" : left
        let trailing = correctionText(right).isEmpty ? "" : right
        return DictatedCorrectionSpan(inserting: insertedText, into: leading + trailing,
                                      at: leading.utf16.count) ?? self
    }

    /// Stitch only insertions in the original dictated region. Keep the transcript
    /// before any manual corrections as the comparison baseline, even after more Fn cycles.
    func extending(with next: DictatedCorrectionSpan, before: String) -> DictatedCorrectionSpan? {
        guard next.fullDraft(containing: "") == before,
              next.prefix.starts(with: prefix), next.suffix.reversed().starts(with: suffix.reversed()),
              let current = editedText(in: before), !correctionText(current).isEmpty else { return nil }

        let left = next.prefix.dropFirst(prefix.count)
        let right = next.suffix.dropLast(suffix.count)
        let original = insertedText.utf16
        let offset: Int
        // A prior edit can change the length of the first segment. Resolve the
        // insertion from the unchanged side, or decline an ambiguous middle edit.
        if right.isEmpty { offset = original.count }
        else if left.isEmpty { offset = 0 }
        else {
            let matchesLeft = original.starts(with: left)
            let matchesRight = original.reversed().starts(with: right.reversed())
            guard matchesLeft || matchesRight,
                  !(matchesLeft && matchesRight && left.count + right.count != original.count) else { return nil }
            offset = matchesLeft ? left.count : original.count - right.count
        }
        guard let addition = DictatedCorrectionSpan(inserting: next.insertedText, into: insertedText, at: offset)
        else { return nil }
        let combined = addition.fullDraft(containing: next.insertedText)
        guard combined.utf16.count <= 4_000 else { return nil }
        return withInsertedText(combined)
    }

    func submittedEdit(_ draft: String?) -> String? {
        guard let draft else { return nil }
        let edited = correctionText(draft)
        // The model may recognize a correction that the local tokenizer cannot.
        // Eligibility for a dictionary entry is evaluated *after* submission.
        guard !edited.isEmpty, edited != correctionText(insertedText) else { return nil }
        return edited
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

private let correctionPadding = CharacterSet.whitespacesAndNewlines
    .union(CharacterSet(charactersIn: "\u{200B}\u{2060}\u{FEFF}\u{FFFC}"))

private func correctionText(_ value: String) -> String {
    value.trimmingCharacters(in: correctionPadding)
}

struct CorrectionDraftState {
    enum Readback: String {
        case empty, outsideSpan = "outside_span", baselineMismatch = "baseline_mismatch"
        case original, edited
    }

    enum RecentSnapshot: String {
        case missing, afterEvent = "after_event", beforeLastEdit = "before_last_edit", stale, available
    }

    let span: DictatedCorrectionSpan
    private(set) var awaitingPasteReadback: Bool
    private(set) var readback: Readback = .empty
    private var latest: (text: String, time: TimeInterval)?
    private var lastEditInputAt: TimeInterval = 0
    private var clearedAt: TimeInterval?

    init(span: DictatedCorrectionSpan, awaitingPasteReadback: Bool) {
        self.span = span
        self.awaitingPasteReadback = awaitingPasteReadback
    }

    mutating func noteEditInput(at time: TimeInterval) {
        lastEditInputAt = time
    }

    func continuation(matching contents: String) -> DictatedCorrectionSpan? {
        guard !awaitingPasteReadback, let current = span.editedText(in: contents),
              !correctionText(current).isEmpty else { return nil }
        if let latest {
            guard readback == .original || readback == .edited,
                  correctionText(current) == correctionText(latest.text) else { return nil }
        } else if current != span.insertedText {
            return nil
        }
        return span
    }

    // Keep a short grace period for a Return callback queued behind the AX
    // clear. A later message typed into the same empty field is a new draft.
    func clearedWithoutSubmission(at time: TimeInterval) -> Bool {
        guard let clearedAt else { return false }
        return time - clearedAt > 0.4
    }

    @discardableResult
    mutating func observe(_ contents: String, at time: TimeInterval) -> String? {
        // A submit event can clear the field before its observation callback.
        // Keep the last near-in-time read for that event.
        guard !contents.isEmpty else {
            if latest != nil, clearedAt == nil { clearedAt = time }
            readback = .empty
            return nil
        }
        clearedAt = nil
        guard let edited = span.editedText(in: contents) else {
            latest = nil
            readback = .outsideSpan
            return nil
        }
        guard !awaitingPasteReadback || span.matchesDelayedBaseline(contents, mayContainUserEdit: lastEditInputAt > 0)
        else {
            latest = nil
            readback = .baselineMismatch
            return nil
        }
        awaitingPasteReadback = false
        latest = (edited, time)
        readback = edited == span.insertedText ? .original : .edited
        return edited
    }

    func recentDraft(before time: TimeInterval) -> String? {
        recentSnapshotStatus(before: time) == .available ? latest?.text : nil
    }

    func recentSnapshotStatus(before time: TimeInterval) -> RecentSnapshot {
        guard let latest else { return .missing }
        guard latest.time >= lastEditInputAt else { return .beforeLastEdit }
        guard time >= latest.time else { return .afterEvent }
        return time - latest.time <= 0.4 ? .available : .stale
    }
}

struct CorrectionEditorRead {
    enum Failure: String {
        case ownerUnavailable = "owner_unavailable", permissionDenied = "permission_denied", secure = "secure_input"
        case differentApplication = "different_application", focusUnavailable = "focus_unavailable"
        case differentWindow = "different_window", differentField = "different_field"
        case editorIneligible = "editor_ineligible", textUnavailable = "text_unavailable"
    }

    let text: String?
    let status: String

    init(text: String, placeholder: String? = nil) {
        let visible = correctionText(text)
        if visible.isEmpty {
            self.text = ""
            status = text.isEmpty ? "empty" : "empty_padding"
        } else if let placeholder, correctionText(placeholder) == visible {
            self.text = ""
            status = "empty_placeholder"
        } else {
            self.text = text
            status = "nonempty"
        }
    }

    init(failure: Failure) {
        text = nil
        status = failure.rawValue
    }

    var canUseRecentDraft: Bool {
        text == "" || status == Failure.textUnavailable.rawValue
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
        case enter, clickSend = "click_send", clickSearch = "click_search"
    }

    private struct DraftCapture {
        enum Source: String {
            case fresh = "fresh_ax_read", snapshot = "recent_snapshot"
            case pending = "previous_attempt", unavailable
        }

        let text: String?
        let source: Source
        let readStatus: String
        let snapshotStatus: String
    }

    private struct Click {
        let button: SubmitButton
        let timestamp: TimeInterval
        let capture: DraftCapture
        let searchOrigin: URL?
    }

    private struct PendingSubmission {
        let attempt: Int
        let started: TimeInterval
        let deadline: TimeInterval
        let draft: String?
        let correctedText: String?
        let searchOrigin: URL?
        var lastRead: String?
    }

    private let pid: pid_t
    private let span: DictatedCorrectionSpan
    private let readDraft: (AXUIElement?) -> CorrectionEditorRead
    private let readSubmittedDraft: () -> CorrectionEditorRead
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
    private var submissionCount = 0
    private var lastSampleStatus: String?

    init(
        anchorID: UUID,
        pid: pid_t,
        span: DictatedCorrectionSpan,
        awaitingPasteReadback: Bool,
        readDraft: @escaping (AXUIElement?) -> CorrectionEditorRead,
        readSubmittedDraft: @escaping () -> CorrectionEditorRead,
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
        logger.notice("observation armed anchor=\(self.anchorID, privacy: .public) awaiting_readback=\(self.draft.awaitingPasteReadback, privacy: .public)")
        return true
    }

    func continuation(matching contents: String) -> DictatedCorrectionSpan? {
        guard monitor != nil, pending == nil, click == nil,
              ProcessInfo.processInfo.systemUptime <= expiry else { return nil }
        return draft.continuation(matching: contents)
    }

    func stop(reason: String = "scope closed") {
        guard let monitor else { return }
        logger.notice("observation ended: \(reason, privacy: .public) anchor=\(self.anchorID, privacy: .public) attempts=\(self.submissionCount, privacy: .public) last_sample=\(self.lastSampleStatus ?? "none", privacy: .public)")
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        timer?.invalidate()
        timer = nil
        click = nil
        endAttempt("observation_ended")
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

        if draft.clearedWithoutSubmission(at: now) {
            stop(reason: "editor cleared without submit event")
            return
        }
        let read = readDraft(nil)
        if let contents = read.text { observeDraft(contents, at: now) }
        let status = read.text == nil ? read.status : draft.readback.rawValue
        if lastSampleStatus != status {
            lastSampleStatus = status
            logger.notice("draft sample anchor=\(self.anchorID, privacy: .public) status=\(status, privacy: .public)")
        }
        if keyboardSearch { searchPageAtSample = readPageState(true).url }
    }

    private func checkSubmission(_ submission: PendingSubmission, now: TimeInterval) {
        guard now <= submission.deadline else {
            // Return can confirm an IME selection or insert a newline. Resume
            // watching the original editor if the app never submitted it.
            endAttempt("unconfirmed", at: now)
            return
        }
        let page = readPageState(submission.searchOrigin != nil)
        guard page.sameWindow else {
            endAttempt("different_window")
            return
        }
        if let corrected = submission.correctedText, let origin = submission.searchOrigin,
           let destination = page.url,
           confirmsSubmittedSearch(span.fullDraft(containing: corrected), from: origin, to: destination) {
            finish(corrected, evidence: "search navigation")
            return
        }
        let read = readSubmittedDraft()
        if submission.lastRead != read.status {
            pending?.lastRead = read.status
            let elapsed = Int(max(0, now - submission.started) * 1_000)
            logger.notice("post-submit read anchor=\(self.anchorID, privacy: .public) attempt=\(submission.attempt, privacy: .public) status=\(read.status, privacy: .public) elapsed_ms=\(elapsed, privacy: .public)")
        }
        guard let contents = read.text else { return }
        if contents.isEmpty {
            if let corrected = submission.correctedText {
                finish(corrected, evidence: "original editor cleared")
            } else {
                endAttempt("editor_cleared_without_candidate")
                stop(reason: "submitted without an eligible edited draft")
            }
        } else if let updated = observeDraft(contents, at: now), updated != submission.draft {
            endAttempt("draft_changed_after_event")
        }
    }

    private func handle(_ event: NSEvent) {
        guard monitor != nil, mayReadOriginalApp() else { return }
        if pending == nil, click == nil, draft.clearedWithoutSubmission(at: event.timestamp) {
            stop(reason: "editor cleared without submit event")
            return
        }
        let modifiers: NSEvent.ModifierFlags = [.command, .option, .shift, .control, .function]
        let unmodified = event.modifierFlags.intersection(modifiers).isEmpty
        switch event.type {
        case .keyDown:
            let key = Int(event.keyCode)
            if unmodified, !event.isARepeat, key == kVK_Return || key == kVK_ANSI_KeypadEnter {
                let before = draftBeforeSubmission(at: event.timestamp, button: nil)
                beginSubmission(.enter, capture: before, searchOrigin: searchPageAtSample)
            } else {
                endAttempt("other_key")
                click = nil
                if key != kVK_Escape { draft.noteEditInput(at: event.timestamp) }
            }
        case .leftMouseDown:
            endAttempt("other_click")
            click = nil
            if unmodified, event.clickCount == 1, let point = event.cgEvent?.location,
               let button = submitButtonAtPoint(point) {
                let before = draftBeforeSubmission(at: event.timestamp, button: button.element)
                let origin = button.kind == .search ? readPageState(true).url : nil
                click = Click(button: button, timestamp: event.timestamp, capture: before, searchOrigin: origin)
            }
        case .leftMouseUp:
            guard let click else { return }
            self.click = nil
            guard unmodified, event.timestamp - click.timestamp <= 0.8, let point = event.cgEvent?.location,
                  click.button.frame.contains(point) else { return }
            beginSubmission(click.button.kind == .search ? .clickSearch : .clickSend,
                            capture: click.capture, searchOrigin: click.searchOrigin)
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

    private func draftBeforeSubmission(at time: TimeInterval, button: AXUIElement?) -> DraftCapture {
        let read = readDraft(button)
        if let contents = read.text, !contents.isEmpty {
            let text = observeDraft(contents, at: ProcessInfo.processInfo.systemUptime)
            return DraftCapture(text: text, source: text == nil ? .unavailable : .fresh,
                                readStatus: draft.readback.rawValue, snapshotStatus: "not_needed")
        }
        guard read.canUseRecentDraft else {
            return DraftCapture(text: nil, source: .unavailable, readStatus: read.status, snapshotStatus: "wrong_scope")
        }
        // A rapid second Return can arrive just after an IME commit. Prefer
        // the last matching read if the composer has already been cleared.
        let snapshotStatus = draft.recentSnapshotStatus(before: time).rawValue
        if let recent = draft.recentDraft(before: time) {
            return DraftCapture(text: recent, source: .snapshot, readStatus: read.status, snapshotStatus: snapshotStatus)
        }
        let prior = pending.flatMap { time <= $0.deadline ? $0.correctedText : nil }
        return DraftCapture(text: prior, source: prior == nil ? .unavailable : .pending,
                            readStatus: read.status, snapshotStatus: snapshotStatus)
    }

    private func beginSubmission(_ action: Submission, capture: DraftCapture, searchOrigin: URL?) {
        let corrected = span.submittedEdit(capture.text)
        let candidate = capture.text == nil ? "no_draft" : corrected == nil ? "unchanged" : "edited"
        let started = ProcessInfo.processInfo.systemUptime
        endAttempt("new_submit_attempt")
        submissionCount += 1
        pending = PendingSubmission(
            attempt: submissionCount, started: started, deadline: started + (searchOrigin == nil ? 1.0 : 1.7),
            draft: capture.text, correctedText: corrected, searchOrigin: searchOrigin
        )
        logger.notice("submit attempt anchor=\(self.anchorID, privacy: .public) attempt=\(self.submissionCount, privacy: .public) via=\(action.rawValue, privacy: .public) draft_source=\(capture.source.rawValue, privacy: .public) pre_submit_read=\(capture.readStatus, privacy: .public) snapshot=\(capture.snapshotStatus, privacy: .public) candidate=\(candidate, privacy: .public) search_url_available=\(searchOrigin != nil, privacy: .public)")
    }

    private func endAttempt(_ reason: String, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let pending else { return }
        self.pending = nil
        let elapsed = Int(max(0, time - pending.started) * 1_000)
        logger.notice("submit result anchor=\(self.anchorID, privacy: .public) attempt=\(pending.attempt, privacy: .public) status=\(reason, privacy: .public) last_post_submit_read=\(pending.lastRead ?? "none", privacy: .public) elapsed_ms=\(elapsed, privacy: .public)")
    }

    private func finish(_ corrected: String, evidence: String) {
        let attempt = pending?.attempt ?? submissionCount
        logger.notice("submission verified: \(evidence, privacy: .public) anchor=\(self.anchorID, privacy: .public) attempt=\(attempt, privacy: .public)")
        endAttempt("verified")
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
