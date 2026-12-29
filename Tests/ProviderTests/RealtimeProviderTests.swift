import AppleProvider
import DictationContracts
import Foundation
@testable import GoogleProvider
@testable import OpenAIProvider
@testable import QwenProvider
import XCTest
import ZipformerProvider

final class RealtimeProviderTests: XCTestCase {
    private let emptyAudio = AudioRecording(wav: Data(), duration: 0, hasSpeech: true)

    // MARK: - P0-6: VoiceInstruction Spelling & Radical Resolution

    func testVoiceInstructionAppliesRadicalAndExamplePositionsAndRecordsSpellingRange() throws {
        let req = ProviderRequest(
            audio: emptyAudio,
            mode: .rewrite,
            selectedText: "请把文档发给雨桐确认。"
        )
        // Model proposes homophone "语同" by mistake, but example "彤云" position 1 repairs char 2 to "彤"!
        let raw = #"{"kind":"spelling","original":"雨桐","examples":["","彤云"],"positions":[0,1],"replacement":"语同"}"#
        let output = try VoiceInstruction.apply(raw, to: req)
        XCTAssertEqual(output, "请把文档发给语彤确认。")
        XCTAssertEqual(req.trace.rewriteCheck, .repaired)
        XCTAssertEqual(req.trace.spellingRange, 6..<8)

        // Echoed spoken clue ("晴天的晴") is rejected as invalidResponse
        let echoed = #"{"kind":"spelling","original":"雨桐","examples":[],"positions":[],"replacement":"晴天的晴"}"#
        XCTAssertThrowsError(try VoiceInstruction.apply(echoed, to: req)) { error in
            XCTAssertEqual(error as? DictationError, .invalidResponse)
        }
    }

    // MARK: - Google Realtime (`VERBATIM` + `minimal` polish + `turnComplete`)

    func testGoogleRealtimeUsesVerbatimAndMinimalThinkingPolish() async throws {
        let socket = TestRealtimeSocket()
        let polishThinkingLevels = LockBox<String>()
        let transport: HTTPTransport = { call, _ in
            XCTAssertEqual(call.headers["x-goog-api-key"], "goog-key")
            let body = try JSONSerialization.jsonObject(with: call.body) as? [String: Any]
            let level = (body?["generation_config"] as? [String: Any])?["thinking_level"] as? String ?? ""
            polishThinkingLevels.append(level)
            let reply = #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"{\"final_text\":\"明天周四下午三点开会。\"}"}]}]}"#
            return HTTPReply(status: 200, body: Data(reply.utf8))
        }
        let provider = GoogleRealtimeProvider(
            connector: { endpoint in
                XCTAssertEqual(endpoint.headers["x-goog-api-key"], "goog-key")
                return socket
            },
            transport: transport
        )
        let req = ProviderRequest(audio: emptyAudio, mode: .dictate, vocabulary: ["HeyType"], languageHint: "cmn-sichuan")
        let session = try await provider.open(RealtimeRequest(req, polish: true), credential: "goog-key")

        let setupFrame = try await socket.nextSentJSON()
        let setup = try XCTUnwrap(setupFrame["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-transcribe-live-1")
        let trans = try XCTUnwrap(setup["inputAudioTranscription"] as? [String: Any])
        XCTAssertEqual(trans["mode"] as? String, "VERBATIM")
        XCTAssertEqual(trans["languageCodes"] as? [String], ["zh"])

        socket.push(.json(["setupComplete": [String: Any]()]))
        try await session.send(Data(repeating: 1, count: RealtimeAudio.frameBytes))
        socket.push(.json(["serverContent": ["interimInputTranscription": ["text": "明天周三"]]]))
        socket.push(.json(["serverContent": ["inputTranscription": ["text": "明天周三不对明天周四下午三点开会"]]]))

        let finishing = Task { try await session.finish() }
        _ = try await socket.waitForSentJSON { ($0["realtimeInput"] as? [String: Any])?["audioStreamEnd"] as? Bool == true }
        socket.push(.json(["serverContent": ["turnComplete": true]]))

        let result = try await finishing.value
        XCTAssertEqual(result.finalText, "明天周四下午三点开会。")
        XCTAssertEqual(polishThinkingLevels.items, ["minimal"], "Google stage-2 polish MUST default to thinking_level: minimal")
        XCTAssertEqual(result.models, ["gemini-transcribe-live-1", "gemini-4-hydrogen"])
    }

    // MARK: - OpenAI Realtime (24 kHz Upsampling, `turn_detection: null`, Out-of-Order `item_id`)

    func testOpenAIRealtime24kHzUpsamplingAndOutOfOrderSegmentOrdering() async throws {
        // Verify chunked PCMUpsampler24k matches single-shot conversion identically
        let input16k: [Int16] = (0..<1_600).map { Int16(($0 * 17) % 8_000 - 4_000) }
        var whole = PCMUpsampler24k()
        let oneShot = whole.convert(input16k)
        XCTAssertEqual(oneShot.count, 2_399)
        var chunked = PCMUpsampler24k()
        let twoPiece = chunked.convert(Array(input16k.prefix(533))) + chunked.convert(Array(input16k.dropFirst(533)))
        XCTAssertEqual(twoPiece, oneShot)

        let socket = TestRealtimeSocket()
        let transport: HTTPTransport = { _, _ in
            let reply = #"{"choices":[{"finish_reason":"stop","message":{"content":"{\"final_text\":\"First clause. Second clause.\"}"}}]}"#
            return HTTPReply(status: 200, body: Data(reply.utf8))
        }
        let provider = OpenAIRealtimeProvider(
            connector: { endpoint in
                XCTAssertEqual(endpoint.url.query, "intent=transcription")
                XCTAssertEqual(endpoint.headers["Authorization"], "Bearer sk-test")
                return socket
            },
            transport: transport
        )
        let req = ProviderRequest(audio: emptyAudio, mode: .verbatim, languageHint: "yue-Hant-HK")
        let session = try await provider.open(RealtimeRequest(req, polish: false), credential: "sk-test")

        let opening = try await socket.nextSentJSON()
        let sessionObj = try XCTUnwrap(opening["session"] as? [String: Any])
        let audioInput = try XCTUnwrap((sessionObj["audio"] as? [String: Any])?["input"] as? [String: Any])
        XCTAssertTrue(audioInput["turn_detection"] is NSNull)
        XCTAssertEqual((audioInput["format"] as? [String: Any])?["rate"] as? Int, 24_000)
        XCTAssertEqual((audioInput["transcription"] as? [String: Any])?["languages"] as? [String], ["yue"])

        socket.push(.json(["type": "session.updated"]))
        try await session.send(RealtimeAudio.data(input16k))

        // Two committed segments finish out of order (`item-2` before `item-1`), must stay in spoken order!
        socket.push(.json(["type": "input_audio_buffer.committed", "item_id": "item-1"]))
        socket.push(.json(["type": "input_audio_buffer.committed", "item_id": "item-2"]))
        socket.push(.json(["type": "conversation.item.input_audio_transcription.completed", "item_id": "item-2", "transcript": "Second."]))
        socket.push(.json(["type": "conversation.item.input_audio_transcription.completed", "item_id": "item-1", "transcript": "First."]))

        let finishing = Task { try await session.finish() }
        _ = try await socket.waitForSentJSON { $0["type"] as? String == "input_audio_buffer.commit" }
        socket.push(.json(["type": "conversation.item.input_audio_transcription.completed", "item_id": "item-3", "transcript": ""]))
        let result = try await finishing.value
        XCTAssertEqual(result.finalText, "First. Second.")
    }

    // MARK: - Qwen Realtime (`dashscope-asr`, US Region Fallback) & Custom Base URL + NetworkGate

    func testQwenRealtimeProtocolsUSFallbackAndBYOKNetworkGate() async throws {
        let beijing = try XCTUnwrap(QwenEndpoint("https://ws-demo.cn-beijing.maas.aliyuncs.com"))
        let us = try XCTUnwrap(QwenEndpoint("https://ws-demo.us-east-1.maas.aliyuncs.com"))
        let socket = TestRealtimeSocket()
        let provider = QwenRealtimeProvider(
            connector: { _ in socket },
            transport: { _, _ in
                let reply = #"{"choices":[{"finish_reason":"stop","message":{"content":"{\"final_text\":\"整理后文本。\"}"}}]}"#
                return HTTPReply(status: 200, body: Data(reply.utf8))
            }
        )
        let usReq = ProviderRequest(audio: emptyAudio, mode: .dictate, qwenEndpoint: us)
        XCTAssertFalse(provider.supports(RealtimeRequest(usReq)), "US workspace must fall back to batch")

        let bjReq = ProviderRequest(audio: emptyAudio, mode: .dictate, vocabulary: ["HeyType"], qwenEndpoint: beijing)
        let session = try await provider.open(RealtimeRequest(bjReq, polish: true), credential: "qwen-key")
        let runTask = try await socket.nextSentJSON()
        XCTAssertEqual((runTask["header"] as? [String: Any])?["action"] as? String, "run-task")
        socket.push(.json(["header": ["event": "task-started"]]))
        try await session.send(Data(repeating: 2, count: RealtimeAudio.frameBytes))
        socket.push(.json(["header": ["event": "result-generated"], "payload": ["output": ["sentence": ["sentence_id": 1, "text": "初稿文本", "sentence_end": true]]]]))
        let finishing = Task { try await session.finish() }
        _ = try await socket.waitForSentJSON { ($0["header"] as? [String: Any])?["action"] as? String == "finish-task" }
        socket.push(.json(["header": ["event": "task-finished"]]))
        let res = try await finishing.value
        XCTAssertEqual(res.rawTranscript, "初稿文本")
        XCTAssertEqual(res.finalText, "整理后文本。")
        XCTAssertEqual(res.models, ["qwen-audio-3.1-asr-flash-streaming", "qwen3.8-flash"])

        // NetworkGate blocks all 3 BYOK batch providers + ZipformerModelManager with 0 outbound calls
        let lockedGate = NetworkGate(blocked: true)
        let recording = AudioRecording(wav: Data("RIFF\0\0\0\0WAVE".utf8), duration: 1, hasSpeech: true)
        let batchReq = ProviderRequest(audio: recording, mode: .dictate, qwenEndpoint: beijing)
        for byok: any SpeechProvider in [
            GoogleSpeechProvider(gate: lockedGate),
            OpenAISpeechProvider(gate: lockedGate),
            QwenSpeechProvider(gate: lockedGate, endpoint: { beijing }),
        ] {
            do {
                _ = try await byok.process(batchReq, apiKey: "test-key")
                XCTFail("Expected NetworkBlockedError from \(byok.id)")
            } catch {
                XCTAssertTrue(error is NetworkBlockedError)
            }
        }

        let fetchCalled = LockBox<URL>()
        await MainActor.run {
            let mgr = ZipformerModelManager(
                rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("zf-\(UUID().uuidString)"),
                gate: lockedGate,
                fetcher: { url, _, _, _ in fetchCalled.append(url) }
            )
            mgr.startDownload()
            if case .failed = mgr.state {} else {
                XCTFail("Zipformer download must refuse immediately when NetworkGate is blocked")
            }
        }
        XCTAssertTrue(fetchCalled.items.isEmpty)
    }

    // MARK: - Offline Live Draft Fallback Sessions (Apple & Zipformer)

    func testAppleAndZipformerOfflineLiveDraftSessionsStreamPartialsAndPolish() async throws {
        // 1. AppleLiveDraftSession
        let appleProvider = AppleRealtimeProvider(backend: StubAppleLiveBackend())
        let req = ProviderRequest(audio: emptyAudio, mode: .dictate, vocabulary: ["HeyType"])
        let appleSession = try await appleProvider.open(RealtimeRequest(req, polish: true))
        let appleUpdates = LockBox<StreamingTranscript>()
        let appleReader = Task {
            for await u in appleSession.updates { appleUpdates.append(u) }
        }
        try await appleSession.send(Data(repeating: 1, count: RealtimeAudio.frameBytes))
        try await Task.sleep(nanoseconds: 30_000_000)
        let appleResult = try await appleSession.finish()
        _ = await appleReader.value
        XCTAssertFalse(appleUpdates.items.isEmpty)
        XCTAssertTrue(appleResult.finalText.contains("HeyType"))

        // 2. ZipformerLiveSession
        let zfProvider = ZipformerRealtimeProvider(backend: StubZipformerLiveBackend(), decodeStepSeconds: 0.1)
        let zfSession = try await zfProvider.open(RealtimeRequest(req, polish: true))
        let zfUpdates = LockBox<StreamingTranscript>()
        let zfReader = Task {
            for await u in zfSession.updates { zfUpdates.append(u) }
        }
        try await zfSession.send(Data(repeating: 4, count: RealtimeAudio.frameBytes * 2))
        try await Task.sleep(nanoseconds: 40_000_000)
        let zfResult = try await zfSession.finish()
        _ = await zfReader.value
        XCTAssertFalse(zfUpdates.items.isEmpty)
        XCTAssertEqual(zfResult.finalText, "离线流式测试")
    }
}

// MARK: - Test Doubles

private final class LockBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [T] = []
    init() {}
    var items: [T] { lock.withLock { storage } }
    func append(_ item: T) { lock.withLock { storage.append(item) } }
}

private final class TestRealtimeSocket: RealtimeSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [RealtimeFrame] = []
    private var sentCursor = 0
    private var inbox: [RealtimeFrame] = []
    private var waiter: CheckedContinuation<RealtimeFrame, Error>?

    func push(_ frame: RealtimeFrame) {
        let w = lock.withLock { () -> CheckedContinuation<RealtimeFrame, Error>? in
            if let waiter {
                self.waiter = nil
                return waiter
            }
            inbox.append(frame)
            return nil
        }
        w?.resume(returning: frame)
    }

    func nextSentJSON() async throws -> [String: Any] {
        try await waitForSentJSON { _ in true }
    }

    func waitForSentJSON(matching predicate: ([String: Any]) -> Bool) async throws -> [String: Any] {
        for _ in 0..<250 {
            if let match = lock.withLock({ () -> [String: Any]? in
                while sentCursor < sent.count {
                    let frame = sent[sentCursor]
                    sentCursor += 1
                    if let obj = frame.object, predicate(obj) { return obj }
                }
                return nil
            }) {
                return match
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw DictationError.requestTimedOut
    }

    func send(_ frame: RealtimeFrame) async throws {
        lock.withLock { sent.append(frame) }
    }

    func receive() async throws -> RealtimeFrame {
        try await withCheckedThrowingContinuation { cont in
            let next = lock.withLock { () -> RealtimeFrame? in
                guard !inbox.isEmpty else {
                    waiter = cont
                    return nil
                }
                return inbox.removeFirst()
            }
            if let next { cont.resume(returning: next) }
        }
    }

    func ping() async throws {}

    func close() async {
        let w = lock.withLock { () -> CheckedContinuation<RealtimeFrame, Error>? in
            let cur = waiter
            waiter = nil
            return cur
        }
        w?.resume(throwing: RealtimeSocketError.closed(code: 1000))
    }
}

private struct StubAppleLiveBackend: AppleLiveDraftBackend {
    private final class Stream: AppleLiveRecognizerStream, @unchecked Sendable {
        let onPartial: @Sendable (String) -> Void
        init(onPartial: @escaping @Sendable (String) -> Void) { self.onPartial = onPartial }
        func append(pcm16k: Data) async throws { onPartial("嗯 heytype 离线草稿") }
        func finish() async throws -> (text: String, tier: AppleSpeechTier) {
            ("嗯 heytype 离线草稿", .sfSpeechOnDevice)
        }
        func cancel() async {}
    }

    func supports(mode: DictationMode) -> Bool { mode == .dictate || mode == .verbatim }
    func openStream(languageHint: String?, vocabulary: [String], onPartial: @escaping @Sendable (String) -> Void) async throws -> any AppleLiveRecognizerStream {
        Stream(onPartial: onPartial)
    }
    func postProcess(transcript: String, request: ProviderRequest, terms: [String]) async throws -> (text: String, tier: ApplePostProcessTier)? {
        nil
    }
}

private struct StubZipformerLiveBackend: ZipformerBackend {
    func isModelInstalled() -> Bool { true }
    func transcribe(wav: Data, vocabulary: [String]) async throws -> String { "嗯 离线流式测试" }
}
