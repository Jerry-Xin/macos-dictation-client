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

    var utf16PrefixCount: Int { prefix.count }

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

    /// An unchanged draft is valid evidence for history. Padding introduced by
    /// the editor must not turn a direct submission into a dictionary edit.
    func submittedText(_ draft: String?) -> String? {
        guard let draft else { return nil }
        let visible = correctionText(draft)
        guard !visible.isEmpty else { return nil }
        return visible == correctionText(insertedText) ? insertedText : visible
    }

    func submittedEdit(_ draft: String?) -> String? {
        guard let value = submittedText(draft), value != insertedText else { return nil }
        return value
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

private func sharedAffixCharacters(_ lhs: String, _ rhs: String) -> Int {
    let head = zip(lhs, rhs).prefix { $0 == $1 }.count
    let tail = zip(lhs.dropFirst(head).reversed(), rhs.dropFirst(head).reversed())
        .prefix { $0 == $1 }.count
    return head + tail
}

/// Counts shared unchanged characters even when edits touch both the start (e.g. prepending `@mention`)
/// and the end (e.g. appending a sentence) of a dictated draft.
private func sharedDraftCharacters(_ lhs: String, _ rhs: String) -> Int {
    let affix = sharedAffixCharacters(lhs, rhs)
    if affix >= 10 { return affix }
    let old = Array(lhs), new = Array(rhs)
    guard max(old.count, new.count) <= 8_000 else { return affix }
    let start = zip(old, new).prefix { $0 == $1 }.count
    let tail = zip(old.dropFirst(start).reversed(), new.dropFirst(start).reversed()).prefix { $0 == $1 }.count
    let oldMid = Array(old[start..<(old.count - tail)])
    let newMid = Array(new[start..<(new.count - tail)])
    guard max(oldMid.count, newMid.count) <= 2_500 else { return affix }
    let diff = newMid.difference(from: oldMid)
    var removed = 0
    for change in diff {
        if case .remove = change { removed += 1 }
    }
    return start + tail + max(0, oldMid.count - removed)
}

/// IDs follow recording order even when the user inserts at the beginning
/// of an earlier segment. The combined span keeps text in editor order.
struct ObservedDictation {
    let span: DictatedCorrectionSpan
    let anchorIDs: [UUID]

    init(insertion: DictatedCorrectionSpan, id: UUID, prior: Self? = nil, before: String? = nil) {
        if let prior, let before, let joined = prior.span.extending(with: insertion, before: before) {
            span = joined
            anchorIDs = prior.anchorIDs + [id]
        } else {
            span = insertion.observationBounds()
            anchorIDs = [id]
        }
    }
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
    private(set) var clearedAt: TimeInterval?
    private let readbackSpan: DictatedCorrectionSpan

    init(span: DictatedCorrectionSpan, awaitingPasteReadback: Bool, readbackSpan: DictatedCorrectionSpan? = nil) {
        self.span = span
        self.awaitingPasteReadback = awaitingPasteReadback
        // Earlier segments may already be edited. Verify only the latest
        // delayed paste against its actual pre-insertion surroundings.
        self.readbackSpan = readbackSpan ?? span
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
        // A clear followed by new content belongs to a different draft,
        // even if this happens during the brief AX callback grace period.
        guard clearedAt == nil, let edited = span.editedText(in: contents),
              !correctionText(edited).isEmpty else {
            latest = nil
            readback = .outsideSpan
            return nil
        }
        guard !awaitingPasteReadback || readbackSpan.matchesDelayedBaseline(contents, mayContainUserEdit: lastEditInputAt > 0)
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

    func snapshotAgeMS(at time: TimeInterval) -> Int {
        guard let latest else { return -1 }
        return Int((time - latest.time) * 1000)
    }

    func canResume(_ contents: String, rebuiltEditor: Bool = false) -> Bool {
        guard !awaitingPasteReadback, clearedAt == nil, let latest,
              let current = span.editedText(in: contents), !correctionText(current).isEmpty else { return false }
        let previous = correctionText(latest.text)
        let candidate = correctionText(current)
        if candidate == previous || candidate.lowercased() == previous.lowercased() { return true }
        guard !CorrectionEdit.containsLikelyCredential(latest.text),
              !CorrectionEdit.containsLikelyCredential(current) else { return false }
        let shared = sharedDraftCharacters(previous, candidate)
        guard CorrectionEdit(original: latest.text, edited: current) != nil || shared >= 10 else { return false }
        if rebuiltEditor {
            return shared >= 10
        }
        if DictionaryCorrection.learnedTerm(original: latest.text, edited: current) != nil, shared >= 2 {
            return true
        }
        return shared >= min(10, max(3, min(previous.count, candidate.count) / 2))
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
        case temporaryFocus = "temporary_focus"
        case editorIneligible = "editor_ineligible", textUnavailable = "text_unavailable"
    }

    let text: String?
    let status: String
    let caretAtStart: Bool

    init(text: String, placeholder: String? = nil, caretAtStart: Bool = false) {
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
        self.caretAtStart = caretAtStart
    }

    init(failure: Failure) {
        text = nil
        status = failure.rawValue
        caretAtStart = false
    }

    var canUseRecentDraft: Bool {
        text == "" || status == Failure.textUnavailable.rawValue
    }

    var pausesObservation: Bool {
        switch status {
        case Failure.differentApplication.rawValue,
             Failure.differentWindow.rawValue,
             Failure.differentField.rawValue,
             Failure.focusUnavailable.rawValue,
             Failure.temporaryFocus.rawValue:
            return true
        default:
            return false
        }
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

    enum Input {
        case enter, edit, cancelAttempt, mouseDown(CGPoint), mouseUp(CGPoint)
    }

    private enum Submission: String {
        case enter, send, search
    }

    private struct DraftCapture {
        enum Source: String {
            case fresh = "fresh_ax_read", snapshot = "recent_snapshot"
            case unavailable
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
        let action: Submission
        let draft: String
        let submittedText: String
        let searchOrigin: URL?
        var lastRead: String?
    }

    private let canRead: () -> Bool
    private let group: ObservedDictation
    private let readDraft: (AXUIElement?) -> CorrectionEditorRead
    private let readSubmittedDraft: () -> CorrectionEditorRead
    private let submitButtonAtPoint: (CGPoint) -> SubmitButton?
    private let readPageState: (_ includeURL: Bool) -> (sameWindow: Bool, url: URL?)
    private let keyboardSearch: Bool
    private let onSubmission: (String, String, [UUID], String) -> Void
    private let onEnd: (MacCorrectionObservation) -> Void
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "correction")
    private let anchorID: String
    private let startedAt: TimeInterval
    private let expiry: TimeInterval
    private var monitor: Any?
    private var timer: Timer?
    private var draft: CorrectionDraftState
    private var stopped = false
    private var sawNonemptyDraft = false
    private var searchPageAtSample: URL?
    private var click: Click?
    private var pending: PendingSubmission?
    private var submissionCount = 0
    private var lastSampleStatus: String?
    private var lostFocusAt: TimeInterval?

    init(
        group: ObservedDictation,
        observationSeconds: Int,
        delayedInsertion: DictatedCorrectionSpan?,
        canRead: @escaping () -> Bool,
        readDraft: @escaping (AXUIElement?) -> CorrectionEditorRead,
        readSubmittedDraft: @escaping () -> CorrectionEditorRead,
        submitButtonAtPoint: @escaping (CGPoint) -> SubmitButton?,
        keyboardSearch: Bool,
        readPageState: @escaping (Bool) -> (sameWindow: Bool, url: URL?),
        onSubmission: @escaping (String, String, [UUID], String) -> Void,
        onEnd: @escaping (MacCorrectionObservation) -> Void,
        startedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.anchorID = group.anchorIDs.last?.uuidString ?? ""
        self.group = group
        self.canRead = canRead
        self.readDraft = readDraft
        self.readSubmittedDraft = readSubmittedDraft
        self.submitButtonAtPoint = submitButtonAtPoint
        self.keyboardSearch = keyboardSearch
        self.readPageState = readPageState
        self.onSubmission = onSubmission
        self.onEnd = onEnd
        self.startedAt = startedAt
        expiry = startedAt + (observationSeconds == 45 ? 45 : 60)
        draft = CorrectionDraftState(span: group.span, awaitingPasteReadback: delayedInsertion != nil,
                                     readbackSpan: delayedInsertion)
    }

    func start() -> Bool {
        guard monitor == nil, !stopped, canRead() else { return false }
        guard let monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .leftMouseUp],
            handler: { [weak self] event in MainActor.assumeIsolated { self?.handle(event) } }
        ) else {
            logger.notice("observation skipped: system event monitor unavailable anchor=\(self.anchorID, privacy: .public)")
            return false
        }
        self.monitor = monitor
        let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample(at: ProcessInfo.processInfo.systemUptime) }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        logger.notice("observation armed anchor=\(self.anchorID, privacy: .public) awaiting_readback=\(self.draft.awaitingPasteReadback, privacy: .public)")
        // Capture a baseline immediately for very fast submit-and-clear actions.
        sample(at: ProcessInfo.processInfo.systemUptime)
        return !stopped
    }

    func acceptsRebuiltDraft(_ text: String) -> Bool {
        !stopped && pending == nil && draft.canResume(text, rebuiltEditor: true)
    }

    func continuation(matching contents: String, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ObservedDictation? {
        guard !stopped, lostFocusAt == nil, pending == nil, click == nil, now <= expiry, canRead(),
              draft.continuation(matching: contents) != nil else { return nil }
        return group
    }

    /// Locates the still-valid observed dictated span for `P1-2` 60 s no-selection follow-up voice rewrite.
    func activeImplicitSelection(
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> (span: DictatedCorrectionSpan, currentText: String, fullContents: String)? {
        guard !stopped, pending == nil, click == nil, now <= expiry, canRead() else { return nil }
        let read = readDraft(nil)
        guard !read.pausesObservation,
              let contents = read.text,
              !contents.isEmpty,
              let current = group.span.editedText(in: contents),
              !correctionText(current).isEmpty else {
            return nil
        }
        return (group.span, current, contents)
    }

    func stop(reason: String = "scope closed") {
        guard !stopped else { return }
        stopped = true
        logger.notice("observation ended: \(reason, privacy: .public) anchor=\(self.anchorID, privacy: .public) attempts=\(self.submissionCount, privacy: .public) last_sample=\(self.lastSampleStatus ?? "none", privacy: .public)")
        if let monitor { NSEvent.removeMonitor(monitor) }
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

    func sample(at now: TimeInterval) {
        guard !stopped else { return }
        // Only a submit initiated within the window may finish after expiry.
        guard now <= expiry || pending != nil else {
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
        guard let read = scopedDraft(at: now, button: nil) else { return }
        guard read.text != nil || read.canUseRecentDraft else {
            stop(reason: read.status)
            return
        }
        if let contents = read.text { observeDraft(contents, at: now) }
        guard !stopped else { return }
        let status = read.text == nil ? read.status : draft.readback.rawValue
        if lastSampleStatus != status {
            lastSampleStatus = status
            logger.notice("draft sample anchor=\(self.anchorID, privacy: .public) status=\(status, privacy: .public)")
        }
        if keyboardSearch { searchPageAtSample = readPageState(true).url }
    }

    /// While paused, no previous snapshot can be used as submission evidence.
    /// Never use the contents of an unrelated field. Only the original editor
    /// or a verified rebuilt control can provide the next nonempty read.
    private func scopedDraft(at time: TimeInterval, button: AXUIElement?) -> CorrectionEditorRead? {
        let read = readDraft(button)
        if read.pausesObservation {
            guard draft.clearedAt == nil else {
                stop(reason: "window_or_draft_lost")
                return nil
            }
            if lostFocusAt == nil {
                lostFocusAt = time
                logger.notice("focus paused anchor=\(self.anchorID, privacy: .public) reason=\(read.status, privacy: .public)")
            }
            return nil
        }
        if let since = lostFocusAt {
            if !draft.awaitingPasteReadback {
                guard let text = read.text, draft.canResume(text) else {
                    stop(reason: read.text == nil ? read.status : "unverified_resume")
                    return nil
                }
            } else if read.text == nil && !read.canUseRecentDraft {
                stop(reason: read.status)
                return nil
            }
            lostFocusAt = nil
            logger.notice("focus resumed anchor=\(self.anchorID, privacy: .public) elapsed_ms=\(Int((time - since) * 1000), privacy: .public)")
        }
        return read
    }

    private func checkSubmission(_ submission: PendingSubmission, now: TimeInterval) {
        guard now <= submission.deadline else {
            // Return can confirm an IME selection or insert a newline. Resume
            // watching the original editor if the app never submitted it.
            endAttempt("unconfirmed", at: now)
            if now > expiry { stop(reason: "expired") }
            return
        }
        let page = readPageState(submission.searchOrigin != nil)
        guard page.sameWindow else {
            endAttempt("different_window", at: now)
            return
        }
        if let origin = submission.searchOrigin, let destination = page.url, origin != destination {
            if confirmsSubmittedSearch(group.span.fullDraft(containing: submission.draft), from: origin, to: destination) {
                finish(submission, evidence: "search navigation", at: now)
            } else {
                stop(reason: "unrelated navigation")
            }
            return
        }
        let read = readSubmittedDraft()
        if submission.lastRead != read.status {
            pending?.lastRead = read.status
            let elapsed = Int(max(0, now - submission.started) * 1_000)
            logger.notice("post-submit read anchor=\(self.anchorID, privacy: .public) attempt=\(submission.attempt, privacy: .public) status=\(read.status, privacy: .public) elapsed_ms=\(elapsed, privacy: .public)")
        }
        guard let contents = read.text else {
            if read.pausesObservation {
                endAttempt(read.status, at: now)
            } else if !read.canUseRecentDraft {
                stop(reason: read.status)
            }
            return
        }
        let priorFull = group.span.fullDraft(containing: submission.draft)
        if contents.isEmpty {
            finish(submission, evidence: "original editor cleared", at: now)
        } else if Self.resetsToPlaceholder(before: priorFull, submitted: submission.submittedText,
                                           after: contents, caretAtStart: read.caretAtStart) {
            finish(submission, evidence: "original editor reset to placeholder", at: now)
        } else if let updated = observeDraft(contents, at: now), updated != submission.draft {
            endAttempt("draft_changed_after_event", at: now)
        }
    }

    /// Rich-text and Electron composers often render empty-state CSS `::before`
    /// placeholders inside `AXValue` without populating `AXPlaceholderValue`, and
    /// may swap the idle prompt for a running/queued prompt immediately on send.
    private static func resetsToPlaceholder(
        before priorFull: String, submitted: String, after contents: String, caretAtStart: Bool
    ) -> Bool {
        let before = correctionText(priorFull)
        let after = correctionText(contents)
        let target = correctionText(submitted)
        guard !before.isEmpty, !after.isEmpty, !target.isEmpty else { return false }
        guard !after.contains(target), !after.contains(before), !before.contains(after) else { return false }
        let compactBefore = String(before.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        let compactAfter = String(after.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        guard compactBefore != compactAfter, !compactAfter.contains(compactBefore) else { return false }
        if !caretAtStart, before.count <= 16,
           before.allSatisfy({ $0.isASCII && $0.isLetter }) {
            return false
        }
        let shared = sharedAffixCharacters(before, after)
        return shared <= 1 && shared * 3 < before.count
    }

    private func handle(_ event: NSEvent) {
        let modifiers: NSEvent.ModifierFlags = [.command, .option, .shift, .control, .function]
        let unmodified = event.modifierFlags.intersection(modifiers).isEmpty
        let input: Input
        switch event.type {
        case .keyDown:
            let key = Int(event.keyCode)
            if unmodified, !event.isARepeat, key == kVK_Return || key == kVK_ANSI_KeypadEnter {
                input = .enter
            } else {
                input = key == kVK_Escape ? .cancelAttempt : .edit
            }
        case .leftMouseDown:
            if unmodified, event.clickCount == 1, let point = event.cgEvent?.location {
                input = .mouseDown(point)
            } else { input = .cancelAttempt }
        case .leftMouseUp:
            if unmodified, let point = event.cgEvent?.location {
                input = .mouseUp(point)
            } else { input = .cancelAttempt }
        default: return
        }
        handle(input, at: event.timestamp)
    }

    func handle(_ input: Input, at time: TimeInterval) {
        guard !stopped, time >= startedAt, mayReadOriginalApp() else { return }
        guard time <= expiry else {
            if pending == nil { stop(reason: "expired") }
            else { stop(reason: "new input after expiry") }
            return
        }
        if let cleared = draft.clearedAt, time > cleared {
            stop(reason: "editor cleared before action")
            return
        }
        switch input {
        case .enter:
            click = nil
            let before = draftBeforeSubmission(at: time, button: nil)
            if before.readStatus == "focus_lost" {
                endAttempt("focus_lost", at: time)
                return
            }
            beginSubmission(.enter, capture: before, searchOrigin: searchPageAtSample, at: time)
        case .edit, .cancelAttempt:
            endAttempt("other_key", at: time)
            click = nil
            if case .edit = input, lostFocusAt == nil { draft.noteEditInput(at: time) }
        case .mouseDown(let point):
            endAttempt("other_click", at: time)
            click = nil
            if let button = submitButtonAtPoint(point) {
                let before = draftBeforeSubmission(at: time, button: button.element)
                guard !stopped, before.readStatus != "focus_lost" else { return }
                let origin = button.kind == .search ? readPageState(true).url : nil
                click = Click(button: button, timestamp: time, capture: before, searchOrigin: origin)
            }
        case .mouseUp(let point):
            guard let click else { return }
            self.click = nil
            guard (0...0.8).contains(time - click.timestamp), click.button.frame.contains(point) else { return }
            beginSubmission(click.button.kind == .search ? .search : .send,
                            capture: click.capture, searchOrigin: click.searchOrigin, at: time)
        }
    }

    @discardableResult
    private func observeDraft(_ contents: String, at time: TimeInterval) -> String? {
        let wasAwaiting = draft.awaitingPasteReadback
        if !contents.isEmpty { sawNonemptyDraft = true }
        let result = draft.observe(contents, at: time)
        if draft.readback == .outsideSpan, !wasAwaiting || draft.clearedAt != nil {
            stop(reason: "dictated span lost")
        }
        if wasAwaiting, result != nil {
            logger.notice("acknowledged paste readback verified anchor=\(self.anchorID, privacy: .public)")
        }
        return result
    }

    private func draftBeforeSubmission(at time: TimeInterval, button: AXUIElement?) -> DraftCapture {
        guard let read = scopedDraft(at: time, button: button) else {
            return DraftCapture(text: nil, source: .unavailable, readStatus: "focus_lost", snapshotStatus: "wrong_scope")
        }
        if let contents = read.text, !contents.isEmpty {
            let text = observeDraft(contents, at: time)
            return DraftCapture(text: text, source: text == nil ? .unavailable : .fresh,
                                readStatus: draft.readback.rawValue, snapshotStatus: "not_needed")
        }
        guard read.canUseRecentDraft else {
            stop(reason: read.status)
            return DraftCapture(text: nil, source: .unavailable, readStatus: read.status, snapshotStatus: "wrong_scope")
        }
        // A rapid second Return can arrive just after an IME commit. Prefer
        // the last matching read if the composer has already been cleared.
        let snapshotStatus = draft.recentSnapshotStatus(before: time).rawValue
        if let recent = draft.recentDraft(before: time) {
            return DraftCapture(text: recent, source: .snapshot, readStatus: read.status, snapshotStatus: snapshotStatus)
        }
        return DraftCapture(text: nil, source: .unavailable, readStatus: read.status, snapshotStatus: snapshotStatus)
    }

    private func beginSubmission(_ action: Submission, capture: DraftCapture, searchOrigin: URL?, at started: TimeInterval) {
        guard !stopped else { return }
        endAttempt("new_submit_attempt", at: started)
        guard let text = capture.text, let submitted = group.span.submittedText(text) else {
            stop(reason: "no trusted pre-submit draft")
            return
        }
        let candidate = submitted == group.span.insertedText ? "unchanged" : "edited"
        submissionCount += 1
        pending = PendingSubmission(
            attempt: submissionCount, started: started, deadline: started + (searchOrigin == nil ? 1.0 : 1.7),
            action: action, draft: text, submittedText: submitted, searchOrigin: searchOrigin
        )
        logger.notice("submit attempt anchor=\(self.anchorID, privacy: .public) attempt=\(self.submissionCount, privacy: .public) via=\(action.rawValue, privacy: .public) draft_source=\(capture.source.rawValue, privacy: .public) pre_submit_read=\(capture.readStatus, privacy: .public) snapshot=\(capture.snapshotStatus, privacy: .public) snapshot_age_ms=\(self.draft.snapshotAgeMS(at: started), privacy: .public) candidate=\(candidate, privacy: .public) search_url_available=\(searchOrigin != nil, privacy: .public)")
    }

    private func endAttempt(_ reason: String, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let pending else { return }
        self.pending = nil
        let elapsed = Int(max(0, time - pending.started) * 1_000)
        logger.notice("submit result anchor=\(self.anchorID, privacy: .public) attempt=\(pending.attempt, privacy: .public) status=\(reason, privacy: .public) last_post_submit_read=\(pending.lastRead ?? "none", privacy: .public) elapsed_ms=\(elapsed, privacy: .public)")
    }

    private func finish(_ submission: PendingSubmission, evidence: String, at now: TimeInterval) {
        guard !stopped, pending?.attempt == submission.attempt else { return }
        let attempt = submission.attempt
        logger.notice("submission verified: \(evidence, privacy: .public) anchor=\(self.anchorID, privacy: .public) attempt=\(attempt, privacy: .public)")
        endAttempt("verified", at: now)
        stop(reason: "submission verified")
        onSubmission(group.span.insertedText, submission.submittedText, group.anchorIDs, submission.action.rawValue)
    }

    private func mayReadOriginalApp() -> Bool {
        guard canRead() else {
            stop(reason: "foreground, secure input or permission changed")
            return false
        }
        return true
    }
}
