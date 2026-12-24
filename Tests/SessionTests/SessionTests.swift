import AppUI
import CryptoKit
import DictationContracts
@testable import LocalData
import Foundation
import SessionCore
import XCTest

final class SessionTests: XCTestCase {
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

    @MainActor func testCredentialLookupKeepsTheOriginalEditorAndReadsOnlyOnce() async {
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

    @MainActor func testCredentialReadFailureDiscardsTheCapturedEditor() {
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
        XCTAssertTrue(session.snapshot.needsResultRecovery)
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

    @MainActor func testDirectTranslationAndRewriteKeepTheirOwnStartSnapshot() async {
        for mode in [DictationMode.translate, .rewrite] {
            let target = TargetDouble()
            target.anchor = FocusAnchor(appName: "Editor", bundleIdentifier: "fixture",
                                        isEditable: true, selectedText: "original selection")
            let session = makeSession(RecorderDouble(), target, ProviderDouble { request in
                XCTAssertEqual(request.mode, mode)
                XCTAssertEqual(request.selectedText, mode == .rewrite ? "original selection" : nil)
                XCTAssertEqual(request.targetLanguage, "French")
                XCTAssertEqual(request.route(for: .google).modelID, "gemini-3.6-flash")
                request.trace.record(request.route(for: .google).modelID)
                return "Bonjour"
            })
            let archive = ArchiveProbe()
            session.onArchive = archive.receive
            var settings = DictationSettings()
            settings.autoPaste = false
            settings.mode = mode
            settings.googleModel = .transcribe
            settings.targetLanguage = "French"
            if mode == .translate { settings.googleTranslationModel = .flash36 }
            else { settings.googleRewriteModel = .flash36 }
            session.toggle(settings: settings)
            settings.googleTranslationModel = .flash38
            settings.googleRewriteModel = .flash38
            settings.targetLanguage = "German"
            session.toggle(settings: settings)
            await waitUntil { session.snapshot.phase == .preview }
            XCTAssertEqual(archive.entries.first?.original?.models, ["gemini-3.6-flash"])
            XCTAssertEqual(archive.entries.first?.original?.thinkingLevel, "low")
            XCTAssertTrue(target.deliveries.isEmpty)
        }
    }

    @MainActor func testAskUsesStartSnapshotAndOnlyAllowedSelection() async {
        for allowed in [true, false] {
            let target = TargetDouble()
            target.anchor = FocusAnchor(appName: "Test", bundleIdentifier: "fixture",
                isEditable: true, selectedText: "selection")
            let session = makeSession(RecorderDouble(), target, ProviderDouble { request in
                XCTAssertEqual(request.mode, .ask)
                XCTAssertEqual(request.selectedText, allowed ? "selection" : nil)
                XCTAssertEqual(request.googleModel, .transcribe)
                XCTAssertEqual(request.googlePolishModel, .flash35Lite)
                XCTAssertEqual(request.googleAskModel, .flash36)
                request.trace.record(request.googleAskModel.modelID)
                return "answer"
            })
            let archive = ArchiveProbe()
            session.onArchive = archive.receive
            var settings = DictationSettings()
            settings.mode = .ask
            settings.googleModel = .transcribe
            settings.googleAskModel = .flash36
            settings.googlePolishModel = .flash35Lite
            settings.useSelectionForAsk = allowed
            session.toggle(settings: settings)
            settings.googleAskModel = .flash38
            settings.googlePolishModel = .flash36
            session.toggle(settings: settings)
            await waitUntil { target.deliveries.count == 1 && session.snapshot.phase == .idle }
            XCTAssertEqual(archive.entries.first?.requiresSelection, allowed)
            XCTAssertEqual(archive.entries.first?.original?.models, ["gemini-3.6-flash"])
            XCTAssertEqual(target.deliveries.count, 1)
            XCTAssertEqual(target.deliveries.first?.0, "answer")
            XCTAssertEqual(target.deliveries.first?.1, false)
        }
    }

    @MainActor func testQuestionResultAutoPastesIntoEditableFieldAndPreviewsWhenDisabledOrUneditable() async {
        // 1. autoPaste == true + editable field -> auto-pastes answer directly without replacing selection
        let editableTarget = TargetDouble()
        editableTarget.anchor = FocusAnchor(appName: "Editor", bundleIdentifier: "test.editor", isEditable: true)
        let pasteSession = makeSession(RecorderDouble(), editableTarget, ProviderDouble { request in
            XCTAssertEqual(request.mode, .ask)
            return "李渊"
        })
        var pasteSettings = DictationSettings()
        pasteSettings.mode = .ask
        pasteSettings.autoPaste = true

        pasteSession.toggle(settings: pasteSettings)
        pasteSession.toggle(settings: pasteSettings)
        await waitUntil { editableTarget.deliveries.count == 1 && pasteSession.snapshot.phase == .idle }
        XCTAssertEqual(editableTarget.deliveries.first?.0, "李渊")
        XCTAssertEqual(editableTarget.deliveries.first?.1, false)
        XCTAssertEqual(pasteSession.snapshot.result, "李渊")

        // 2. autoPaste == false -> stays in preview without writing back
        let disabledTarget = TargetDouble()
        disabledTarget.anchor = FocusAnchor(appName: "Editor", bundleIdentifier: "test.editor", isEditable: true)
        let previewSession = makeSession(RecorderDouble(), disabledTarget, ProviderDouble { request in
            XCTAssertEqual(request.mode, .ask)
            return "李渊"
        })
        var previewSettings = DictationSettings()
        previewSettings.mode = .ask
        previewSettings.autoPaste = false

        previewSession.toggle(settings: previewSettings)
        previewSession.toggle(settings: previewSettings)
        await waitUntil { previewSession.snapshot.phase == .preview }
        XCTAssertEqual(previewSession.snapshot.result, "李渊")
        XCTAssertTrue(disabledTarget.deliveries.isEmpty)
        XCTAssertEqual(disabledTarget.discarded, 1)

        // 3. autoPaste == true + non-editable field -> falls back to preview safely
        let readOnlyTarget = TargetDouble()
        readOnlyTarget.anchor = FocusAnchor(appName: "Reader", bundleIdentifier: "test.reader", isEditable: false)
        let fallbackSession = makeSession(RecorderDouble(), readOnlyTarget, ProviderDouble { request in
            XCTAssertEqual(request.mode, .ask)
            return "李渊"
        })
        fallbackSession.toggle(settings: pasteSettings)
        fallbackSession.toggle(settings: pasteSettings)
        await waitUntil { fallbackSession.snapshot.phase == .preview }
        XCTAssertEqual(fallbackSession.snapshot.result, "李渊")
        XCTAssertTrue(readOnlyTarget.deliveries.isEmpty)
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
            XCTAssertEqual(request.vocabulary, ["HeyType"])
            return "  語音稿  "
        })
        var entries = [HistoryEntry]()
        session.onResult = { entries.append($0) }
        var settings = DictationSettings()
        settings.languageHint = "yue-Hant-HK"
        settings.writingVariant = "zh-Hant-HK"
        settings.vocabulary = ["HeyType"]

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
    var processesOffMain = false
    var stops = 0
    var hasSpeech = true
    var wav = Data([1])
    var startError: DictationError?
    var stopError: DictationError?

    func start() throws {
        starts += 1
        if let startError { throw startError }
    }
    func stop() throws -> AudioRecording {
        stops += 1
        if let stopError { throw stopError }
        return AudioRecording(wav: wav, duration: 1, hasSpeech: hasSpeech)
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

    func capture(includeSelection: Bool) -> FocusAnchor? {
        captureCount += 1
        return anchor
    }
    func deliver(_ text: String, to anchor: FocusAnchor, replaceSelection: Bool) async -> DeliveryResult {
        deliveryAnchorIDs.append(anchor.id)
        deliveries.append((text, replaceSelection))
        return result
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

/// Observe the same event sequence that drives HistoryController, independent of onResult.
@MainActor private final class ArchiveProbe {
    var entries: [HistoryEntry] = []
    var events: [String] = []
    var audio: [UUID: Data] = [:]

    func receive(_ event: HistoryEvent) {
        XCTAssertTrue(event.apply(to: &entries))
        switch event {
        case let .begin(entry, wav):
            events.append("begin")
            XCTAssertEqual(entry.status, .processing)
            XCTAssertEqual(entry.hasAudio, wav != nil)
            audio[entry.id] = wav
        case let .complete(_, attempt): events.append(attempt.status.rawValue)
        case let .delivery(_, status): events.append(status)
        case let .abandon(id):
            events.append("abandon")
            audio[id] = nil
        default: XCTFail("Unexpected coordinator event")
        }
    }
}

extension SessionTests {
    @MainActor func testHT02CDisabledArchiveAllowsDictationAndTransientRetryOnly() async {
        var settings = DictationSettings()
        settings.historyRetention = .disabled
        settings.saveFinalText = true
        XCTAssertFalse(settings.savesSubmission)
        XCTAssertTrue(settings.observesSubmission)
        settings.learnDictionaryCorrections = false
        XCTAssertFalse(settings.observesSubmission)

        for shouldRetry in [false, true] {
            let probe = RetryProbe()
            let target = TargetDouble()
            let session = makeSession(RecorderDouble(), target, ProviderDouble { request in
                if shouldRetry { return try await probe.process(request) }
                return "首稿"
            })
            session.onArchive = { _ in XCTFail("Disabled history received an archive event") }
            session.toggle(settings: settings)
            session.toggle(settings: settings)
            if shouldRetry {
                await waitUntil { session.snapshot.canRetry }
                XCTAssertTrue(target.deliveries.isEmpty)
                session.retry()
            }
            await waitUntil { session.snapshot.phase == .idle }
            XCTAssertEqual(target.deliveries.map(\.0), [shouldRetry ? "重试成稿" : "首稿"])
            XCTAssertFalse(session.snapshot.canRetry)
            session.retry()
            XCTAssertEqual(session.snapshot.phase, .idle)
            let sent = await probe.audioInputs
            XCTAssertEqual(sent.count, shouldRetry ? 2 : 0)
        }
    }

    @MainActor func testHT05HistoryTakeoverDismissesOnlyItsOwnRetryAndNeverReinserts() async throws {
        let target = TargetDouble()
        let probe = RetryProbe()
        let session = makeSession(RecorderDouble(), target, ProviderDouble { try await probe.process($0) })
        let archive = ArchiveProbe()
        session.onArchive = archive.receive
        session.toggle(settings: .init())
        session.toggle(settings: .init())
        await waitUntil { session.snapshot.canRetry }
        let entry = try XCTUnwrap(archive.entries.first)
        XCTAssertTrue(session.prepareHistoryRetry(for: UUID()))
        XCTAssertTrue(session.snapshot.canRetry)
        XCTAssertTrue(session.prepareHistoryRetry(for: entry.id))
        XCTAssertEqual(session.snapshot.phase, .idle)
        session.retry()
        let calls = await probe.audioInputs
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(target.deliveries.isEmpty)
        XCTAssertEqual(archive.entries.count, 1)
    }

    @MainActor func testHT05BSessionRetryAppendsWithoutASecondRecording() async throws {
        let probe = RetryProbe()
        let archive = ArchiveProbe()
        let target = TargetDouble()
        let session = makeSession(RecorderDouble(), target, ProviderDouble { try await probe.process($0) })
        session.onArchive = archive.receive
        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        await waitUntil { session.snapshot.canRetry }
        let failed = try XCTUnwrap(archive.entries.first)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertNotNil(failed.original?.error)
        session.retry()
        session.retry()
        await waitUntil { session.snapshot.phase == .idle }
        XCTAssertEqual(archive.events, ["begin", "failed", "success", "inserted"])
        XCTAssertEqual(archive.entries.map(\.id), [failed.id])
        XCTAssertEqual(archive.entries.first?.date, failed.date)
        XCTAssertEqual(archive.entries.first?.attempts.first, failed.original)
        XCTAssertEqual(archive.entries.first?.original?.text, "重试成稿")
        XCTAssertEqual(archive.audio, [failed.id: Data([1])])
        XCTAssertEqual(target.deliveries.count, 1)
    }

    @MainActor func testHT05BHistoryRetryPreservesFirstSuccessAndCannotReviveDeletedOrExpiredAudio() async throws {
        for expires in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let key = P256.KeyAgreement.PrivateKey()
            let device = DeviceAgreement { _, peer in (Data([1]), try key.sharedSecretFromKeyAgreement(with: peer)) }
            // Keep all rows initially, then shorten to a day against a two-day-ahead clock.
            let future = Date().addingTimeInterval(2 * 86_400)
            let store = LocalHistory(fileURL: root.appendingPathComponent("test.json"), device: device, now: { future })
            var settings = DictationSettings()
            settings.historyRetention = .forever
            let model = PreferencesModel(settings: settings)
            model.page = .history
            let controller = HistoryController(model: model, store: store)
            let target = TargetDouble()
            let recorder = RecorderDouble()
            let wav = retrySpeechFixture()
            recorder.wav = wav
            let session = makeSession(recorder, target, ProviderDouble { _ in throw DictationError.networkUnavailable })
            session.onArchive = { controller.enqueue($0) }
            session.toggle(settings: settings)
            session.toggle(settings: settings)
            await waitUntil { session.snapshot.canRetry && !controller.busy }
            let initial = try XCTUnwrap(model.history.first)
            XCTAssertEqual(initial.status, .failed)
            XCTAssertTrue(initial.hasAudio)
            let id = initial.id
            for text in ["首次成功", "第二次成功"] {
                controller.retry(id, using: ProviderDouble { request in
                    XCTAssertEqual(request.audio.wav, wav)
                    return text
                }, mode: .dictate) { "test-key" }
                controller.retry(id, using: ProviderDouble { _ in
                    XCTFail("Duplicate retry was dispatched")
                    return ""
                }, mode: .dictate) { "test-key" }
                await waitUntil { model.retrying.isEmpty && !controller.busy }
                XCTAssertEqual(model.history.map(\.text), ["首次成功"])
                XCTAssertEqual(model.history.first?.attempts.last?.text, text)
            }
            let archived = try XCTUnwrap(store.load(retention: .forever).first)
            XCTAssertEqual(archived.attempts.map(\.status), [.failed, .success, .success])
            XCTAssertEqual(archived.original?.text, "首次成功")
            XCTAssertEqual(archived.attempts.first?.error, initial.attempts.first?.error)
            XCTAssertEqual(try store.wav(for: id), wav)
            XCTAssertTrue(target.deliveries.isEmpty)

            let delayed = PendingReply()
            controller.retry(id, using: ProviderDouble { _ in await delayed.get() }, mode: .dictate) { "test-key" }
            await waitUntil { await delayed.isWaiting }
            if expires {
                model.settings.historyRetention = .day1
                controller.enqueue()
            } else {
                model.onDeleteHistory(id)
            }
            await waitUntil { model.history.isEmpty && !controller.busy }
            await delayed.finish("迟到回调")
            await waitUntil { model.retrying.isEmpty && !controller.busy }
            XCTAssertTrue(model.history.isEmpty)
            XCTAssertTrue(try store.load(retention: .forever).isEmpty)
            let file = root.appendingPathComponent("test.archive/\(id.uuidString).flac.enc")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertTrue(target.deliveries.isEmpty)
        }
    }

    @MainActor func testHT06ASilenceKeepsPlayableAudioAndRemainsSilentOnExplicitRetry() throws {
        let recorder = RecorderDouble()
        recorder.wav = HistoryAudio.header(pcmBytes: 32_000) + Data(repeating: 0, count: 32_000)
        recorder.hasSpeech = false
        let archive = ArchiveProbe()
        let target = TargetDouble()
        let session = makeSession(recorder, target, ProviderDouble { _ in
            XCTFail("Silent audio must not be uploaded automatically")
            return ""
        })
        session.onArchive = archive.receive
        session.toggle(settings: DictationSettings())
        session.toggle(settings: DictationSettings())
        XCTAssertEqual(archive.events, ["begin", "silent"])
        XCTAssertEqual(session.snapshot.phase, .idle)
        XCTAssertFalse(session.snapshot.canRetry)
        XCTAssertTrue(target.deliveries.isEmpty)
        let entry = try XCTUnwrap(archive.entries.first)
        XCTAssertTrue(entry.hasAudio)
        XCTAssertTrue(entry.attempts.first?.models.isEmpty == true)
        let bytes = try XCTUnwrap(archive.audio[entry.id])
        XCTAssertEqual(bytes, recorder.wav)
        let retry = try HistoryPipeline.retryRequest(for: entry, wav: bytes, mode: .dictate, settings: DictationSettings())
        XCTAssertFalse(retry.audio.hasSpeech)
        XCTAssertEqual(retry.audio.wav, bytes)
    }

    @MainActor func testHT06AZeroBytesAndDeviceFailuresHaveNoRetryOrRecording() throws {
        for condition in ["zero", "noSamples", "device", "stop"] {
            let recorder = RecorderDouble()
            switch condition {
            case "zero": recorder.wav = Data()
            case "noSamples": recorder.stopError = .emptyAudio
            case "device": recorder.startError = .audioUnavailable
            default: recorder.stopError = .recordingFailed
            }
            let archive = ArchiveProbe()
            let target = TargetDouble()
            let session = makeSession(recorder, target, ProviderDouble { _ in
                XCTFail("A device error reached a provider")
                return ""
            })
            session.onArchive = archive.receive
            session.toggle(settings: DictationSettings())
            if session.snapshot.phase == .recording { session.toggle(settings: DictationSettings()) }
            XCTAssertEqual(archive.events, ["begin", "failed"])
            XCTAssertTrue(archive.audio.isEmpty)
            XCTAssertFalse(session.snapshot.canRetry)
            XCTAssertTrue(target.deliveries.isEmpty)
            let entry = try XCTUnwrap(archive.entries.first)
            XCTAssertFalse(entry.hasAudio)
            let cause: DictationError = condition == "device" ? .audioUnavailable : .recordingFailed
            XCTAssertEqual(entry.original?.error, cause.description(in: .chinese))
            XCTAssertEqual(session.snapshot.phase, .failed)
            XCTAssertEqual(session.snapshot.message, cause.description(in: .chinese))
            do {
                _ = try HistoryPipeline.retryRequest(for: entry, wav: Data(), mode: .dictate, settings: DictationSettings())
                XCTFail("A missing recording cannot be retried")
            } catch let error as DictationError { XCTAssertEqual(error, .invalidRequest) }
        }
    }

    @MainActor func testHT06BEmptySpeechResultIsQuietAndDistinctFromServiceFailure() async throws {
        let failures: [DictationError] = [.networkUnavailable, .quotaExceeded, .providerUnavailable(status: 503)]
        let variants: [(ProviderDouble, DictationError?)] = [
            (ProviderDouble { _ in "" }, nil), (ProviderDouble { _ in " \n " }, nil),
            (ProviderDouble { _ in throw DictationError.noTranscript }, nil)
        ] + failures.map { failure in (ProviderDouble { _ in throw failure }, failure) }
        for (provider, failure) in variants {
            let archive = ArchiveProbe()
            let target = TargetDouble()
            let session = makeSession(RecorderDouble(), target, provider)
            session.onArchive = archive.receive
            session.toggle(settings: DictationSettings())
            session.toggle(settings: DictationSettings())
            await waitUntil { session.snapshot.phase != .processing }
            XCTAssertEqual(archive.events, ["begin", failure == nil ? "empty" : "failed"])
            let entry = try XCTUnwrap(archive.entries.first)
            XCTAssertEqual(entry.original?.error, failure?.description(in: .chinese))
            XCTAssertEqual(archive.audio[entry.id], Data([1]))
            XCTAssertTrue(entry.text.isEmpty)
            XCTAssertNil(session.snapshot.result)
            XCTAssertEqual(session.snapshot.phase, failure == nil ? .idle : .failed)
            XCTAssertEqual(session.snapshot.canRetry, failure != nil)
            XCTAssertTrue(target.deliveries.isEmpty)
        }
    }

    @MainActor func testHT06CCancelDuringRecordingOrProcessingDiscardsArchiveAndLateReply() async {
        for duringProcessing in [false, true] {
            let reply = PendingReply()
            let target = TargetDouble()
            let archive = ArchiveProbe()
            let session = makeSession(RecorderDouble(), target, ProviderDouble { _ in await reply.get() })
            session.onArchive = archive.receive
            session.toggle(settings: DictationSettings())
            if duringProcessing {
                session.toggle(settings: DictationSettings())
                await waitUntil { await reply.isWaiting }
                XCTAssertEqual(archive.entries.first?.status, .processing)
            }
            session.cancel()
            if duringProcessing {
                await reply.finish("迟到结果")
                await waitUntil { await reply.didReturn }
                await Task.yield()
            }
            XCTAssertEqual(archive.events, duringProcessing ? ["begin", "abandon"] : [])
            XCTAssertTrue(archive.entries.isEmpty)
            XCTAssertTrue(archive.audio.isEmpty)
            XCTAssertTrue(target.deliveries.isEmpty)
            XCTAssertEqual(session.snapshot.phase, .idle)
            XCTAssertFalse(session.snapshot.canRetry)
        }
    }

    @MainActor func testHT06CWritebackReceiptNeverReplacesRecognizedTextOrPastesTwice() async throws {
        for result in [DeliveryResult.inserted, .pasteRequested, .previewRequired, .unknown] {
            let archive = ArchiveProbe()
            let target = TargetDouble()
            target.result = result
            let session = makeSession(RecorderDouble(), target, ProviderDouble { _ in " 首稿 " })
            session.onArchive = archive.receive
            session.toggle(settings: DictationSettings())
            session.toggle(settings: DictationSettings())
            await waitUntil { archive.entries.first?.delivery != nil }
            let entry = try XCTUnwrap(archive.entries.first)
            XCTAssertEqual(archive.events, ["begin", "success", String(describing: result)])
            XCTAssertEqual(entry.status, .success)
            XCTAssertEqual(entry.id, target.anchor?.id)
            XCTAssertEqual(entry.text, "首稿")
            XCTAssertEqual(entry.delivery, String(describing: result))
            XCTAssertEqual(session.snapshot.result, entry.text)
            let success = result == .inserted || result == .pasteRequested
            XCTAssertEqual(session.snapshot.phase, success ? .idle : .preview)
            session.retry()
            XCTAssertEqual(target.deliveries.map(\.0), ["首稿"])
        }
    }
}

extension SessionTests {
    @MainActor func testT01CountdownAndTimerUseSameFiveMinuteLimit() {
        for time in [1.0, 59, 119, 120, 121, 269.99, 300, 301] {
            XCTAssertNil(SessionCoordinator.countdown(elapsed: time))
        }
        XCTAssertEqual(SessionCoordinator.countdown(elapsed: 270), 30)
        XCTAssertEqual(SessionCoordinator.countdown(elapsed: 299.9), 1)
    }

    @MainActor func testT02AutoStopOnlyOnceAndPreserveSettingsSnapshot() async throws {
        let mic = RecorderDouble(), target = TargetDouble()
        mic.processesOffMain = true
        let history = ArchiveProbe()
        let session = SessionCoordinator(recorder: mic, target: target, providers: [ProviderDouble { req in
            XCTAssertEqual(req.googleModel, .flash36)
            XCTAssertEqual(req.vocabulary, ["before"])
            req.trace.record(req.googleModel.modelID)
            return "once"
        }], maximumDuration: 0.04) { _ in "test" }
        session.onArchive = history.receive
        var settings = DictationSettings()
        settings.googleModel = .flash36
        settings.vocabulary = ["before"]
        session.toggle(settings: settings)
        settings.googleModel = .transcribe
        settings.vocabulary.append("after")
        await waitUntil { target.deliveries.count == 1 }
        session.interruptRecording()
        XCTAssertEqual(mic.stops, 1)
        XCTAssertEqual(target.deliveries.count, 1)
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(history.entries.first?.original?.vocabularySent, 1)
        XCTAssertEqual(history.entries.first?.original?.thinkingLevel, "minimal")
    }

    @MainActor func testT03InterruptedCaptureCanRecoverWithoutAutomaticUpload() async throws {
        let mic = RecorderDouble(), target = TargetDouble()
        let history = ArchiveProbe()
        let session = makeSession(mic, target, ProviderDouble { _ in XCTFail("Unrequested upload"); return "" })
        session.onArchive = history.receive
        session.toggle(settings: .init())
        session.interruptRecording()
        session.interruptRecording()
        XCTAssertTrue(session.snapshot.canRetry)
        XCTAssertEqual(history.entries.first?.status, .failed)
        XCTAssertEqual(history.entries.first?.hasAudio, true)
        XCTAssertEqual(mic.stops, 1)
        XCTAssertTrue(target.deliveries.isEmpty)
        session.cancel()
        XCTAssertEqual(session.snapshot.phase, .idle)
    }

    @MainActor func testA01SilentHistoryRetryRequiresNeitherKeyNorNetwork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secret = P256.KeyAgreement.PrivateKey()
        let device = DeviceAgreement { _, peer in (Data([1]), try secret.sharedSecretFromKeyAgreement(with: peer)) }
        let store = LocalHistory(fileURL: root.appendingPathComponent("test.json"), device: device)
        let model = PreferencesModel(settings: .init())
        model.page = .history
        let controller = HistoryController(model: model, store: store)
        let entry = HistoryEntry(mode: .dictate, provider: .google, appName: nil, text: "", audioDuration: 1, status: .silent, hasAudio: true)
        let wav = SpeechAudio.wav(pcm: .init(repeating: 0, count: 16_000))
        controller.enqueue(.begin(entry, wav))
        await withCheckedContinuation { c in controller.flush { c.resume() } }
        controller.retry(entry.id, using: ProviderDouble { _ in XCTFail("Unexpected request"); return "" }, mode: .dictate) {
            XCTFail("Unexpected key lookup")
            return nil
        }
        await waitUntil { model.retrying.isEmpty && !controller.busy }
        XCTAssertEqual(model.history.first?.attempts.last?.status, .silent)
        XCTAssertEqual(model.history.first?.attempts.last?.vocabularySent, 0)
        XCTAssertEqual(try store.wav(for: entry.id), wav)
    }
}
