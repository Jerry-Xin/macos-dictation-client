import DictationContracts
import Foundation
@testable import HeyTypeCloud
import XCTest

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

final class RealtimeAndContractsTests: XCTestCase {
    // MARK: - P0-1: Character-level LCP Diff, <=10 Backtrack & Newline Filter

    func testStreamingDiffAndPlanPreserveEmojiGraphemeClustersAndBlockNewlines() {
        // Skin-tone emoji (`👍🏻`) and ZWJ family (`👨‍👩‍👧`) must never be split mid-cluster.
        let edit1 = StreamingDiff.edit(from: "你好 👍🏻", to: "你好 👍🏿！")
        XCTAssertEqual(edit1.deleteCount, 1)
        XCTAssertEqual(edit1.insert, "👍🏿！")
        XCTAssertEqual(edit1.applied(to: "你好 👍🏻"), "你好 👍🏿！")

        let edit2 = StreamingDiff.edit(from: "家庭👨‍👩‍👧测试", to: "家庭👨‍👩‍👧‍👦完成")
        XCTAssertEqual(edit2.deleteCount, 3)
        XCTAssertEqual(edit2.applied(to: "家庭👨‍👩‍👧测试"), "家庭👨‍👩‍👧‍👦完成")

        // StreamingTextPlan: <= 24 backtrack allowed during speech; completely unrelated > 24 rewrite waits until finish;
        // deep early punctuation/homophone revision (> 24 chars back) continues streaming newly spoken tail without freezing!
        var plan = StreamingTextPlan()
        XCTAssertEqual(plan.update("明天周三下午"), TextEdit(deleteCount: 0, insert: "明天周三下午"))
        XCTAssertEqual(plan.update("明天周四下午三点在三楼会议室"), TextEdit(deleteCount: 3, insert: "四下午三点在三楼会议室"))
        XCTAssertEqual(plan.written, "明天周四下午三点在三楼会议室")

        // Mid-clause comma insertion 14 chars back (`<= 24`) updates live in-place
        XCTAssertEqual(
            plan.update("明天，周四下午三点在三楼会议室讨论项目"),
            TextEdit(deleteCount: 12, insert: "，周四下午三点在三楼会议室讨论项目")
        )
        XCTAssertEqual(plan.written, "明天，周四下午三点在三楼会议室讨论项目")

        // Completely unrelated > 24 characters rewrite is deferred during live speech
        var rewritePlan = StreamingTextPlan()
        _ = rewritePlan.update("一二三四五六七八九十甲乙丙丁戊己庚辛壬癸子丑寅卯辰巳午未")
        XCTAssertNil(rewritePlan.update("完全重写整段话没有任何相同锚点所以等待最终定稿一次性修正"))
        XCTAssertEqual(rewritePlan.written, "一二三四五六七八九十甲乙丙丁戊己庚辛壬癸子丑寅卯辰巳午未")

        // Deep early comma/homophone revision (> 24 chars back) while speaker keeps talking MUST NOT freeze live output!
        var longPlan = StreamingTextPlan()
        let initialLong = "我们今天测试一下新版可户端流式输出的效果看看为什么前面输出一小段文字"
        XCTAssertEqual(longPlan.update(initialLong), TextEdit(deleteCount: 0, insert: initialLong))
        // Model retroactively adds a comma 30 chars back AND fixes "可户端" -> "客户端", while speaker says "之后还会继续出字"
        let continued1 = "我们今天，测试一下新版客户端流式输出的效果看看为什么前面输出一小段文字之后"
        let contEdit1 = longPlan.update(continued1)
        XCTAssertEqual(contEdit1, TextEdit(deleteCount: 0, insert: "之后"))
        XCTAssertEqual(longPlan.written, initialLong + "之后")
        // Speaker keeps talking and model tweaks last 2 chars "之后" -> "以后，后面也不会卡住"
        let continued2 = "我们今天，测试一下新版客户端流式输出的效果看看为什么前面输出一小段文字以后，后面也不会卡住"
        let contEdit2 = longPlan.update(continued2)
        XCTAssertEqual(contEdit2, TextEdit(deleteCount: 2, insert: "以后，后面也不会卡住"))
        // On stop, finish() repairs the deferred early comma + "客户端" so final screen text matches 100%!
        let finalPolished = "我们今天，测试一下新版客户端流式输出的效果，看看为什么前面输出一小段文字以后，后面也不会卡住。"
        let finishLongEdit = longPlan.finish(finalPolished)
        XCTAssertEqual(finishLongEdit.applied(to: initialLong + "以后，后面也不会卡住"), finalPolished)

        // Multiline list pauses at first newline during speech so IM apps never receive Enter
        var listPlan = StreamingTextPlan()
        let firstLine = listPlan.update("要点：\n1. 第一项\n2. 第二项")
        XCTAssertEqual(firstLine, TextEdit(deleteCount: 0, insert: "要点："))
        XCTAssertTrue(listPlan.isPaused)
        XCTAssertFalse(listPlan.written.contains("\n"))
        let finalEdit = listPlan.finish("要点：\n1. 第一项\n2. 第二项")
        XCTAssertEqual(finalEdit.applied(to: "要点："), "要点：\n1. 第一项\n2. 第二项")
    }

    // MARK: - P0-2: Context Sanitizer, App Category, Privacy Gate & Host Rules

    func testContextSanitizerRedactionScalarTruncationAndHostPolicies() throws {
        // Privacy gate (CONTRACT.md §7): referencePrecedingText / contextAwareDictation MUST default to false
        let defaults = DictationSettings()
        XCTAssertFalse(defaults.contextAwareDictation)
        XCTAssertFalse(defaults.referencePrecedingText)
        XCTAssertEqual(defaults.requestOptions(context: DictationContext(precedingText: "前文")).context, .empty)

        // Host classification
        XCTAssertEqual(HostAppCategory.classify(bundleID: "com.tencent.xinWeChat"), .imChat)
        XCTAssertEqual(HostAppCategory.classify(bundleID: "com.tencent.WeWorkMac"), .imChat)
        XCTAssertEqual(HostAppCategory.classify(bundleID: "com.electron.lark"), .imChat)
        XCTAssertEqual(HostAppCategory.classify(bundleID: "com.microsoft.VSCode"), .codeTerminal)
        XCTAssertEqual(HostAppCategory.classify(bundleID: "com.todesktop.230313mzl4w4u92"), .codeTerminal)
        XCTAssertEqual(HostAppCategory.classify(bundleID: "com.apple.Terminal"), .codeTerminal)
        XCTAssertEqual(HostAppCategory.classify(bundleID: "com.apple.Notes"), .docEmail)
        XCTAssertEqual(HostAppCategory.classify(bundleID: "edu.uoregon.TeXShop"), .mathScience)
        XCTAssertEqual(HostAppCategory.classify(bundleID: "com.google.Chrome"), .browserSearch)

        // Redaction of API keys, GitHub tokens, Bearer tokens, phone numbers, ID cards, bank cards
        let raw = "Key sk-proj-AbCdEfGhIjKlMnOp123456 token ghp_1234567890abcdefghijABCDEF " +
            "Authorization: Bearer secretJwtValue123 手机 138 1234 5678 身份证 11010119900307123X 卡 6222 0212 3456 7890 Rust 异步"
        let sanitized = try XCTUnwrap(ContextSanitizer.sanitize(raw))
        XCTAssertFalse(sanitized.contains("sk-proj"))
        XCTAssertFalse(sanitized.contains("ghp_"))
        XCTAssertFalse(sanitized.contains("secretJwtValue123"))
        XCTAssertFalse(sanitized.contains("138 1234"))
        XCTAssertFalse(sanitized.contains("11010119900307123X"))
        XCTAssertFalse(sanitized.contains("6222 0212"))
        XCTAssertTrue(sanitized.contains("Rust 异步"))
        XCTAssertLessThanOrEqual(sanitized.unicodeScalars.count, 120)

        // Scalar limit keeps tail without splitting multi-scalar emoji
        let longEmojiPrefix = String(repeating: "👍🏻", count: 80) + "结尾保留"
        let tail = try XCTUnwrap(ContextSanitizer.sanitize(longEmojiPrefix, limit: 120))
        XCTAssertLessThanOrEqual(tail.unicodeScalars.count, 120)
        XCTAssertTrue(tail.hasSuffix("结尾保留"))

        // Host fallback rules (WeChat 4.2 nil preceding -> RecentUtteranceCache; Monaco "" -> recentUtterance only; unknown nil -> none)
        var cache = RecentUtteranceCache()
        let t0 = Date(timeIntervalSince1970: 1_000)
        cache.store("刚才聊到了 Kubernetes 集群升级", for: "com.tencent.xinWeChat", at: t0)
        XCTAssertNotNil(cache.text(for: "com.tencent.xinWeChat", at: t0.addingTimeInterval(179)))
        XCTAssertNil(cache.text(for: "com.tencent.xinWeChat", at: t0.addingTimeInterval(181)))

        let wechatCtx = ContextPolicy.context(preceding: nil, recent: "上一句聊到 tokio", category: .imChat)
        XCTAssertNil(wechatCtx.precedingText)
        XCTAssertEqual(wechatCtx.recentUtterance, "上一句聊到 tokio")

        let monacoCtx = ContextPolicy.context(preceding: "", recent: "上一句写了 SetMarkedText", category: .codeTerminal)
        XCTAssertNil(monacoCtx.precedingText)
        XCTAssertEqual(monacoCtx.recentUtterance, "上一句写了 SetMarkedText")

        let unreadableDoc = ContextPolicy.context(preceding: nil, recent: "不应盲猜", category: .docEmail)
        XCTAssertNil(unreadableDoc.precedingText)
        XCTAssertNil(unreadableDoc.recentUtterance)
    }

    // MARK: - P0-3: WhisperGainNormalizer & Causal StreamingWhisperGain

    func testBatchAndStreamingWhisperGainBoostQuietSpeechAndGateSilenceAndLoudSpeech() {
        let sr = 16_000
        // 1. Pure silence -> 0 dB gain
        var silence = [Int16](repeating: 0, count: sr)
        let silenceMetrics = WhisperGainNormalizer.normalize(&silence)
        XCTAssertEqual(silenceMetrics.appliedGainDB, 0)
        XCTAssertTrue(silence.allSatisfy { $0 == 0 })

        // 2. Normal loud speech (~ -15 dBFS) -> 0 dB gain (bit-exact passthrough)
        let loudOriginal: [Int16] = (0..<sr).map { i in
            Int16(8_000.0 * sin(2.0 * .pi * 220.0 * Double(i) / Double(sr)))
        }
        var loudCopy = loudOriginal
        let loudMetrics = WhisperGainNormalizer.normalize(&loudCopy)
        XCTAssertEqual(loudMetrics.appliedGainDB, 0)
        XCTAssertEqual(loudCopy, loudOriginal)

        // 3. Quiet whisper (~ -40 dBFS with breathy high-frequency component after short room floor)
        let quietSamples: [Int16] = (0..<sr).map { i in
            if i < 3_200 { return Int16((i % 2 == 0) ? 12 : -12) } // 200 ms room floor (~ -68 dBFS)
            let voiced = 380.0 * sin(2.0 * .pi * 240.0 * Double(i) / Double(sr))
            let breath = 140.0 * sin(2.0 * .pi * 2_600.0 * Double(i) / Double(sr))
            return Int16((voiced + breath).rounded())
        }
        var batchWhisper = quietSamples
        let batchMetrics = WhisperGainNormalizer.normalize(&batchWhisper)
        XCTAssertGreaterThan(batchMetrics.appliedGainDB, 12.0)
        XCTAssertLessThanOrEqual(batchMetrics.appliedGainDB, 22.0)

        // Causal StreamingWhisperGain fed in 100 ms (1600-sample) chunks
        var streamer = StreamingWhisperGain(sampleRate: sr)
        var streamedOut: [Int16] = []
        for start in stride(from: 0, to: quietSamples.count, by: 1_600) {
            let chunk = Array(quietSamples[start..<min(start + 1_600, quietSamples.count)])
            let out = streamer.process(chunk)
            streamedOut.append(contentsOf: out.samples)
        }
        XCTAssertEqual(streamedOut.count, quietSamples.count)
        XCTAssertTrue(streamer.hasDetectedWhisper)
        let inPeak = quietSamples.dropFirst(3_200).map { abs(Int($0)) }.max() ?? 0
        let outPeak = streamedOut.dropFirst(4_800).map { abs(Int($0)) }.max() ?? 0
        XCTAssertGreaterThan(outPeak, inPeak * 3, "Streaming whisper gain must amplify quiet speech within first second")
        XCTAssertLessThanOrEqual(outPeak, 30_200, "Soft limiter must cap peaks around 0.92 ceiling")
        XCTAssertGreaterThan(StreamingWhisperGain.visualLevel(0.09, isWhispering: true), 0.25)
    }

    // MARK: - P0-5: NetworkGate Physical Offline Lock (0 Outbound Requests)

    func testNetworkGateBlocksEveryCloudAndHTTPExitWithZeroOutboundRequests() async throws {
        let gate = NetworkGate(blocked: true)
        StubProtocol.install { _, _ in
            XCTFail("No network request may leave the process while NetworkGate is locked")
            return .init(status: 500, json: nil)
        }
        let store = InMemorySessionTokenStore(
            StoredSession(
                userID: "u1",
                email: "a@example.com",
                deviceID: "d1",
                refreshToken: "r0",
                refreshExpiresAt: Date().addingTimeInterval(3600).cloudMillis
            )
        )
        let transport = CloudTransport(
            baseURL: URL(string: "https://api.example.test")!,
            clientHeader: "mac/0.7.3 (44)",
            session: StubProtocol.session(),
            timeout: 5,
            gate: gate
        )
        let device = CloudDeviceInfo(id: "d1", platform: "mac", model: "Mac", osVersion: "27.0", appVersion: "0.7.3 (44)", name: "Mac")
        let account = AccountSession(transport: transport, store: store, deviceInfo: { device })
        let client = CloudClient(transport: transport, account: account)

        // 1. Cloud HTTP
        do {
            _ = try await client.config()
            XCTFail("Expected NetworkBlockedError")
        } catch {
            XCTAssertTrue(error is NetworkBlockedError)
        }

        // 2. BYOK URLSessionHTTPTransport
        let http = URLSessionHTTPTransport.make(session: StubProtocol.session(), gate: gate)
        do {
            _ = try await http(HTTPCall(url: URL(string: "https://api.openai.com/v1/chat/completions")!, headers: [:], body: Data(), timeout: 5), nil)
            XCTFail("Expected NetworkBlockedError")
        } catch {
            XCTAssertTrue(error is NetworkBlockedError)
        }

        // 3. WebSocket connector
        let ws = URLSessionRealtimeSocket.connector(gate: gate)
        do {
            _ = try await ws(RealtimeEndpoint(url: URL(string: "wss://api.example.test/v1/audio/realtime")!, headers: [:]))
            XCTFail("Expected NetworkBlockedError")
        } catch {
            XCTAssertTrue(error is NetworkBlockedError)
        }

        // 4. SyncEngine skips immediately
        let sync = SyncEngine(client: client, dictionary: nil, history: nil, wanted: { (true, true) })
        _ = await sync.syncNow()

        XCTAssertEqual(StubProtocol.requests.count, 0, "Outbound HTTP requests must be strictly 0")
        XCTAssertGreaterThanOrEqual(gate.refusedCount, 3)
    }

    // MARK: - BYOK Model Overrides, Settings Compatibility & 18 Dialects

    func testSettingsOverridesCapabilitiesAndEighteenSpokenDialects() throws {
        // Legacy JSON compatibility
        let legacyJSON = #"{"provider":"google","googleModel":"gemini-transcribe-1","googlePolishModel":"gemini-3.8-flash","googleDefaultsRevision":2}"#
        var settings = try JSONDecoder().decode(DictationSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(settings.realtimeStreamingEnabled)
        XCTAssertTrue(settings.realtimePolishEnabled)
        XCTAssertFalse(settings.pureOfflineMode)
        XCTAssertFalse(settings.referencePrecedingText)
        XCTAssertEqual(settings.triggerGesture, .tapToToggle)
        XCTAssertEqual(settings.modelID(.google, .dictate), "gemini-transcribe-1")
        XCTAssertEqual(settings.modelID(.google, .polish), "gemini-3.8-flash")

        // Override precedence & capability detection by model ID rather than enum
        settings.googleModel = .hydrogen4
        settings.modelOverrides["google.dictate"] = "gemini-transcribe-custom-2"
        settings.modelOverrides["qwen.dictate"] = "fun-asr-batch-custom"
        let req = ProviderRequest(
            audio: AudioRecording(wav: Data([1, 2]), duration: 1, hasSpeech: true),
            mode: .dictate,
            googleModel: settings.googleModel,
            qwenModel: .omni38Flash,
            options: settings.requestOptions()
        )
        XCTAssertTrue(req.route(for: .google).usesGoogleTranscribe)
        XCTAssertTrue(req.route(for: .qwen).usesQwenASRPolish)

        // Streaming-only IDs rejected in batch slots, accepted in stream slot
        XCTAssertFalse(ModelCatalog.accepts("qwen-audio-3.1-asr-flash-streaming", provider: .qwen, slot: .dictate))
        XCTAssertTrue(ModelCatalog.accepts("qwen-audio-3.1-asr-flash-streaming", provider: .qwen, slot: .stream))
        XCTAssertTrue(ModelCatalog.accepts("my-custom-asr", provider: .qwen, slot: .stream, family: .dashscopeASR))

        // Base URL HTTPS enforcement
        XCTAssertNil(ServiceBaseURL.normalize("http://insecure.example.com", provider: .openAI))
        XCTAssertEqual(ServiceBaseURL.normalize("https://Gateway.Example.com/v1/", provider: .openAI), "https://gateway.example.com")

        // All 18 dialects in CONTRACT-P1P2.md §5 normalize to `yue` or `zh` upstream and inject dialect rule into prompt
        XCTAssertEqual(SpokenDialect.all.count, 18)
        XCTAssertEqual(SpokenDialect.upstreamHint("yue-Hant-HK"), "yue")
        for dialect in SpokenDialect.all where dialect.tag != "yue-Hant-HK" {
            XCTAssertEqual(SpokenDialect.upstreamHint(dialect.tag), "zh", dialect.tag)
        }
        var preserveOpts = RequestOptions()
        preserveOpts.dialectOutput = .preserve
        let rules = DictationPrompt.extraRules(preserveOpts, languageHint: "cmn-sichuan")
        XCTAssertTrue(rules.contains("Sichuanese"))
        XCTAssertTrue(rules.contains("Keep its own vocabulary"))
    }

    // MARK: - Cloud Realtime `/v1/audio/realtime` & Pure Text SSE

    func testCloudRealtimeSessionBacklogSeqFilteringFallback401RefreshAndInstructionV1() async throws {
        let (client, _) = stubStack()
        await client.account.setAccessTokenForTesting("stale-token", expiresAt: Date().addingTimeInterval(600).cloudMillis)
        StubProtocol.install { req, _ in
            if req.url?.path == "/v1/auth/refresh" {
                return .init(status: 200, json: tokens("fresh-token", "r-next", user: false))
            }
            return apiError(404, "not_found")
        }

        let socket = MockRealtimeSocket()
        let attempts = Box<[RealtimeEndpoint]>([])
        let connector: RealtimeConnector = { endpoint in
            let count = attempts.value.count
            attempts.mutate { $0.append(endpoint) }
            if count == 0 {
                throw RealtimeSocketError.handshake(status: 401)
            }
            return socket
        }

        let outcomes = Box<[CloudChatOutcome]>([])
        let provider = CloudRealtimeProvider(
            client: client,
            connector: connector,
            isEnabled: { true },
            cloudVocabulary: { true },
            onOutcome: { outcome in outcomes.mutate { $0.append(outcome) } }
        )
        let entryID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        let req = ProviderRequest(
            audio: AudioRecording(wav: Data(), duration: 0, hasSpeech: true),
            mode: .rewrite,
            selectedText: "👍🏻请联系雨桐。",
            languageHint: "cmn-sichuan",
            entryID: entryID
        )
        let session = try await provider.open(RealtimeRequest(req), credential: "stale-token")

        // Buffer 3 audio frames before `session.ready`
        let frame = Data(repeating: 0x10, count: RealtimeAudio.frameBytes)
        try await session.send(frame)
        try await session.send(frame)
        try await session.send(frame)

        // Wait until opening frame (`session.start`) arrives on socket
        let startText = try await socket.waitForSentText()
        XCTAssertEqual(attempts.value.count, 2, "401 handshake must refresh once and reconnect")
        XCTAssertEqual(attempts.value[1].headers["Authorization"], "Bearer fresh-token")
        let startJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(startText.utf8)) as? [String: Any])
        XCTAssertEqual(startJSON["type"] as? String, "session.start")
        XCTAssertEqual(startJSON["entry_id"] as? String, entryID.uuidString.lowercased())
        XCTAssertEqual(startJSON["rewrite_schema"] as? String, "instruction_v1")
        XCTAssertEqual(socket.binaryFrameCount, 0, "No binary PCM may be sent before session.ready")

        // Collect updates in background
        let received = Box<[StreamingTranscript]>([])
        let reader = Task {
            for await item in session.updates {
                received.mutate { $0.append(item) }
            }
        }

        // Server sends session.ready, out-of-order seqs, polishing_delta, and final with Unicode scalar spelling_range
        socket.enqueue(.json(["type": "session.ready", "session_id": "s1", "max_audio_seconds": 300]))
        try await socket.waitForBinaryCount(3)
        socket.enqueue(.json(["type": "transcript.partial", "seq": 2, "committed_text": "把雨桐", "unstable_tail": "改成"]))
        socket.enqueue(.json(["type": "transcript.partial", "seq": 1, "committed_text": "旧帧应丢弃", "unstable_tail": ""]))
        socket.enqueue(.json(["type": "transcript.polishing_delta", "seq": 2, "delta": "重复seq丢弃"]))
        socket.enqueue(.json(["type": "transcript.polishing_delta", "seq": 3, "delta": "👍🏻请联系语彤。"]))
        // "👍🏻请联系语彤。": "👍🏻" is 2 Unicode scalars (`👍` + skin tone), "请联系" is 3 scalars -> "语彤" starts at scalar 5, length 2, which maps to Character range 4..<6!
        socket.enqueue(.json([
            "type": "transcript.final",
            "raw_transcript": "把雨桐改成言字旁的语彤云的彤",
            "final_text": "👍🏻请联系语彤。",
            "heytype": [
                "provider": "qwen",
                "models": ["qwen-audio-3.1-asr-flash-streaming", "qwen3.8-flash"],
                "words": 6,
                "rewrite_kind": "spelling",
                "spelling_range": ["start": 5, "length": 2],
            ],
        ]))

        let result = try await session.finish()
        _ = await reader.value
        XCTAssertEqual(result.finalText, "👍🏻请联系语彤。")
        XCTAssertEqual(result.models, ["qwen-audio-3.1-asr-flash-streaming", "qwen3.8-flash"])
        XCTAssertEqual(req.trace.rewriteCheck, .verified)
        XCTAssertEqual(req.trace.spellingRange, 4..<6, "Unicode scalar range 5..<7 after 2-scalar 👍🏻 maps to Character range 4..<6")
        XCTAssertFalse(received.value.contains(where: { $0.text.contains("旧帧") || $0.text.contains("重复seq") }))

        // Error frame with fallback: "batch" throws RealtimeFailure.batch
        let batchSocket = MockRealtimeSocket()
        let batchProvider = CloudRealtimeProvider(client: client, connector: { _ in batchSocket }, isEnabled: { true })
        let s2 = try await batchProvider.open(RealtimeRequest(req), credential: "fresh-token")
        _ = try await batchSocket.waitForSentText()
        batchSocket.enqueue(.json(["type": "error", "code": "provider_timeout", "fallback": "batch"]))
        do {
            _ = try await s2.finish()
            XCTFail("Expected batch fallback")
        } catch let failure as RealtimeFailure {
            XCTAssertEqual(failure, .batch("provider_timeout"))
        }
    }

    func testCloudTextTasksAndSSEStreamReader() async throws {
        let (client, _) = stubStack()
        await client.account.setAccessTokenForTesting("tok", expiresAt: Date().addingTimeInterval(600).cloudMillis)

        // Check wire body for rewrite, ask, translate
        var settings = DictationSettings()
        settings.style = "精炼"
        let rewriteTask = try TextTaskRequest(mode: .rewrite, text: "草稿内容", instruction: "改得更礼貌", preset: .politeWork, settings: settings)
        let body = try JSONSerialization.jsonObject(
            with: CloudJSON.encoder().encode(CloudTextTaskProvider.body(rewriteTask, cloudVocabulary: true, stream: true))
        ) as! [String: Any]
        XCTAssertEqual(body["model"] as? String, "heytype-rewrite")
        XCTAssertEqual(body["stream"] as? Bool, true)
        let ext = try XCTUnwrap(body["heytype"] as? [String: Any])
        XCTAssertEqual(ext["input_modality"] as? String, "text")
        XCTAssertEqual(ext["text_preset"] as? String, "polite_work")
        let parts = ((body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]]) ?? []
        XCTAssertEqual(parts.map { $0["text"] as? String }, ["草稿内容", "改得更礼貌"])

        // Incremental SSE stream reader + error event handling
        let partials = Box<[String]>([])
        let reader = ChatStreamReader { text in partials.mutate { $0.append(text) } }
        let sse = """
        data: {"choices":[{"index":0,"delta":{"content":"第一段"}}]}

        data: {"choices":[{"index":0,"delta":{"content":"第二段"}}]}

        data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"heytype":{"provider":"qwen","models":["qwen3.8-flash"],"words":6}}

        data: [DONE]

        """
        for byte in Data(sse.utf8) {
            try reader.append(Data([byte]))
        }
        let (fullText, meta) = try reader.finish()
        XCTAssertEqual(fullText, "第一段第二段")
        XCTAssertEqual(partials.value, ["第一段", "第一段第二段"])
        XCTAssertEqual(meta?.models, ["qwen3.8-flash"])

        let errReader = ChatStreamReader { _ in }
        let errSSE = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"半截\"}}]}\n\nevent: error\ndata: {\"error\":{\"code\":\"provider_timeout\",\"message\":\"超时\"}}\n\n"
        XCTAssertThrowsError(try errReader.append(Data(errSSE.utf8)))
    }
}

final class MockRealtimeSocket: RealtimeSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [RealtimeFrame] = []
    private var inbox: [Result<RealtimeFrame, Error>] = []
    private var waiter: CheckedContinuation<RealtimeFrame, Error>?

    var binaryFrameCount: Int {
        lock.withLock {
            sent.reduce(0) { count, frame in
                if case .binary = frame { return count + 1 }
                return count
            }
        }
    }

    func enqueue(_ frame: RealtimeFrame) {
        let cont = lock.withLock { () -> CheckedContinuation<RealtimeFrame, Error>? in
            if let w = waiter {
                waiter = nil
                return w
            }
            inbox.append(.success(frame))
            return nil
        }
        cont?.resume(returning: frame)
    }

    func waitForSentText() async throws -> String {
        for _ in 0..<200 {
            if let found = lock.withLock({ () -> String? in
                for f in sent {
                    if case .text(let s) = f { return s }
                }
                return nil
            }) {
                return found
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw DictationError.requestTimedOut
    }

    func waitForBinaryCount(_ count: Int) async throws {
        for _ in 0..<200 {
            if binaryFrameCount >= count { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw DictationError.requestTimedOut
    }

    func send(_ frame: RealtimeFrame) async throws {
        lock.withLock { sent.append(frame) }
    }

    func receive() async throws -> RealtimeFrame {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<RealtimeFrame, Error>) in
            let next = lock.withLock { () -> Result<RealtimeFrame, Error>? in
                guard !inbox.isEmpty else {
                    waiter = cont
                    return nil
                }
                return inbox.removeFirst()
            }
            if let next {
                cont.resume(with: next)
            }
        }
    }

    func ping() async throws {}

    func close() async {
        let cont = lock.withLock { () -> CheckedContinuation<RealtimeFrame, Error>? in
            let w = waiter
            waiter = nil
            return w
        }
        cont?.resume(throwing: RealtimeSocketError.closed(code: 1000))
    }
}
