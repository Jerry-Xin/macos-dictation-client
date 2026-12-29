import AppUI
import AudioCapture
import CryptoKit
import DictationContracts
import Foundation
import HeyTypeCloud
import SessionCore
import XCTest

@testable import LocalData

final class ExperienceUpgradeSessionTests: XCTestCase {
    // MARK: - P0-1 Live Streaming & Seamless Mid-Stream Batch Fallback

    @MainActor func testLiveStreamingDeliversIncrementalPartialsAndFinalPolishedTextInOneHistoryEntry() async throws {
        let recorder = UpgradeRecorderDouble()
        let target = UpgradeStreamingTargetDouble()
        target.anchor = FocusAnchor(appName: "Notes", bundleIdentifier: "com.apple.Notes", isEditable: true)

        let rtSession = FakeRealtimeSession(
            partials: [
                StreamingTranscript(committed: "今天下午", tail: "三点"),
                StreamingTranscript(committed: "今天下午三点", tail: "开会"),
            ],
            finalOutcome: .success(RealtimeResult(
                rawTranscript: "今天下午三点开会",
                finalText: "今天下午 3:00 开会。",
                models: ["gemini-transcribe-live-1", "gemini-4-hydrogen"]
            ))
        )
        let rtProvider = FakeRealtimeProvider(session: rtSession)
        let batchProvider = UpgradeBatchProviderDouble { _ in
            XCTFail("Batch provider must not run when realtime session succeeds")
            return ""
        }

        let coordinator = SessionCoordinator(
            recorder: recorder,
            target: target,
            providers: [batchProvider],
            realtimeProviders: [.google: rtProvider],
            keyForProvider: { _ in "test-google-key" }
        )
        var historyEvents: [HistoryEvent] = []
        coordinator.onArchive = { historyEvents.append($0) }

        var settings = DictationSettings()
        settings.provider = .google
        settings.realtimeStreamingEnabled = true

        coordinator.toggle(settings: settings)
        XCTAssertEqual(coordinator.snapshot.phase, .recording)
        XCTAssertEqual(target.beginStreamingCount, 1)

        // Emit two 100 ms PCM frames while recording
        recorder.emitChunk(Data(repeating: 1, count: RealtimeAudio.frameBytes))
        recorder.emitChunk(Data(repeating: 2, count: RealtimeAudio.frameBytes))
        await waitCondition { target.streamUpdates.count >= 2 }
        XCTAssertEqual(target.streamUpdates.last?.text, "今天下午三点开会")

        coordinator.toggle(settings: settings)
        await waitCondition { coordinator.snapshot.phase == .idle }

        XCTAssertEqual(target.finishedFinals, ["今天下午 3:00 开会。"])
        let receivedChunks = await rtSession.receivedChunkCount
        XCTAssertGreaterThanOrEqual(receivedChunks, 2)

        let begins = historyEvents.compactMap { event -> UUID? in
            if case .begin(let entry, _) = event { return entry.id }
            return nil
        }
        let completes = historyEvents.compactMap { event -> (UUID, HistoryAttempt)? in
            if case .complete(let id, let attempt) = event { return (id, attempt) }
            return nil
        }
        XCTAssertEqual(begins.count, 1)
        XCTAssertEqual(completes.count, 1)
        XCTAssertEqual(begins.first, completes.first?.0)
        XCTAssertEqual(completes.first?.1.text, "今天下午 3:00 开会。")
    }

    @MainActor func testStopDrainsAllStreamingChunksAndTailInStrictFIFOOrderBeforeFinish() async throws {
        // 1. Verify LiveStreamProcessor emits full 100 ms frames via onChunk and returns the < 100 ms tail once (zero duplication).
        let emittedFrames = LockedBox<[Data]>([])
        let processor = try LiveStreamProcessor(sourceRate: 48_000) { frame in
            emittedFrames.withValue { $0.append(frame) }
        }
        // 250 ms at 48 kHz = 12,000 float samples -> 2 full 100 ms (3,200 B) frames + ~1,600 B tail
        let sine: [Float] = (0..<12_000).map { i in sin(Float(i) * 0.1) * 0.25 }
        processor.enqueue(sine)
        let tail = processor.flushRemaining()
        XCTAssertEqual(emittedFrames.value.count, 2)
        XCTAssertTrue(emittedFrames.value.allSatisfy { $0.count == RealtimeAudio.frameBytes })
        let unwrappedTail = try XCTUnwrap(tail)
        XCTAssertGreaterThan(unwrappedTail.count, 0)
        XCTAssertLessThan(unwrappedTail.count, RealtimeAudio.frameBytes)

        // 2. Verify SessionCoordinator.stop() drains every live chunk + tailChunk in exact FIFO sequence BEFORE finish().
        let recorder = UpgradeRecorderDouble()
        recorder.tailChunk = Data([99, 100])
        let target = UpgradeStreamingTargetDouble()
        target.anchor = FocusAnchor(appName: "Notes", bundleIdentifier: "com.apple.Notes", isEditable: true)

        let rtSession = FakeRealtimeSession(
            partials: [StreamingTranscript(committed: "测试尾音不丢字", tail: "")],
            finalOutcome: .success(RealtimeResult(
                rawTranscript: "测试尾音不丢字",
                finalText: "测试尾音不丢字。",
                models: ["qwen-audio-3.1-asr-flash-streaming", "qwen3.8-flash"]
            ))
        )
        let rtProvider = FakeRealtimeProvider(session: rtSession)
        let batchProvider = UpgradeBatchProviderDouble { _ in "" }

        let coordinator = SessionCoordinator(
            recorder: recorder,
            target: target,
            providers: [batchProvider],
            realtimeProviders: [.qwen: rtProvider],
            keyForProvider: { _ in "test-qwen-key" }
        )

        var settings = DictationSettings()
        settings.provider = .qwen
        settings.realtimeStreamingEnabled = true

        coordinator.toggle(settings: settings)
        XCTAssertEqual(coordinator.snapshot.phase, .recording)

        for tag: UInt8 in 1...8 {
            recorder.emitChunk(Data([tag]))
        }
        // Immediately press hotkey a second time to stop without artificial sleep:
        // every queued chunk + tailChunk must still arrive in exact FIFO order before finish().
        coordinator.toggle(settings: settings)
        await waitCondition { coordinator.snapshot.phase == .idle }

        let receivedBeforeFinish = await rtSession.chunksBeforeFinish
        let expected = (1...8).map { Data([UInt8($0)]) } + [Data([99, 100])]
        XCTAssertEqual(receivedBeforeFinish, expected, "Every live PCM frame plus the final <100ms tail must reach WebSocket in strict FIFO order before finish()")
        XCTAssertEqual(target.finishedFinals, ["测试尾音不丢字。"])
    }

    @MainActor func testMidStreamWebSocketDisconnectRetractsDraftAndFallsBackToBatchWithSameEntryID() async throws {
        let recorder = UpgradeRecorderDouble()
        let target = UpgradeStreamingTargetDouble()
        let anchor = FocusAnchor(appName: "Slack", bundleIdentifier: "com.tinyspeck.slackmacgap", isEditable: true)
        target.anchor = anchor

        let rtSession = FakeRealtimeSession(
            partials: [StreamingTranscript(committed: "半句草稿", tail: "")],
            finalOutcome: .failure(RealtimeFailure.batch("ws_abnormal_close"))
        )
        let rtProvider = FakeRealtimeProvider(session: rtSession)

        let batchRecords = LockedBox<[(entryID: UUID?, idempotencyKey: String?)]>([])
        let batchProvider = UpgradeBatchProviderDouble { req in
            batchRecords.withValue { $0.append((req.entryID, req.options.idempotencyKey)) }
            return "整段兜底后的完整成稿。"
        }

        let coordinator = SessionCoordinator(
            recorder: recorder,
            target: target,
            providers: [batchProvider],
            realtimeProviders: [.google: rtProvider],
            keyForProvider: { _ in "test-google-key" }
        )
        var historyEvents: [HistoryEvent] = []
        coordinator.onArchive = { historyEvents.append($0) }

        var settings = DictationSettings()
        settings.realtimeStreamingEnabled = true

        coordinator.toggle(settings: settings)
        await waitCondition { target.streamUpdates.count == 1 }
        coordinator.toggle(settings: settings)
        await waitCondition { coordinator.snapshot.phase == .idle }

        XCTAssertEqual(target.retractedForBatchCount, 1, "Partial streamed draft must be retracted before batch paste")
        XCTAssertEqual(target.deliveries.map(\.0), ["整段兜底后的完整成稿。"])
        let recordedBatch = batchRecords.value
        XCTAssertEqual(recordedBatch.map(\.entryID), [anchor.id])
        XCTAssertEqual(recordedBatch.map(\.idempotencyKey), [anchor.id.uuidString.lowercased()])

        let begins = historyEvents.filter {
            if case .begin = $0 { return true }
            return false
        }
        let completes = historyEvents.filter {
            if case .complete = $0 { return true }
            return false
        }
        XCTAssertEqual(begins.count, 1, "Realtime-to-batch fallback MUST produce strictly ONE HistoryEntry")
        XCTAssertEqual(completes.count, 1, "Realtime-to-batch fallback MUST record strictly ONE completion attempt")
    }

    // MARK: - P0-5 Pure Offline Mode Lock

    @MainActor func testPureOfflineModeForcesOfflineBlocksOnlineModesAndPreservesSavedRoute() async throws {
        let gate = NetworkGate(blocked: true)
        let transport = URLSessionHTTPTransport.make(gate: gate)
        do {
            let call = HTTPCall(url: URL(string: "https://example.com")!, headers: [:], body: Data(), timeout: 5)
            _ = try await transport(call) { _ in }
            XCTFail("Locked NetworkGate must block outbound HTTP before URLSession executes")
        } catch is NetworkBlockedError {
            // Expected physical network block!
        }

        let recorder = UpgradeRecorderDouble()
        let target = UpgradeStreamingTargetDouble()
        target.anchor = FocusAnchor(appName: "Notes", bundleIdentifier: "com.apple.Notes", isEditable: true)

        let callCounts = LockedBox<(online: Int, offline: Int)>((0, 0))
        let onlineProvider = UpgradeBatchProviderDouble { _ in
            callCounts.withValue { $0.online += 1 }
            return "online"
        }
        let offlineProvider = UpgradeBatchProviderDouble { _ in
            callCounts.withValue { $0.offline += 1 }
            return "纯离线本地转写结果"
        }
        let offlineService = OfflineSessionService(provider: offlineProvider)

        let coordinator = SessionCoordinator(
            recorder: recorder,
            target: target,
            providers: [onlineProvider],
            offline: offlineService,
            keyForProvider: { _ in
                XCTFail("Pure offline mode must never read BYOK credentials")
                return nil
            }
        )

        var settings = DictationSettings()
        settings.serviceRoute = .cloud
        settings.pureOfflineMode = true
        settings.realtimeStreamingEnabled = false

        // Translate / Ask / Rewrite must be blocked immediately in pureOfflineMode
        for unsupported in [DictationMode.translate, .ask, .rewrite] {
            var s = settings
            s.mode = unsupported
            coordinator.toggle(settings: s)
            XCTAssertEqual(coordinator.snapshot.phase, .failed)
            XCTAssertTrue(coordinator.snapshot.isPureOfflineLocked)
            XCTAssertEqual(recorder.starts, 0)
        }

        // Dictate runs strictly on-device while preserving settings.serviceRoute == .cloud
        settings.mode = .dictate
        coordinator.toggle(settings: settings)
        XCTAssertEqual(coordinator.snapshot.phase, .recording)
        XCTAssertTrue(coordinator.snapshot.isOffline)
        XCTAssertTrue(coordinator.snapshot.isPureOfflineLocked)

        coordinator.toggle(settings: settings)
        await waitCondition { coordinator.snapshot.phase == .idle }

        XCTAssertEqual(callCounts.value.online, 0)
        XCTAssertEqual(callCounts.value.offline, 1)
        XCTAssertEqual(target.deliveries.map(\.0), ["纯离线本地转写结果"])
        XCTAssertEqual(settings.serviceRoute, .cloud, "User's original serviceRoute must remain intact when unlocked")
    }

    // MARK: - P0-2 Preceding Context Privacy Gate & Host Fallback Rules

    @MainActor func testPrecedingContextDefaultsOffRedactsWhenEnabledAndAppliesWeChatAndVSCodeRules() async {
        // Default privacy gate per CONTRACT.md §7
        let defaults = DictationSettings()
        XCTAssertFalse(defaults.contextAwareDictation)
        XCTAssertFalse(defaults.referencePrecedingText)

        let recorder = UpgradeRecorderDouble()
        let target = UpgradeStreamingTargetDouble()
        let capturedContexts = LockedBox<[DictationContext]>([])
        let provider = UpgradeBatchProviderDouble { req in
            capturedContexts.withValue { $0.append(req.options.context) }
            return "刚才提到了 Zipformer 热词引擎"
        }

        let coordinator = SessionCoordinator(
            recorder: recorder,
            target: target,
            providers: [provider],
            keyForProvider: { _ in "test-key" }
        )

        // 1. Default OFF: sensitive preceding text is never sent
        target.anchor = FocusAnchor(
            appName: "Mail",
            bundleIdentifier: "com.apple.mail",
            isEditable: true,
            precedingText: "密钥 sk-abcdefghijkl123456 手机 13812345678，"
        )
        var settings = DictationSettings()
        settings.realtimeStreamingEnabled = false
        coordinator.toggle(settings: settings)
        coordinator.toggle(settings: settings)
        await waitCondition { coordinator.snapshot.phase == .idle }
        XCTAssertEqual(capturedContexts.value.last, .empty)

        // 2. Enabled: redacts secrets & phone numbers while keeping normal text
        settings.contextAwareDictation = true
        coordinator.toggle(settings: settings)
        coordinator.toggle(settings: settings)
        await waitCondition { capturedContexts.value.count == 2 && coordinator.snapshot.phase == .idle }
        let redacted = capturedContexts.value[1].precedingText ?? ""
        XCTAssertTrue(redacted.contains("[REDACTED]"))
        XCTAssertTrue(redacted.contains("[NUM]"))
        XCTAssertFalse(redacted.contains("sk-abcdefghijkl123456"))
        XCTAssertFalse(redacted.contains("13812345678"))
        XCTAssertEqual(capturedContexts.value[1].appCategory, .docEmail)

        // 3. WeChat 4.2+ (`im_chat`, `precedingText == nil`): falls back to RecentUtteranceCache
        target.anchor = FocusAnchor(
            appName: "WeChat",
            bundleIdentifier: "com.tencent.xinWeChat",
            isEditable: false,
            precedingText: nil
        )
        coordinator.toggle(settings: settings)
        coordinator.toggle(settings: settings)
        await waitCondition { capturedContexts.value.count == 3 }
        // Next turn in WeChat sees the cached utterance
        coordinator.cancel()
        coordinator.toggle(settings: settings)
        coordinator.toggle(settings: settings)
        await waitCondition { capturedContexts.value.count == 4 }
        XCTAssertNil(capturedContexts.value[3].precedingText)
        XCTAssertEqual(capturedContexts.value[3].recentUtterance, "刚才提到了 Zipformer 热词引擎")
        XCTAssertEqual(capturedContexts.value[3].appCategory, .imChat)

        // 4. VS Code (`code_terminal`, 1-line Monaco IME shim `precedingText == ""`): keeps recentUtterance term hint
        target.anchor = FocusAnchor(
            appName: "Code",
            bundleIdentifier: "com.microsoft.VSCode",
            isEditable: true,
            precedingText: ""
        )
        coordinator.toggle(settings: settings)
        coordinator.toggle(settings: settings)
        await waitCondition { capturedContexts.value.count == 5 && coordinator.snapshot.phase == .idle }
        coordinator.toggle(settings: settings)
        coordinator.toggle(settings: settings)
        await waitCondition { capturedContexts.value.count == 6 && coordinator.snapshot.phase == .idle }
        XCTAssertNil(capturedContexts.value[5].precedingText)
        XCTAssertEqual(capturedContexts.value[5].recentUtterance, "刚才提到了 Zipformer 热词引擎")
        XCTAssertEqual(capturedContexts.value[5].appCategory, .codeTerminal)
    }

    // MARK: - P1-2 60 s No-Selection Implicit Voice Rewrite

    @MainActor func testNoSelectionImplicitVoiceRewriteEditableSpanAndUnreadableLastUtteranceFallback() async {
        let recorder = UpgradeRecorderDouble()
        let target = UpgradeStreamingTargetDouble()
        let rewriteInputs = LockedBox<[String?]>([])
        let provider = UpgradeBatchProviderDouble { req in
            rewriteInputs.withValue { $0.append(req.selectedText) }
            if req.mode == .dictate {
                return "微信里刚说完的上一句定稿"
            }
            return "按语音指令改写后的新文本"
        }

        let coordinator = SessionCoordinator(
            recorder: recorder,
            target: target,
            providers: [provider],
            keyForProvider: { _ in "test-key" }
        )

        // Subcase A: Editable control with active 60 s observed span
        let spanAnchor = FocusAnchor(
            appName: "TextEdit",
            bundleIdentifier: "com.apple.TextEdit",
            isEditable: true,
            selectedText: "明天下午三点开会"
        )
        target.anchor = FocusAnchor(appName: "TextEdit", bundleIdentifier: "com.apple.TextEdit", isEditable: true, selectedText: nil)
        target.implicitSelection = (spanAnchor, "明天下午三点开会")

        var rewriteSettings = DictationSettings()
        rewriteSettings.mode = .rewrite
        rewriteSettings.realtimeStreamingEnabled = false

        coordinator.toggle(settings: rewriteSettings)
        XCTAssertEqual(coordinator.snapshot.phase, .recording)
        coordinator.toggle(settings: rewriteSettings)
        await waitCondition { coordinator.snapshot.phase == .preview }
        XCTAssertEqual(rewriteInputs.value.last ?? nil, "明天下午三点开会")
        XCTAssertTrue(coordinator.snapshot.canReplace)

        coordinator.confirmReplacement()
        await waitCondition { coordinator.snapshot.phase == .idle }
        XCTAssertEqual(target.implicitRewrites, ["按语音指令改写后的新文本"])

        // Subcase B: Unreadable editor (e.g. web / WeChat) falls back to rewriting last utterance into preview only
        target.implicitSelection = nil
        target.anchor = FocusAnchor(appName: "WeChat", bundleIdentifier: "com.tencent.xinWeChat", isEditable: false)

        var dictateSettings = DictationSettings()
        dictateSettings.mode = .dictate
        dictateSettings.realtimeStreamingEnabled = false
        coordinator.toggle(settings: dictateSettings)
        coordinator.toggle(settings: dictateSettings)
        await waitCondition { coordinator.snapshot.phase == .preview }
        coordinator.cancel()

        // Follow-up rewrite with NO selection in WeChat rewrites the last utterance and disables replace button
        coordinator.toggle(settings: rewriteSettings)
        XCTAssertEqual(coordinator.snapshot.phase, .recording)
        coordinator.toggle(settings: rewriteSettings)
        await waitCondition { coordinator.snapshot.phase == .preview }
        XCTAssertEqual(rewriteInputs.value.last ?? nil, "微信里刚说完的上一句定稿")
        XCTAssertEqual(coordinator.snapshot.result, "按语音指令改写后的新文本")
        XCTAssertFalse(coordinator.snapshot.canReplace)
    }

    // MARK: - P2-3 & P2-5 Silent Text Command Bar & Quick Snippets

    @MainActor func testCommandBarStreamsTextTaskExpandsSnippetsAndWritesBackToCapturedFocus() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("heytype-cmdbar-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let snippets = SnippetsStore(url: dir.appendingPathComponent("snippets.json"), deviceID: UUID())
        _ = snippets.add(triggerCode: "dz", content: "上海市浦东新区张江高科技园区")

        let target = UpgradeStreamingTargetDouble()
        target.anchor = FocusAnchor(
            appName: "Mail",
            bundleIdentifier: "com.apple.mail",
            isEditable: true,
            selectedText: "快把合同发我"
        )

        var executedRequests: [TextTaskRequest] = []
        let bar = CommandBarController(
            textTarget: target,
            settingsProvider: { DictationSettings() },
            snippetsProvider: { snippets.entries },
            isAvailableProvider: { true },
            presentPanel: false
        ) { req, onText in
            executedRequests.append(req)
            onText("您好，方便时")
            onText("您好，方便时麻烦把合同发给我，谢谢！")
            return "您好，方便时麻烦把合同发给我，谢谢！"
        }

        // 1. Preset chip rewrite on captured selection + Enter writeback
        bar.open()
        XCTAssertTrue(bar.isOpen)
        XCTAssertTrue(bar.hasSelection)
        bar.selectChip(.politeWork)
        await waitCondition { bar.phase == .ready }
        XCTAssertEqual(executedRequests.count, 1)
        XCTAssertEqual(executedRequests.first?.mode, .rewrite)
        XCTAssertEqual(executedRequests.first?.preset, .politeWork)
        XCTAssertEqual(bar.previewText, "您好，方便时麻烦把合同发给我，谢谢！")

        let writeResult = await bar.commitWriteback()
        XCTAssertEqual(writeResult, .inserted)
        XCTAssertFalse(bar.isOpen)
        XCTAssertEqual(target.deliveries.last?.0, "您好，方便时麻烦把合同发给我，谢谢！")
        XCTAssertEqual(target.deliveries.last?.1, true)

        // 2. Quick `/dz` snippet expansion with no selection
        target.anchor = FocusAnchor(appName: "Mail", bundleIdentifier: "com.apple.mail", isEditable: true, selectedText: nil)
        bar.open()
        bar.query = "/dz"
        XCTAssertEqual(bar.matchingSnippets.map(\.triggerCode), ["dz"])
        bar.submitOnEnter()
        await waitCondition { !bar.isOpen && target.deliveries.count == 2 }
        XCTAssertEqual(target.deliveries.last?.0, "上海市浦东新区张江高科技园区")
        XCTAssertEqual(target.deliveries.last?.1, false)

        // 3. Read-only selection (e.g. chat message bubble / web page / PDF): clicking "中英互译" translates immediately
        // and uses copy-on-commit without attempting editable field writeback.
        target.anchor = FocusAnchor(
            appName: "Orca",
            bundleIdentifier: "com.stablyai.orca",
            isEditable: false,
            selectedText: "对，只改频道副本数。我来写 Python 脚本。"
        )
        bar.open()
        XCTAssertTrue(bar.hasSelection)
        XCTAssertFalse(bar.canWriteBackToAnchor, "Read-only selection must show Enter: Copy rather than Replace")
        bar.selectChip(.translateToggle)
        await waitCondition { bar.phase == .ready }
        XCTAssertEqual(executedRequests.last?.mode, .translate)
        XCTAssertEqual(executedRequests.last?.targetLanguage, "English")

        let copyOutcome = await bar.commitWriteback()
        XCTAssertEqual(copyOutcome, .previewRequired)
        XCTAssertFalse(bar.isOpen)
        XCTAssertEqual(target.deliveries.count, 2, "Read-only selection must never attempt editable writeback")
    }

    // MARK: - P1-1 & P2-4 CredentialVault Isolation for Primary Session vs Clipboard Key vs Temporary Pairing

    func testVaultIsolatesPrimarySessionClipboardMasterKeyAndTemporaryPairing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("heytype-vault-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let privateKey = P256.KeyAgreement.PrivateKey()
        let agreement = DeviceAgreement { _, peer in
            (privateKey.rawRepresentation, try privateKey.sharedSecretFromKeyAgreement(with: peer))
        }
        let vault = CredentialVault(directory: dir, device: agreement)

        let sessionStore = VaultSessionTokenStore(vault: vault)
        let clipKeyStore = VaultClipboardKeyStore(vault: vault)
        let tempPairingStore = VaultTemporaryPairingStore(vault: vault)

        let primary = StoredSession(
            userID: "11111111-1111-1111-1111-111111111111",
            email: "owner@example.com",
            deviceID: "22222222-2222-2222-2222-222222222222",
            refreshToken: "primary-refresh-token",
            refreshExpiresAt: 1_900_000_000_000
        )
        let masterKey = ClipboardCrypto.generateMasterKey()
        let tempPairing = StoredTemporaryPairing(
            pairingID: "33333333-3333-3333-3333-333333333333",
            userID: primary.userID,
            deviceID: "44444444-4444-4444-4444-444444444444",
            email: "owner@example.com",
            deviceName: "Guest Mac",
            pairingKeyBase64: ClipboardCrypto.generateMasterKey().base64EncodedString(),
            refreshToken: "temp-clipboard-only-token",
            refreshExpiresAt: 1_800_000_000_000,
            expiresAt: 1_800_000_000_000
        )

        try sessionStore.save(primary)
        try clipKeyStore.saveKey(masterKey)
        try tempPairingStore.save(tempPairing)

        XCTAssertEqual(try sessionStore.load(), primary)
        XCTAssertEqual(try clipKeyStore.loadKey(), masterKey)
        XCTAssertEqual(try tempPairingStore.load(), tempPairing)

        // Disconnecting temporary pairing MUST wipe temp credentials without touching primary session or account key
        try tempPairingStore.clear()
        XCTAssertNil(try tempPairingStore.load())
        XCTAssertEqual(try sessionStore.load(), primary)
        XCTAssertEqual(try clipKeyStore.loadKey(), masterKey)
    }

    func testTextTaskAndRealtimeSecondStepForwardFiveThousandVocabularyTerms() async throws {
        let terms = (1...5_001).map { "专有名词\($0)" }
        for provider in [ProviderID.qwen, .google, .openAI] {
            var settings = DictationSettings()
            settings.serviceRoute = .byok
            settings.provider = provider
            settings.qwenBaseURL = "https://llm-demo.cn-beijing.maas.aliyuncs.com"
            settings.vocabulary = terms

            let task = try TextTaskRequest(mode: .translate, text: "请翻译这段文字", settings: settings, targetLanguage: "English")
            let prompt = try TextTaskPrompt.make(task)
            let userObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(prompt.user.utf8)) as? [String: Any])
            let spellings = try XCTUnwrap(userObj["preferred_spellings"] as? [String])
            if provider == .openAI {
                XCTAssertGreaterThan(spellings.count, 3_000)
                XCTAssertLessThanOrEqual(spellings.count, 5_000)
                XCTAssertEqual(spellings.last, "专有名词5001")
            } else {
                XCTAssertEqual(spellings.count, 5_000)
                XCTAssertEqual(spellings.first, "专有名词2")
                XCTAssertEqual(spellings.last, "专有名词5001")
            }

            let captured = LockedBox<TextPrompt?>(nil)
            let client = CapturingTextCompletionClient { p in
                captured.withValue { $0 = p }
                return #"{"final_text":"整理后结果"}"#
            }
            let audio = AudioRecording(wav: Data([1, 2, 3, 4]), duration: 1.0, hasSpeech: true)
            let req = ProviderRequest(audio: audio, mode: .dictate, vocabulary: terms, qwenEndpoint: settings.qwenEndpoint)
            let step = try XCTUnwrap(TextTaskRunner(client: client).secondStep(
                for: RealtimeRequest(req, polish: true), provider: provider, credential: "test-key"
            ))
            let polished = try await step.run("初稿文本") { _ in }
            XCTAssertEqual(polished, "整理后结果")
            let polishUser = try XCTUnwrap(captured.value?.user)
            let polishObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(polishUser.utf8)) as? [String: Any])
            let polishSpellings = try XCTUnwrap(polishObj["preferred_spellings"] as? [String])
            if provider == .openAI {
                XCTAssertGreaterThan(polishSpellings.count, 3_000)
                XCTAssertEqual(polishSpellings.last, "专有名词5001")
            } else {
                XCTAssertEqual(polishSpellings.count, 5_000)
                XCTAssertEqual(polishSpellings.first, "专有名词2")
                XCTAssertEqual(polishSpellings.last, "专有名词5001")
            }
        }
    }

    // MARK: - Helpers

    @MainActor private func waitCondition(
        timeout: TimeInterval = 3.0,
        condition: @MainActor () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(15))
        }
    }
}

// MARK: - Test Doubles

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        self.storage = initial
    }

    var value: Value {
        lock.withLock { storage }
    }

    func withValue<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&storage) }
    }
}

@MainActor
private final class UpgradeRecorderDouble: AudioRecorder {
    var starts = 0
    var stops = 0
    var isWhispering = false
    var hasDetectedWhisper = false
    var onStreamingChunk: (@Sendable (Data) -> Void)?
    var tailChunk: Data?
    var wav = Data([1, 2, 3, 4])

    func start() throws { starts += 1 }

    func flushStreamingChunk() -> Data? {
        defer { tailChunk = nil }
        return tailChunk
    }

    func stop() throws -> AudioRecording {
        stops += 1
        return AudioRecording(wav: wav, duration: 1.2, hasSpeech: true)
    }

    func cancel() {}

    func emitChunk(_ data: Data) {
        onStreamingChunk?(data)
    }
}

@MainActor
private final class UpgradeStreamingTargetDouble: StreamingTextTargeting {
    var anchor: FocusAnchor?
    var implicitSelection: (anchor: FocusAnchor, text: String)?
    var beginStreamingAllowed = true
    var beginStreamingCount = 0
    var streamUpdates: [StreamingTranscript] = []
    var finishedFinals: [String] = []
    var abortedRemovingText: [Bool] = []
    var retractedForBatchCount = 0
    var deliveries: [(String, Bool)] = []
    var implicitRewrites: [String] = []

    func capture(includeSelection: Bool) -> FocusAnchor? {
        _ = includeSelection
        return anchor
    }

    func deliver(_ text: String, to anchor: FocusAnchor, replaceSelection: Bool) async -> DeliveryResult {
        _ = anchor
        deliveries.append((text, replaceSelection))
        return .inserted
    }

    func discard(_ anchor: FocusAnchor) {
        _ = anchor
    }

    func captureImplicitRewriteSelection() -> (anchor: FocusAnchor, text: String)? {
        implicitSelection
    }

    func deliverImplicitRewrite(_ text: String, to anchor: FocusAnchor) async -> DeliveryResult {
        _ = anchor
        implicitRewrites.append(text)
        return .inserted
    }

    func beginStreaming(at anchor: FocusAnchor) -> Bool {
        _ = anchor
        guard beginStreamingAllowed else { return false }
        beginStreamingCount += 1
        return true
    }

    func updateStreaming(_ text: StreamingTranscript) {
        streamUpdates.append(text)
    }

    func finishStreaming(_ final: String) async -> DeliveryResult {
        finishedFinals.append(final)
        return .inserted
    }

    func abortStreaming(removingText: Bool) async {
        abortedRemovingText.append(removingText)
    }

    func retractStreamingForBatchFallback() async -> Bool {
        retractedForBatchCount += 1
        return true
    }
}

private struct UpgradeBatchProviderDouble: SpeechProvider {
    var id: ProviderID = .google
    let handler: @Sendable (ProviderRequest) async throws -> String

    func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
        _ = apiKey
        request.trace.record("batch-model")
        return try await handler(request)
    }
}

private actor FakeRealtimeSession: RealtimeSpeechSession {
    private let partials: [StreamingTranscript]
    private let finalOutcome: Result<RealtimeResult, Error>
    private let continuation: AsyncStream<StreamingTranscript>.Continuation
    nonisolated let updates: AsyncStream<StreamingTranscript>
    private(set) var receivedChunkCount = 0
    private(set) var chunksBeforeFinish: [Data] = []
    private var finished = false
    private var emittedPartials = false

    init(partials: [StreamingTranscript], finalOutcome: Result<RealtimeResult, Error>) {
        self.partials = partials
        self.finalOutcome = finalOutcome
        var cont: AsyncStream<StreamingTranscript>.Continuation!
        self.updates = AsyncStream { cont = $0 }
        self.continuation = cont
    }

    func startEmitting() {
        guard !emittedPartials else { return }
        emittedPartials = true
        for p in partials {
            continuation.yield(p)
        }
    }

    func send(_ pcm16k: Data) async throws {
        if !pcm16k.isEmpty {
            receivedChunkCount += 1
            if !finished {
                chunksBeforeFinish.append(pcm16k)
            }
        }
        startEmitting()
    }

    func finish() async throws -> RealtimeResult {
        finished = true
        startEmitting()
        continuation.finish()
        return try finalOutcome.get()
    }

    func cancel() async {
        continuation.finish()
    }
}

private struct CapturingTextCompletionClient: TextCompletionClient {
    let handler: @Sendable (TextPrompt) async throws -> String
    func complete(_ prompt: TextPrompt, credential: String, onDelta: (@Sendable (String) -> Void)?) async throws -> String {
        _ = credential
        _ = onDelta
        return try await handler(prompt)
    }
}

private struct FakeRealtimeProvider: RealtimeSpeechProvider {
    let session: FakeRealtimeSession

    func supports(_ request: RealtimeRequest) -> Bool {
        request.request.mode != .rewrite
    }

    func open(_ request: RealtimeRequest, credential: String) async throws -> any RealtimeSpeechSession {
        _ = request
        _ = credential
        await session.startEmitting()
        return session
    }
}
