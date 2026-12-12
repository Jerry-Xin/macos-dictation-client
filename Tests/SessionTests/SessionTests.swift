import DictationContracts
import Foundation
import SessionCore
import XCTest

final class SessionTests: XCTestCase {
    @MainActor func testCodexPreviewCanPasteTheSameTranscriptOnceAfterARejectedAttempt() async {
        for initiallyEditable in [false, true] {
            let target = TargetDouble()
            let anchor = FocusAnchor(appName: "ChatGPT", bundleIdentifier: "com.openai.codex",
                                     isEditable: initiallyEditable, canPasteManually: true)
            target.anchor = anchor
            target.result = .previewRequired
            target.manualResult = .previewRequired
            let session = makeSession(RecorderDouble(), target, ProviderDouble { _ in "同一段文字" })

            session.toggle(settings: DictationSettings())
            session.toggle(settings: DictationSettings())
            await waitUntil { session.snapshot.phase == .preview }
            XCTAssertEqual(session.snapshot.canPasteManually, true)
            XCTAssertEqual(target.deliveries.count, initiallyEditable ? 1 : 0)
            XCTAssertEqual(target.discarded, 0)

            session.pastePreview()
            await waitUntil { target.manualPastes.count == 1 && session.snapshot.phase == .preview }
            XCTAssertEqual(session.snapshot.result, "同一段文字")
            target.manualResult = .pasteRequested
            session.pastePreview()
            session.pastePreview()
            await waitUntil { session.snapshot.phase == .idle }
            XCTAssertEqual(target.manualPastes.map(\.0), ["同一段文字", "同一段文字"])
            XCTAssertEqual(target.manualPastes.map(\.1), [anchor.id, anchor.id])
            XCTAssertEqual(target.captureCount, 1)
            XCTAssertEqual(target.discarded, 1)
            XCTAssertFalse(session.snapshot.canPasteManually)
        }
    }

    @MainActor func testLateResultAfterCancellationDoesNotInsert() async {
        let audio = RecorderDouble()
        let target = TargetDouble()
        let reply = PendingReply()
        let session = makeSession(audio, target, ProviderDouble { _ in await reply.get() })

        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        await waitUntil { await reply.isWaiting }
        XCTAssertEqual(session.snapshot.phase, .processing)
        session.cancel()
        await reply.finish("不应插入")
        await waitUntil { await reply.didReturn }
        await Task.yield()
        XCTAssertEqual(session.snapshot.phase, .idle)
        XCTAssertTrue(target.deliveries.isEmpty)
        XCTAssertEqual(target.discarded, 1)
    }

    @MainActor func testRewriteRequiresExplicitConfirmationAndDoesNotRetryUnknownPaste() async {
        let target = TargetDouble()
        target.anchor = FocusAnchor(
            appName: "Editor", bundleIdentifier: "test.editor", isEditable: true, selectedText: "原文"
        )
        target.result = .unknown
        let session = makeSession(RecorderDouble(), target, ProviderDouble { request in
            XCTAssertEqual(request.selectedText, "原文")
            return "成稿"
        })
        var settings = DictationSettings()
        settings.mode = .rewrite

        session.toggle(settings: settings)
        session.toggle(settings: settings)
        await waitUntil { session.snapshot.phase == .preview }
        XCTAssertTrue(target.deliveries.isEmpty)
        XCTAssertTrue(session.snapshot.canReplace)
        session.confirmReplacement()
        await waitUntil { target.deliveries.count == 1 && session.snapshot.phase == .preview }
        XCTAssertFalse(session.snapshot.canReplace)
        session.confirmReplacement()
        XCTAssertEqual(target.deliveries.count, 1)
        XCTAssertEqual(target.deliveries.first?.0, "成稿")
        XCTAssertEqual(target.deliveries.first?.1, true)
    }

    @MainActor func testProtectedControlStopsBeforeRecording() {
        let audio = RecorderDouble()
        let target = TargetDouble()
        target.anchor = FocusAnchor(
            appName: "Editor", bundleIdentifier: "test.editor", isEditable: true, isProtected: true
        )
        let session = makeSession(audio, target, ProviderDouble { _ in
            XCTFail("Protected input must not start a network request.")
            return ""
        })
        session.toggle(settings: DictationSettings())
        XCTAssertEqual(session.snapshot.phase, .failed)
        XCTAssertEqual(audio.starts, 0)
        XCTAssertEqual(target.discarded, 1)
    }

    @MainActor func testFirstKeychainApprovalKeepsTheOriginalEditorAndDoesNotPromptAgain() async {
        let recorder = RecorderDouble()
        let target = TargetDouble()
        let originalEditor = FocusAnchor(appName: "Editor", bundleIdentifier: "test.editor", isEditable: true)
        target.anchor = originalEditor
        var reads = 0
        let session = SessionCoordinator(
            recorder: recorder, target: target, providers: [ProviderDouble { _ in "Original target text" }]
        ) { _ in
            reads += 1
            guard reads == 1 else { throw DictationError.invalidCredential }
            XCTAssertEqual(target.captureCount, 1)
            XCTAssertEqual(recorder.starts, 0)
            target.anchor = FocusAnchor(appName: "SecurityAgent", bundleIdentifier: "com.apple.SecurityAgent", isEditable: false)
            return "test-one-time-authorization"
        }

        session.toggle(settings: DictationSettings())
        XCTAssertEqual(session.snapshot.phase, .recording)
        target.anchor = originalEditor
        session.toggle(settings: DictationSettings())
        await waitUntil { session.snapshot.phase == .idle }

        XCTAssertEqual(reads, 1)
        XCTAssertEqual(target.captureCount, 1)
        XCTAssertEqual(target.deliveryAnchorIDs, [originalEditor.id])
        XCTAssertEqual(target.deliveries.map { $0.0 }, ["Original target text"])
    }

    @MainActor func testKeychainReadFailureDiscardsTheCapturedEditor() {
        let recorder = RecorderDouble()
        let target = TargetDouble()
        let session = SessionCoordinator(
            recorder: recorder, target: target, providers: [ProviderDouble { _ in "Unused" }]
        ) { _ in throw DictationError.invalidCredential }

        session.toggle(settings: DictationSettings())

        XCTAssertEqual(session.snapshot.phase, .failed)
        XCTAssertEqual(target.captureCount, 1)
        XCTAssertEqual(target.discarded, 1)
        XCTAssertEqual(recorder.starts, 0)
        XCTAssertTrue(target.deliveries.isEmpty)
    }

    @MainActor func testDeletingTheKeyBeforeQueuedDispatchInvalidatesPreparedAuthorization() async {
        let target = TargetDouble()
        var key: String? = "test-prepared-key"
        let session = SessionCoordinator(
            recorder: RecorderDouble(), target: target, providers: [ProviderDouble { _ in
                XCTFail("The provider must not receive a request authenticated with a deleted key.")
                return ""
            }]
        ) { _ in key }

        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        key = nil
        session.invalidatePreparedCredential(for: .google)
        await waitUntil { session.snapshot.phase == .failed }

        XCTAssertTrue(session.snapshot.canRetry)
        XCTAssertTrue(target.deliveries.isEmpty)
        XCTAssertEqual(target.captureCount, 1)
    }

    @MainActor func testOrdinaryDictationDeliversOnlyItsFinalText() async {
        let target = TargetDouble()
        let session = makeSession(RecorderDouble(), target, ProviderDouble { _ in "  成稿  " })
        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        await waitUntil { target.deliveries.count == 1 && session.snapshot.phase == .idle }
        XCTAssertEqual(target.deliveries.map { $0.0 }, ["成稿"])
        XCTAssertEqual(target.deliveries.first?.1, false)
    }

    @MainActor func testAcknowledgedPasteClosesPanelWhileKeepingLastResult() async {
        let target = TargetDouble()
        target.result = .pasteRequested
        let session = makeSession(RecorderDouble(), target, ProviderDouble { _ in "测试成稿" })
        var history = [HistoryEntry]()
        session.onResult = { history.append($0) }
        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        await waitUntil { session.snapshot.phase == .idle }

        XCTAssertEqual(target.deliveries.map { $0.0 }, ["测试成稿"])
        XCTAssertEqual(session.snapshot.result, "测试成稿")
        XCTAssertEqual(session.snapshot.message, "已发出粘贴指令")
        XCTAssertEqual(history.map(\.text), ["测试成稿"])
    }

    @MainActor func testRetryRetainsAudioAndInsertsOnlyAfterSuccess() async {
        let recorder = RecorderDouble()
        let target = TargetDouble()
        let probe = RetryProbe()
        var reads = 0
        let session = SessionCoordinator(
            recorder: recorder, target: target, providers: [ProviderDouble { try await probe.process($0) }]
        ) { _ in
            reads += 1
            return "test-credential"
        }

        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        await waitUntil { session.snapshot.phase == .failed && session.snapshot.canRetry }
        XCTAssertTrue(target.deliveries.isEmpty)
        session.retry()
        await waitUntil { session.snapshot.phase == .idle && target.deliveries.count == 1 }

        let submitted = await probe.audioInputs
        XCTAssertEqual(submitted, [Data([1]), Data([1])])
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(recorder.starts, 1)
        XCTAssertEqual(target.deliveries.first?.0, "重试成稿")
    }

    @MainActor func testSilenceDoesNotCallModelOrKeepRetryAudio() {
        let recorder = RecorderDouble()
        recorder.hasSpeech = false
        let target = TargetDouble()
        let session = makeSession(recorder, target, ProviderDouble { _ in
            XCTFail("Silence must not start a network request.")
            return ""
        })

        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())

        XCTAssertEqual(session.snapshot.phase, .idle)
        XCTAssertNil(session.snapshot.result)
        XCTAssertFalse(session.snapshot.canRetry)
        XCTAssertTrue(target.deliveries.isEmpty)
        XCTAssertEqual(target.discarded, 1)
    }

    @MainActor func testEmptyProviderTranscriptsEndWithoutWritingOrHistory() async {
        let variants = [
            ProviderDouble { _ in " \n\t " },
            ProviderDouble { _ in throw DictationError.noTranscript },
        ]
        for provider in variants {
            let target = TargetDouble()
            let session = makeSession(RecorderDouble(), target, provider)
            var history = [HistoryEntry]()
            session.onResult = { history.append($0) }

            session.toggle(settings: DictationSettings())
            session.toggle(settings: DictationSettings())
            XCTAssertEqual(session.snapshot.phase, .processing)
            await waitUntil { session.snapshot.phase == .idle }

            XCTAssertNil(session.snapshot.result)
            XCTAssertFalse(session.snapshot.canRetry)
            XCTAssertTrue(target.deliveries.isEmpty)
            XCTAssertTrue(history.isEmpty)
            XCTAssertEqual(target.discarded, 1)
        }
    }

    @MainActor func testMalformedProviderResponseStillAllowsRetry() async {
        let target = TargetDouble()
        let session = makeSession(RecorderDouble(), target, ProviderDouble { _ in throw DictationError.invalidResponse })

        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        await waitUntil { session.snapshot.phase == .failed }

        XCTAssertTrue(session.snapshot.canRetry)
        XCTAssertTrue(target.deliveries.isEmpty)
    }

    @MainActor func testQuestionResultStaysInPreviewWhenAutoPasteIsOn() async {
        let target = TargetDouble()
        let session = makeSession(RecorderDouble(), target, ProviderDouble { request in
            XCTAssertEqual(request.mode, .ask)
            return "回答"
        })
        var settings = DictationSettings()
        settings.mode = .ask

        session.toggle(settings: settings)
        session.toggle(settings: settings)
        await waitUntil { session.snapshot.phase == .preview }

        XCTAssertEqual(session.snapshot.result, "回答")
        XCTAssertTrue(target.deliveries.isEmpty)
        XCTAssertEqual(target.discarded, 1)
    }

    func testSavedSettingsMigrationAndTranslationPresetOrder() throws {
        let legacy = Data(#"{"provider":"openai","targetLanguage":"Japanese","vocabulary":["SwiftUI"],"autoPaste":false}"#.utf8)
        var settings = try JSONDecoder().decode(DictationSettings.self, from: legacy)
        XCTAssertEqual(settings.provider, .openAI)
        XCTAssertEqual(settings.translationTargets, ["Japanese"])
        XCTAssertEqual(settings.vocabulary, ["SwiftUI"])
        XCTAssertTrue(settings.learnDictionaryCorrections)
        XCTAssertFalse(settings.autoPaste)
        XCTAssertEqual(settings.historyRetention, .days30)
        XCTAssertEqual(settings.shortcuts, DictationSettings.defaultShortcuts)

        settings.translationTargets = ["English", "Japanese", "Korean"]
        settings.learnDictionaryCorrections = false
        settings.shortcuts = [:]
        let roundTrip = try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(roundTrip, settings)
    }

    func testOldDefaultShortcutMigratesWhileCustomAndRemovedBindingsSurvive() throws {
        let oldDictation = ShortcutBinding(keyCode: 49, modifiers: 3, label: "⌃⌥Space")
        let custom = ShortcutBinding(keyCode: 32, modifiers: 3, label: "⌃⌥U")
        let reserved = ShortcutBinding(keyCode: 49, modifiers: ShortcutModifier.function, label: "Fn + Space")
        var saved = DictationSettings()
        saved.shortcuts = [
            .dictate: [oldDictation, custom],
            .translate: [reserved],
            .ask: [.init(keyCode: 12, modifiers: 3, label: "⌃⌥Q")],
        ]
        let data = try JSONEncoder().encode(saved)
        var oldFile = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        oldFile.removeValue(forKey: "shortcutDefaultsRevision")
        let migrated = try JSONDecoder().decode(DictationSettings.self, from: JSONSerialization.data(withJSONObject: oldFile))

        let fnOnly = try XCTUnwrap(DictationSettings.defaultShortcuts[.dictate]?.first)
        XCTAssertEqual(migrated.shortcuts[.dictate], [fnOnly, custom])
        XCTAssertEqual(migrated.shortcuts[.translate], [reserved])
        XCTAssertEqual(migrated.shortcuts[.ask], saved.shortcuts[.ask])
        XCTAssertNil(migrated.shortcuts[.rewrite])
        XCTAssertEqual(try JSONDecoder().decode(DictationSettings.self, from: data), saved)
    }

    @MainActor func testMissingAccessibilityShowsActionAndKeepsResultAvailable() async {
        let recorder = RecorderDouble()
        let target = TargetDouble()
        target.anchor = nil
        let session = SessionCoordinator(
            recorder: recorder, target: target, providers: [ProviderDouble { _ in "可复制" }],
            accessibilityAllowed: { false }, keyForProvider: { _ in "test-credential" }
        )
        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        await waitUntil { session.snapshot.phase == .preview }

        XCTAssertTrue(session.snapshot.needsAccessibility)
        XCTAssertEqual(session.snapshot.result, "可复制")
        XCTAssertTrue(target.deliveries.isEmpty)
    }

    @MainActor func testLanguageAndVocabularyReachProviderAndHistoryReceivesOneCleanResult() async {
        let session = makeSession(RecorderDouble(), TargetDouble(), ProviderDouble { request in
            XCTAssertEqual(request.languageHint, "yue-Hant-HK")
            XCTAssertEqual(request.writingVariant, "zh-Hant-HK")
            XCTAssertEqual(request.vocabulary, ["Voice Draft"])
            return "  語音稿  "
        })
        var entries = [HistoryEntry]()
        session.onResult = { entries.append($0) }
        var settings = DictationSettings()
        settings.languageHint = "yue-Hant-HK"
        settings.writingVariant = "zh-Hant-HK"
        settings.vocabulary = ["Voice Draft"]

        session.toggle(settings: settings)
        session.toggle(settings: settings)
        await waitUntil { session.snapshot.phase == .idle }

        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.text, "語音稿")
        XCTAssertEqual(entries.first?.appName, "Editor")
        XCTAssertEqual(entries.first?.audioDuration, 1)
    }

    @MainActor private func makeSession(
        _ recorder: RecorderDouble, _ target: TargetDouble, _ provider: ProviderDouble
    ) -> SessionCoordinator {
        SessionCoordinator(recorder: recorder, target: target, providers: [provider]) { _ in "test-credential" }
    }

    @MainActor private func waitUntil(_ predicate: @escaping @MainActor () async -> Bool) async {
        for _ in 0..<200 {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for session state")
    }
}

@MainActor private final class RecorderDouble: AudioRecorder {
    var starts = 0
    var hasSpeech = true

    func start() throws { starts += 1 }
    func stop() throws -> AudioRecording {
        AudioRecording(wav: Data([1]), duration: 1, hasSpeech: hasSpeech)
    }
    func cancel() {}
}

@MainActor private final class TargetDouble: TextTargeting {
    var anchor: FocusAnchor? = FocusAnchor(appName: "Editor", bundleIdentifier: "test.editor", isEditable: true)
    var deliveries: [(String, Bool)] = []
    var discarded = 0
    var captureCount = 0
    var deliveryAnchorIDs: [UUID] = []
    var result: DeliveryResult = .inserted
    var manualResult: DeliveryResult = .previewRequired
    var manualPastes: [(String, UUID)] = []

    func capture(includeSelection: Bool) -> FocusAnchor? {
        captureCount += 1
        return anchor
    }
    func deliver(_ text: String, to anchor: FocusAnchor, replaceSelection: Bool) async -> DeliveryResult {
        deliveryAnchorIDs.append(anchor.id)
        deliveries.append((text, replaceSelection))
        return result
    }
    func pasteManually(_ text: String, to anchor: FocusAnchor) async -> DeliveryResult {
        manualPastes.append((text, anchor.id))
        return manualResult
    }
    func discard(_ anchor: FocusAnchor) { discarded += 1 }
}

private struct ProviderDouble: SpeechProvider {
    let id: ProviderID = .google
    let operation: @Sendable (ProviderRequest) async throws -> String
    init(_ operation: @escaping @Sendable (ProviderRequest) async throws -> String) { self.operation = operation }
    func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
        try await operation(request)
    }
}

private actor RetryProbe {
    private(set) var audioInputs = [Data]()

    func process(_ request: ProviderRequest) throws -> String {
        audioInputs.append(request.audio.wav)
        if audioInputs.count == 1 { throw DictationError.networkUnavailable }
        return "重试成稿"
    }
}

private actor PendingReply {
    private var continuation: CheckedContinuation<String, Never>?
    private(set) var didReturn = false
    var isWaiting: Bool { continuation != nil }
    func get() async -> String {
        let value = await withCheckedContinuation { continuation = $0 }
        didReturn = true
        return value
    }
    func finish(_ value: String) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}
