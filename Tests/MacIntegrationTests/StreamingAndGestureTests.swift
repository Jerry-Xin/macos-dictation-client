import AppKit
import Carbon
import CoreGraphics
import DictationContracts
import XCTest

@testable import MacIntegration

final class StreamingAndGestureTests: XCTestCase {
    // MARK: - P0-1 Synthetic CGEvent Unicode Typing & Streaming Engine

    @MainActor func testMakeStreamingEventsClearsFlagsMarksOwnSplitsUTF16SafelyAndStripsNewlines() {
        let emojiTail = String(repeating: "👍🏻👨‍👩‍👧🚀", count: 5) // > 20 UTF-16 units with ZWJ & skin-tone modifiers
        let input = "Hello" + emojiTail + "\nNeverTypeSecondLine"
        let events = MacTextTargeting.makeStreamingEvents(deleteCount: 2, insert: input, allowNewlines: false)

        // 2 backspaces = 4 events (down + up each), plus >= 2 chunked typing event pairs
        XCTAssertGreaterThanOrEqual(events.count, 8)

        for event in events {
            XCTAssertEqual(event.flags, [], "Every synthesized streaming CGEvent MUST clear flags (including .maskSecondaryFn)")
            XCTAssertTrue(WritebackEvent.isOwn(event), "Every synthesized streaming CGEvent MUST carry HeyType's own event marker")
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            XCTAssertNotEqual(keyCode, kVK_Return)
            XCTAssertNotEqual(keyCode, kVK_ANSI_KeypadEnter)
        }

        // First 4 events are 2 kVK_Delete down/up pairs
        for idx in 0..<4 {
            XCTAssertEqual(Int(events[idx].getIntegerValueField(.keyboardEventKeycode)), kVK_Delete)
            let expectedType: CGEventType = idx.isMultiple(of: 2) ? .keyDown : .keyUp
            XCTAssertEqual(events[idx].type, expectedType)
        }

        // Reconstruct typed text from keyDown events and verify <= 20 UTF-16 units per event & zero broken surrogates
        var reconstructed = ""
        for idx in stride(from: 4, to: events.count, by: 2) {
            let down = events[idx]
            XCTAssertEqual(down.type, .keyDown)
            var actualLength = 0
            var buffer = [UniChar](repeating: 0, count: 64)
            down.keyboardGetUnicodeString(maxStringLength: buffer.count, actualStringLength: &actualLength, unicodeString: &buffer)
            XCTAssertGreaterThan(actualLength, 0)
            XCTAssertLessThanOrEqual(actualLength, MacTextTargeting.maxUnicodeUnitsPerEvent)
            let units = Array(buffer.prefix(actualLength))
            // Ensure no lone UTF-16 surrogate sits at chunk boundaries
            XCTAssertFalse(UTF16.isTrailSurrogate(units.first!))
            XCTAssertFalse(UTF16.isLeadSurrogate(units.last!))
            reconstructed += String(decoding: units, as: UTF16.self)
        }

        XCTAssertEqual(reconstructed, "Hello" + emojiTail)
        XCTAssertFalse(reconstructed.contains("\n"))
    }

    @MainActor func testSimulatedLiveStreamingBacktracksEmojiClustersAndAppliesFinalCorrection() async {
        let targeting = MacTextTargeting()
        var virtualEditor = ""
        targeting.simulatedStreamingFocusValid = { true }
        targeting.keyboardEventPoster = { event in
            XCTAssertEqual(event.flags, [])
            XCTAssertTrue(WritebackEvent.isOwn(event))
            guard event.type == .keyDown else { return }
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            if keyCode == kVK_Delete {
                if !virtualEditor.isEmpty {
                    virtualEditor.removeLast() // 1 kVK_Delete = 1 extended grapheme cluster
                }
            } else {
                var len = 0
                var buf = [UniChar](repeating: 0, count: 64)
                event.keyboardGetUnicodeString(maxStringLength: buf.count, actualStringLength: &len, unicodeString: &buf)
                virtualEditor += String(decoding: buf.prefix(len), as: UTF16.self)
            }
        }

        let anchor = FocusAnchor(appName: "Notes", bundleIdentifier: "com.apple.Notes", isEditable: true)
        XCTAssertTrue(targeting.beginStreaming(at: anchor))

        // First partial with multi-scalar emojis
        targeting.updateStreaming(StreamingTranscript(committed: "今天", tail: "👍🏻👨‍👩‍👧草稿"))
        XCTAssertEqual(virtualEditor, "今天👍🏻👨‍👩‍👧草稿")

        // Wait past 100 ms throttle and revise tail (deletes 👨‍👩‍👧草稿 = 3 grapheme clusters <= 10)
        try? await Task.sleep(for: .milliseconds(115))
        targeting.updateStreaming(StreamingTranscript(committed: "今天👍🏻", tail: "定稿"))
        XCTAssertEqual(virtualEditor, "今天👍🏻定稿")

        // > 24-char completely unrelated rewrite is deferred during speech, while continuing tail speech never freezes
        try? await Task.sleep(for: .milliseconds(115))
        let longReplacement = "这是一段超过二十四个字符回退上限的全新润色终稿。"
        let shortFirst = "铺垫超过二十四个字符回退上限的完整临时语音流草稿内容测试"
        targeting.updateStreaming(StreamingTranscript(committed: "", tail: "今天👍🏻" + shortFirst))
        XCTAssertEqual(virtualEditor, "今天👍🏻" + shortFirst)

        try? await Task.sleep(for: .milliseconds(115))
        // Early comma inserted > 24 chars back while speaker adds "继续吐字" at the tail must keep typing live!
        targeting.updateStreaming(StreamingTranscript(committed: "", tail: "今天，👍🏻" + shortFirst + "继续吐字"))
        XCTAssertEqual(virtualEditor, "今天👍🏻" + shortFirst + "继续吐字")

        try? await Task.sleep(for: .milliseconds(115))
        targeting.updateStreaming(StreamingTranscript(committed: longReplacement, tail: ""))
        // Completely unrelated whole-sentence rewrite waits until finishStreaming
        XCTAssertEqual(virtualEditor, "今天👍🏻" + shortFirst + "继续吐字")

        let outcome = await targeting.finishStreaming(longReplacement)
        XCTAssertEqual(outcome, .inserted)
        XCTAssertEqual(virtualEditor, longReplacement)
    }

    @MainActor func testDisturbanceCircuitBreakerHaltsTypingAndRoutesFinalToPreview() async {
        let targeting = MacTextTargeting()
        var postedEvents = 0
        var virtualEditor = ""
        targeting.simulatedStreamingFocusValid = { true }
        targeting.keyboardEventPoster = { event in
            postedEvents += 1
            guard event.type == .keyDown else { return }
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            if keyCode == kVK_Delete {
                if !virtualEditor.isEmpty { virtualEditor.removeLast() }
            } else {
                var len = 0
                var buf = [UniChar](repeating: 0, count: 64)
                event.keyboardGetUnicodeString(maxStringLength: buf.count, actualStringLength: &len, unicodeString: &buf)
                virtualEditor += String(decoding: buf.prefix(len), as: UTF16.self)
            }
        }

        let anchor = FocusAnchor(appName: "Chrome", bundleIdentifier: "com.google.Chrome", isEditable: true)
        XCTAssertTrue(targeting.beginStreaming(at: anchor))
        targeting.updateStreaming(StreamingTranscript(committed: "前半句已上屏", tail: ""))
        XCTAssertEqual(virtualEditor, "前半句已上屏")
        let countBeforeDisturbance = postedEvents

        // User clicks or moves cursor mid-dictation
        targeting.simulateStreamingDisturbance(reason: "mouse_down")

        try? await Task.sleep(for: .milliseconds(115))
        targeting.updateStreaming(StreamingTranscript(committed: "前半句已上屏，继续说话", tail: ""))
        XCTAssertEqual(postedEvents, countBeforeDisturbance, "Zero CGEvents may fire after disturbance")
        XCTAssertEqual(virtualEditor, "前半句已上屏")

        let delivery = await targeting.finishStreaming("前半句已上屏，最终润色全文。")
        XCTAssertEqual(delivery, .previewRequired)
        XCTAssertEqual(postedEvents, countBeforeDisturbance, "finishStreaming must not backspace or overwrite disturbed editor")
        XCTAssertEqual(virtualEditor, "前半句已上屏")
    }

    // MARK: - P0-3 Hybrid / Hold-to-Talk Gesture & Feishu Rebind & P2-3 Command Bar Shortcut

    @MainActor func testHybridGestureComboDisambiguationTapLockAndHoldStop() {
        let monitor = MacHotkeyMonitor()
        var now: TimeInterval = 100.0
        var physicalFlags: CGEventFlags = []
        monitor.clock = { now }
        monitor.physicalFlagsProvider = { physicalFlags }
        monitor.triggerGesture = .hybrid
        monitor.bindings = DictationSettings.defaultShortcuts
        let fn = UInt16(kVK_Function)
        let space = UInt16(kVK_Space)

        // 1. Fn + Space within 160 ms disambiguates cleanly to .ask without starting solo Fn hold
        physicalFlags = .maskSecondaryFn
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        now = 100.10 // 100 ms < 160 ms
        XCTAssertEqual(monitor.route(.keyDown, keyCode: space, flags: .maskSecondaryFn), .toggle(.ask))
        now = 100.20
        XCTAssertNil(monitor.fireDisambiguationTimerIfDue(at: now))
        XCTAssertEqual(monitor.route(.keyUp, keyCode: space, flags: .maskSecondaryFn), .consume)
        physicalFlags = []
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: []), .consume)

        // 2. Quick tap (< 160 ms) locks recording; second tap stops recording
        now = 200.0
        physicalFlags = .maskSecondaryFn
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        now = 200.09
        physicalFlags = []
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: []), .toggle(.dictate))
        XCTAssertTrue(monitor.isRecordingActive)
        // Second tap stops locked recording
        now = 201.0
        physicalFlags = .maskSecondaryFn
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        now = 201.08
        physicalFlags = []
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: []), .toggle(.dictate))
        XCTAssertFalse(monitor.isRecordingActive)

        // 3. Medium tap (160 ms..279 ms) starts at 160 ms and stays locked on release at 240 ms
        now = 300.0
        physicalFlags = .maskSecondaryFn
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        now = 300.16
        XCTAssertEqual(monitor.fireDisambiguationTimerIfDue(at: now), .start(.dictate))
        XCTAssertTrue(monitor.isRecordingActive)
        now = 300.24 // 240 ms < 280 ms lock threshold
        physicalFlags = []
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: []), .consume)
        XCTAssertTrue(monitor.isRecordingActive)
        // Stop the locked recording
        now = 301.0
        physicalFlags = .maskSecondaryFn
        _ = monitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn)
        physicalFlags = []
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: []), .toggle(.dictate))
        XCTAssertFalse(monitor.isRecordingActive)

        // 4. Long hold (>= 280 ms) starts at 160 ms and stops immediately on release
        now = 400.0
        physicalFlags = .maskSecondaryFn
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        now = 400.16
        XCTAssertEqual(monitor.fireDisambiguationTimerIfDue(at: now), .start(.dictate))
        now = 400.55 // 550 ms >= 280 ms
        physicalFlags = []
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: []), .stopHold(.dictate))
        XCTAssertFalse(monitor.isRecordingActive)
    }

    @MainActor func testHoldDowngradesToLockOnMidHoldKeyOrTapResetAndCalibratesPhysicalModifier() {
        let monitor = MacHotkeyMonitor()
        var now: TimeInterval = 10.0
        var physicalFlags: CGEventFlags = []
        monitor.clock = { now }
        monitor.physicalFlagsProvider = { physicalFlags }
        monitor.triggerGesture = .holdToTalk
        monitor.bindings = DictationSettings.defaultShortcuts
        let fn = UInt16(kVK_Function)

        // Physical calibration: if OS swallowed Fn release, 160 ms timer sees physicalFlags == [] and aborts false start
        physicalFlags = .maskSecondaryFn
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        physicalFlags = [] // physically no longer held
        now = 10.16
        XCTAssertNil(monitor.fireDisambiguationTimerIfDue(at: now))
        XCTAssertFalse(monitor.isRecordingActive)

        // Mid-hold ordinary key press downgrades active hold to locked recording without losing audio
        now = 20.0
        physicalFlags = .maskSecondaryFn
        _ = monitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn)
        now = 20.16
        XCTAssertEqual(monitor.fireDisambiguationTimerIfDue(at: now), .start(.dictate))
        now = 20.40
        _ = monitor.route(.keyDown, keyCode: UInt16(kVK_ANSI_A), flags: .maskSecondaryFn)
        _ = monitor.route(.keyUp, keyCode: UInt16(kVK_ANSI_A), flags: .maskSecondaryFn)
        now = 20.60
        physicalFlags = []
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: []), .consume)
        XCTAssertTrue(monitor.isRecordingActive, "Mid-hold key press must downgrade hold to locked recording")
        monitor.isRecordingActive = false

        // Tap timeout reset downgrades active hold to locked recording
        now = 30.0
        physicalFlags = .maskSecondaryFn
        _ = monitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn)
        now = 30.16
        XCTAssertEqual(monitor.fireDisambiguationTimerIfDue(at: now), .start(.dictate))
        monitor.resetEventState()
        now = 30.50
        physicalFlags = []
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: []), .forward)
        XCTAssertTrue(monitor.isRecordingActive, "Event tap timeout must never drop an active hold recording")

        // Regression test for real CGEventSource default provider:
        // Returning `nil` (`.consume`) from `.cgSessionEventTap` suppresses `.combinedSessionState`, and on keyboards
        // or synthetic taps where `HIDSystemState` does not report `.maskSecondaryFn`, long-holding Fn MUST still fire
        // `.start(.dictate)` at 160 ms and `.stopHold(.dictate)` on release (>= 280 ms)!
        let realMonitor = MacHotkeyMonitor()
        var realNow: TimeInterval = 500.0
        realMonitor.clock = { realNow }
        realMonitor.triggerGesture = .hybrid
        realMonitor.bindings = DictationSettings.defaultShortcuts
        XCTAssertEqual(realMonitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        realNow = 500.165
        XCTAssertEqual(realMonitor.fireDisambiguationTimerIfDue(at: realNow), .start(.dictate))
        XCTAssertTrue(realMonitor.isRecordingActive)
        realNow = 500.60
        XCTAssertEqual(realMonitor.route(.flagsChanged, keyCode: fn, flags: []), .stopHold(.dictate))
        XCTAssertFalse(realMonitor.isRecordingActive)

        // Pressing an unrelated modifier (e.g. Fn + Control) within 160 ms cancels solo Fn pending hold
        realNow = 600.0
        XCTAssertEqual(realMonitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        realNow = 600.05
        _ = realMonitor.route(.flagsChanged, keyCode: UInt16(kVK_Control), flags: [.maskSecondaryFn, .maskControl])
        realNow = 600.17
        XCTAssertNil(realMonitor.fireDisambiguationTimerIfDue(at: realNow))
        XCTAssertFalse(realMonitor.isRecordingActive)
        _ = realMonitor.route(.flagsChanged, keyCode: UInt16(kVK_Control), flags: .maskSecondaryFn)
        _ = realMonitor.route(.flagsChanged, keyCode: fn, flags: [])
    }

    @MainActor func testRightOptionRightCommandFeishuRebindAndCommandBarChord() {
        var shortcuts = DictationSettings.defaultShortcuts
        XCTAssertTrue(FeishuConflictDetector.usesPlainFn(shortcuts))

        shortcuts[.dictate] = [FunctionShortcutGesture.rightOption]
        XCTAssertFalse(FeishuConflictDetector.usesPlainFn(shortcuts))
        XCTAssertTrue(FunctionShortcutGesture.isSupported(FunctionShortcutGesture.rightOption))
        XCTAssertTrue(FunctionShortcutGesture.isSupported(FunctionShortcutGesture.rightCommand))

        let monitor = MacHotkeyMonitor()
        var now: TimeInterval = 50.0
        var physicalFlags: CGEventFlags = []
        monitor.clock = { now }
        monitor.physicalFlagsProvider = { physicalFlags }
        monitor.triggerGesture = .holdToTalk
        monitor.bindings = [
            .dictate: [FunctionShortcutGesture.rightOption],
            .verbatim: [FunctionShortcutGesture.rightCommand],
        ]
        monitor.commandBarEnabled = true
        monitor.commandBarShortcut = MacHotkeyMonitor.defaultCommandBarShortcut

        // Right Option hold-to-talk
        physicalFlags = .maskAlternate
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: FunctionShortcutGesture.rightOptionKey, flags: .maskAlternate), .consume)
        now = 50.17
        XCTAssertEqual(monitor.fireDisambiguationTimerIfDue(at: now), .start(.dictate))
        now = 50.50
        physicalFlags = []
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: FunctionShortcutGesture.rightOptionKey, flags: []), .stopHold(.dictate))

        // Right Command quick tap in tapToToggle
        monitor.triggerGesture = .tapToToggle
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: FunctionShortcutGesture.rightCommandKey, flags: .maskCommand), .forward)
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: FunctionShortcutGesture.rightCommandKey, flags: []), .toggle(.verbatim))

        // Fn + / triggers .commandBar
        let fn = UInt16(kVK_Function)
        let slash = UInt16(kVK_ANSI_Slash)
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: .maskSecondaryFn), .consume)
        XCTAssertEqual(monitor.route(.keyDown, keyCode: slash, flags: .maskSecondaryFn), .commandBar)
        XCTAssertEqual(monitor.route(.keyUp, keyCode: slash, flags: .maskSecondaryFn), .consume)
        XCTAssertEqual(monitor.route(.flagsChanged, keyCode: fn, flags: []), .consume)
    }

    // MARK: - P0-3 Media Ducker

    @MainActor func testMacMediaDuckerVolumeRestoreDeviceSwitchAndCrashRecovery() async {
        let suiteName = "heytype.ducker.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let backend = FakeAudioVolumeBackend()
        backend.currentDevice = (101, "builtin-speaker")
        backend.uidMap = ["builtin-speaker": 101, "airpods-pro": 202]
        backend.volumes = [101: 0.80, 202: 0.90]
        backend.writableDevices = [101, 202]

        let ducker = MacMediaDucker(backend: backend, defaults: defaults)
        ducker.duckIfEnabled(true)
        XCTAssertTrue(ducker.isDucked)
        XCTAssertEqual(Double(backend.volumes[101] ?? -1), Double(0.80 * MacMediaDucker.duckRatio), accuracy: 0.001)

        // Switching default output device mid-recording restores original device 101 immediately!
        backend.switchDefaultDevice(to: (202, "airpods-pro"))
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(ducker.isDucked)
        XCTAssertEqual(Double(backend.volumes[101] ?? -1), 0.80, accuracy: 0.001)
        XCTAssertEqual(Double(backend.volumes[202] ?? -1), 0.90, accuracy: 0.001)

        // Unsupported device (e.g. HDMI / DisplayPort fixed output) is a safe no-op
        backend.writableDevices = []
        ducker.duckIfEnabled(true)
        XCTAssertFalse(ducker.isDucked)

        // Crash recovery on next launch
        backend.writableDevices = [202]
        ducker.duckIfEnabled(true)
        XCTAssertEqual(Double(backend.volumes[202] ?? -1), Double(0.90 * MacMediaDucker.duckRatio), accuracy: 0.001)
        // Simulate relaunch without calling restore()
        let relaunchedDucker = MacMediaDucker(backend: backend, defaults: defaults)
        relaunchedDucker.recoverIfNeeded()
        XCTAssertEqual(Double(backend.volumes[202] ?? -1), 0.90, accuracy: 0.001)
        XCTAssertNil(defaults.data(forKey: MacMediaDucker.recoveryDefaultsKey))
    }

    // MARK: - P1-1 & P2-4 Clipboard Watcher

    @MainActor func testMacClipboardWatcherSkipsProtectedTypesPausesAcrossWritebackAndProtectsFreshLocalCopy() {
        let pasteboard = FakePasteboard()
        let gate = MacClipboardPauseGate()
        let watcher = MacClipboardWatcher(pasteboard: pasteboard, pauseGate: gate)
        watcher.allowImages = true
        var observed: [LocalClipboardRead] = []
        watcher.onLocalCopy = { observed.append($0) }

        // 1. Eligible text & PNG image trigger upload
        pasteboard.simulateUserCopy(.text("hello mac"))
        watcher.pollOnce()
        XCTAssertEqual(observed, [.text("hello mac")])

        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        pasteboard.simulateUserCopy(.image(mime: "image/png", data: pngHeader))
        watcher.pollOnce()
        XCTAssertEqual(observed.count, 2)

        // 2. Concealed / Transient / AutoGenerated pasteboard items are ignored
        pasteboard.simulateProtectedCopy()
        watcher.pollOnce()
        XCTAssertEqual(observed.count, 2)

        // 3. Multi-step HeyType writeback inside MacClipboardPauseGate is completely ignored
        gate.beginPause()
        pasteboard.simulateUserCopy(.text("transient-dictation-paste"))
        pasteboard.simulateUserCopy(.text("restored-previous-clipboard"))
        gate.endPause(currentChangeCount: pasteboard.changeCount)
        watcher.pollOnce()
        XCTAssertEqual(observed.count, 2, "Paused writeback + clipboard restore must emit 0 local copy events")

        // 4. Remote item writes cleanly and is NOT echoed back on the next poll
        XCTAssertTrue(watcher.applyRemote(.text("from-iphone")))
        XCTAssertEqual(pasteboard.currentPayload, .text("from-iphone"))
        watcher.pollOnce()
        XCTAssertEqual(observed.count, 2, "Own remote clipboard write must not echo back to server")

        // 5. Concurrent local copy right before applyRemote aborts remote overwrite!
        pasteboard.simulateUserCopy(.text("fresh-user-copy"))
        XCTAssertFalse(watcher.applyRemote(.text("stale-remote-item")))
        XCTAssertEqual(pasteboard.currentPayload, .text("fresh-user-copy"))
        watcher.pollOnce()
        XCTAssertEqual(observed.last, .text("fresh-user-copy"))
        let countBeforeDup = observed.count

        // 6. Repeated changeCount bumps with identical payload (e.g. RustDesk / clipboard manager) must NOT re-upload!
        pasteboard.simulateUserCopy(.text("fresh-user-copy"))
        watcher.pollOnce()
        pasteboard.simulateUserCopy(.text("fresh-user-copy"))
        watcher.pollOnce()
        XCTAssertEqual(observed.count, countBeforeDup, "Consecutive identical payloads must be deduplicated")
    }

    @MainActor
    func testImplicitRewriteObservationRemainsEnabledWithoutSubmissionCallback() throws {
        let targeting = MacTextTargeting()
        targeting.onSubmission = nil
        XCTAssertTrue(
            targeting.shouldObservePostInsertion,
            "P1-2 60s no-selection implicit rewrite must keep post-insertion span observation active even when dictionary learning & submission history are disabled"
        )
        targeting.observationSeconds = 0
        XCTAssertFalse(targeting.shouldObservePostInsertion)
        targeting.observationSeconds = 60
        XCTAssertTrue(targeting.shouldObservePostInsertion)

        let dictated = "今天下午三点开会，请准时参加。"
        let span = try XCTUnwrap(DictatedCorrectionSpan(inserting: dictated, into: "前缀：", at: "前缀：".utf16.count))
        let group = ObservedDictation(insertion: span, id: UUID(), prior: nil, before: "前缀：")
        var currentDraft = "前缀：" + dictated
        let observer = MacCorrectionObservation(
            group: group,
            observationSeconds: 60,
            delayedInsertion: nil,
            canRead: { true },
            readDraft: { _ in CorrectionEditorRead(text: currentDraft) },
            readSubmittedDraft: { CorrectionEditorRead(text: currentDraft) },
            submitButtonAtPoint: { _ in nil },
            keyboardSearch: false,
            readPageState: { _ in (false, nil) },
            onSubmission: { _, _, _, _ in },
            onEnd: { _ in },
            startedAt: 100
        )
        let active = try XCTUnwrap(observer.activeImplicitSelection(at: 130))
        XCTAssertEqual(active.currentText, dictated)
        XCTAssertEqual(active.fullContents, "前缀：" + dictated)

        currentDraft = "前缀：今天下午四点开会，请准时参加。"
        XCTAssertEqual(observer.activeImplicitSelection(at: 145)?.currentText, "今天下午四点开会，请准时参加。")
        XCTAssertNil(observer.activeImplicitSelection(at: 161), "Implicit selection must expire after the 60s window")
    }

    @MainActor
    func testLongSingleLineStreamingPolishTypesViaFIFOUnicodeEventsWithoutTouchingClipboard() async throws {
        let targeting = MacTextTargeting()
        targeting.simulatedStreamingFocusValid = { true }
        var postedEvents: [CGEvent] = []
        targeting.keyboardEventPoster = { postedEvents.append($0) }

        let anchor = FocusAnchor(id: UUID(), appName: "TestEditor", bundleIdentifier: "com.example.editor", isEditable: true)
        XCTAssertTrue(targeting.beginStreaming(at: anchor))

        // Simulate a 34-second long dictation draft (>100 Chinese characters) where polish changes word #3 near the start.
        let rawLongDraft = "嗯那个我们今天主要讨论一下新版语音输入法在各种桌面编辑器里面的流式边说边上屏体验以及松手之后二段润色整理的速度和稳定性看看还有没有什么边界问题需要处理"
        targeting.updateStreaming(StreamingTranscript(committed: rawLongDraft, tail: ""))
        postedEvents.removeAll()

        let polishedLong = "我们今天主要讨论新版语音输入法在各类桌面编辑器中的流式边说边上屏体验，以及松手后二段润色整理的速度与稳定性，看看是否还有边界问题需要处理。"
        let result = await targeting.finishStreaming(polishedLong)
        XCTAssertEqual(result, .inserted)

        // Verify Backspaces come strictly before Unicode insert events in the FIFO CGEvent stream, and NO Cmd+V event is posted.
        var sawUnicodeInsert = false
        var deleteKeyDowns = 0
        var unicodeText = ""
        for ev in postedEvents where ev.type == .keyDown {
            XCTAssertEqual(ev.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn]), [],
                           "Long single-line polish must never post Cmd+V or carry modifier flags")
            if ev.getIntegerValueField(.keyboardEventKeycode) == Int64(51) { // kVK_Delete
                XCTAssertFalse(sawUnicodeInsert, "All Backspaces must precede Unicode typing in FIFO order")
                deleteKeyDowns += 1
            } else {
                sawUnicodeInsert = true
                var length = 0
                var chars = [UniChar](repeating: 0, count: 64)
                ev.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
                unicodeText += String(utf16CodeUnits: chars, count: length)
            }
        }
        XCTAssertEqual(deleteKeyDowns, rawLongDraft.count)
        XCTAssertEqual(unicodeText, polishedLong)
    }

    @MainActor
    func testShortSuffixPolishUsesUnifiedCGEventPipelineWithoutDroppingCharacters() async throws {
        let targeting = MacTextTargeting()
        var virtualEditor = ""
        targeting.simulatedStreamingFocusValid = { true }
        var postedEvents: [CGEvent] = []
        targeting.keyboardEventPoster = { event in
            postedEvents.append(event)
            guard event.type == .keyDown else { return }
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            if keyCode == kVK_Delete {
                if !virtualEditor.isEmpty { virtualEditor.removeLast() }
            } else {
                var len = 0
                var buf = [UniChar](repeating: 0, count: 64)
                event.keyboardGetUnicodeString(maxStringLength: buf.count, actualStringLength: &len, unicodeString: &buf)
                virtualEditor += String(decoding: buf.prefix(len), as: UTF16.self)
            }
        }

        // Non-web native/Electron controlled editor where a short <= 32-char suffix changes on post-polish
        let anchor = FocusAnchor(id: UUID(), appName: "ControlledEditor", bundleIdentifier: "com.example.controlled", isEditable: true)
        XCTAssertTrue(targeting.beginStreaming(at: anchor))

        let draft = "第二次按下快捷键之后看看后处理结果"
        targeting.updateStreaming(StreamingTranscript(committed: draft, tail: ""))
        XCTAssertEqual(virtualEditor, draft)
        postedEvents.removeAll()

        let polished = "第二次按下快捷键之后，看看后处理后的完整结果。"
        let delivery = await targeting.finishStreaming(polished)
        XCTAssertEqual(delivery, .inserted)
        XCTAssertEqual(virtualEditor, polished, "Short suffix polish must keep every character via CGEvent Backspace + Unicode typing")
        XCTAssertGreaterThan(postedEvents.count, 0)
    }

    func testMacShortcutHealthEvaluatorDetectsTranslocationTapFailureAndStuckSecureInputWithoutFalseAlarms() {
        var evaluator = MacShortcutHealthEvaluator()

        // 1. App Translocation & mounted .dmg paths take top priority
        let translocated = "/private/var/folders/4k/abc/T/AppTranslocation/1234-5678/d/HeyType.app"
        XCTAssertEqual(
            evaluator.evaluate(
                bundlePath: translocated,
                accessibilityTrusted: true,
                eventTapHealthy: true,
                inputMonitoringAllowed: true,
                secureInputEnabled: false,
                isOwnAppFrontmost: false,
                isWorkspaceVisible: true,
                now: 10
            ),
            .translocatedOrDiskImage(bundlePath: translocated)
        )
        XCTAssertEqual(
            evaluator.evaluate(
                bundlePath: "/Volumes/HeyType/HeyType.app",
                accessibilityTrusted: false,
                eventTapHealthy: false,
                inputMonitoringAllowed: true,
                secureInputEnabled: false,
                isOwnAppFrontmost: false,
                isWorkspaceVisible: true,
                now: 11
            ),
            .translocatedOrDiskImage(bundlePath: "/Volumes/HeyType/HeyType.app")
        )

        // 2. Accessibility not yet granted -> nil (standard onboarding handles it);
        // Accessibility trusted yet CGEventTap failed -> flags eventTapCreationFailed with Input Monitoring bit
        XCTAssertNil(
            evaluator.evaluate(
                bundlePath: "/Applications/HeyType.app",
                accessibilityTrusted: false,
                eventTapHealthy: false,
                inputMonitoringAllowed: false,
                secureInputEnabled: false,
                isOwnAppFrontmost: true,
                isWorkspaceVisible: true,
                now: 12
            )
        )
        XCTAssertEqual(
            evaluator.evaluate(
                bundlePath: "/Applications/HeyType.app",
                accessibilityTrusted: true,
                eventTapHealthy: false,
                inputMonitoringAllowed: false,
                secureInputEnabled: false,
                isOwnAppFrontmost: false,
                isWorkspaceVisible: true,
                now: 13
            ),
            .eventTapCreationFailed(inputMonitoringAllowed: false)
        )

        // 3. Secure Event Input: brief password entry in another app (< 8s while HeyType is in background) -> no false alarm!
        XCTAssertNil(
            evaluator.evaluate(
                bundlePath: "/Applications/HeyType.app",
                accessibilityTrusted: true,
                eventTapHealthy: true,
                inputMonitoringAllowed: true,
                secureInputEnabled: true,
                isOwnAppFrontmost: false,
                isWorkspaceVisible: true,
                now: 100,
                resolveSecureInputOwner: { (99999, "Safari") }
            )
        )
        // Stuck >= 8s while HeyType window is visible -> flags culprit app & PID!
        XCTAssertEqual(
            evaluator.evaluate(
                bundlePath: "/Applications/HeyType.app",
                accessibilityTrusted: true,
                eventTapHealthy: true,
                inputMonitoringAllowed: true,
                secureInputEnabled: true,
                isOwnAppFrontmost: false,
                isWorkspaceVisible: true,
                now: 109,
                resolveSecureInputOwner: { (99999, "iTerm2") }
            ),
            .secureInputLocked(ownerPID: 99999, ownerAppName: "iTerm2")
        )
        // Clears immediately when Secure Input is released
        XCTAssertNil(
            evaluator.evaluate(
                bundlePath: "/Applications/HeyType.app",
                accessibilityTrusted: true,
                eventTapHealthy: true,
                inputMonitoringAllowed: true,
                secureInputEnabled: false,
                isOwnAppFrontmost: true,
                isWorkspaceVisible: true,
                now: 110
            )
        )
        // Immediate alert when HeyType itself is frontmost while another app holds Secure Input,
        // EXCEPT when our own PID holds Secure Input (e.g. focusing an API key field inside HeyType).
        XCTAssertEqual(
            evaluator.evaluate(
                bundlePath: "/Applications/HeyType.app",
                accessibilityTrusted: true,
                eventTapHealthy: true,
                inputMonitoringAllowed: true,
                secureInputEnabled: true,
                isOwnAppFrontmost: true,
                isWorkspaceVisible: true,
                now: 120,
                resolveSecureInputOwner: { (77777, "1Password") }
            ),
            .secureInputLocked(ownerPID: 77777, ownerAppName: "1Password")
        )
        XCTAssertNil(
            evaluator.evaluate(
                bundlePath: "/Applications/HeyType.app",
                accessibilityTrusted: true,
                eventTapHealthy: true,
                inputMonitoringAllowed: true,
                secureInputEnabled: true,
                isOwnAppFrontmost: true,
                isWorkspaceVisible: true,
                now: 121,
                resolveSecureInputOwner: { (getpid(), "HeyType") }
            )
        )
    }

    func testMacShortcutSignalProbeDistinguishesRealFnFromExternalFirmwareOnlyFn() {
        XCTAssertEqual(
            MacShortcutHealthEvaluator.classifyProbeEvent(
                type: .flagsChanged,
                keyCode: UInt16(kVK_Function),
                flags: .maskSecondaryFn
            ),
            .receivedFunctionSignal(summary: "Fn")
        )
        XCTAssertEqual(
            MacShortcutHealthEvaluator.classifyProbeEvent(
                type: .keyDown,
                keyCode: UInt16(kVK_Space),
                flags: .maskSecondaryFn
            ),
            .receivedFunctionSignal(summary: "Fn + Space")
        )
        // External keyboard whose Fn is handled in keyboard firmware: user holds Fn + Space, macOS receives bare Space!
        XCTAssertEqual(
            MacShortcutHealthEvaluator.classifyProbeEvent(
                type: .keyDown,
                keyCode: UInt16(kVK_Space),
                flags: []
            ),
            .receivedBareKeyWithoutFunction(keyLabel: "Space")
        )
        XCTAssertEqual(
            MacShortcutHealthEvaluator.classifyProbeEvent(
                type: .flagsChanged,
                keyCode: UInt16(kVK_RightOption),
                flags: .maskAlternate
            ),
            .receivedNonFunctionShortcut(summary: "Right Option")
        )
        XCTAssertEqual(
            MacShortcutHealthEvaluator.classifyProbeEvent(
                type: .keyDown,
                keyCode: UInt16(kVK_ANSI_V),
                flags: .maskAlternate
            ),
            .receivedNonFunctionShortcut(summary: "⌥V")
        )
    }
}

// MARK: - Test Doubles

private final class FakeAudioVolumeBackend: MacAudioOutputVolumeBackend, @unchecked Sendable {
    var currentDevice: (id: UInt32, uid: String)?
    var uidMap: [String: UInt32] = [:]
    var volumes: [UInt32: Float] = [:]
    var writableDevices: Set<UInt32> = []
    private var observer: (@Sendable () -> Void)?

    func defaultOutputDevice() -> (id: UInt32, uid: String)? { currentDevice }
    func deviceID(forUID uid: String) -> UInt32? { uidMap[uid] }
    func readVolume(of device: UInt32) -> Float? { volumes[device] }

    func setVolume(_ volume: Float, on device: UInt32) -> Bool {
        guard writableDevices.contains(device) else { return false }
        volumes[device] = volume
        return true
    }

    func startObservingDefaultDeviceChange(_ onChange: @escaping @Sendable () -> Void) {
        observer = onChange
    }

    func stopObservingDefaultDeviceChange() {
        observer = nil
    }

    func switchDefaultDevice(to next: (id: UInt32, uid: String)) {
        currentDevice = next
        observer?()
    }
}

private final class FakePasteboard: MacPasteboardAccessing {
    var changeCount = 1
    var currentPayload: LocalClipboardRead?
    private var isProtectedItem = false

    func simulateUserCopy(_ payload: LocalClipboardRead) {
        changeCount += 1
        currentPayload = payload
        isProtectedItem = false
    }

    func simulateProtectedCopy() {
        changeCount += 1
        currentPayload = .text("secret-password")
        isProtectedItem = true
    }

    func readEligiblePayload(allowImages: Bool) -> LocalClipboardRead? {
        guard !isProtectedItem, let currentPayload else { return nil }
        if case .image = currentPayload, !allowImages { return nil }
        return currentPayload
    }

    func writeRemotePayload(_ payload: LocalClipboardRead, ifChangeCountEquals expected: Int) -> Int? {
        guard changeCount == expected else { return nil }
        changeCount += 1
        currentPayload = payload
        isProtectedItem = false
        return changeCount
    }
}
