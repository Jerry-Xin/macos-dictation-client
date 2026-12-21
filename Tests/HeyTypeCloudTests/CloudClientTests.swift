import DictationContracts
import Foundation
@testable import HeyTypeCloud
import XCTest

/// U-01 … U-12: request shape, response parsing, error mapping and token handling (stubbed HTTP).
final class CloudClientTests: XCTestCase {
    private func request(_ mode: DictationMode, selection: String? = nil, vocabulary: [String] = []) -> ProviderRequest {
        ProviderRequest(audio: AudioRecording(wav: Data([1, 2, 3, 4]), duration: 1, hasSpeech: true), mode: mode,
                        vocabulary: vocabulary, targetLanguage: "日本語", selectedText: selection, style: "简洁",
                        languageHint: "zh-CN", writingVariant: nil, entryID: UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF"))
    }

    /// U-01 Body: one user message, input_audio WAV, selection only for rewrite/ask, model alias per mode,
    /// heytype extension fields, no system message, stream false.
    func testChatRequestShape() throws {
        let (client, _) = stubStack()
        let provider = CloudSpeechProvider(client: client)
        let expected: [DictationMode: String] = [.dictate: "heytype-dictate", .verbatim: "heytype-verbatim",
                                                 .translate: "heytype-translate", .rewrite: "heytype-rewrite", .ask: "heytype-ask"]
        for mode in DictationMode.allCases {
            let body = try JSONSerialization.jsonObject(with: CloudJSON.encoder().encode(
                provider.chatRequest(for: request(mode, selection: "选中的文字", vocabulary: ["Kubernetes"])))) as! [String: Any]
            XCTAssertEqual(body["model"] as? String, expected[mode])
            XCTAssertEqual(body["stream"] as? Bool, false)
            let messages = body["messages"] as! [[String: Any]]
            XCTAssertEqual(messages.count, 1)
            XCTAssertEqual(messages[0]["role"] as? String, "user")
            let parts = messages[0]["content"] as! [[String: Any]]
            XCTAssertEqual(parts[0]["type"] as? String, "input_audio")
            let audio = parts[0]["input_audio"] as! [String: Any]
            XCTAssertEqual(audio["format"] as? String, "wav")
            XCTAssertEqual(audio["data"] as? String, Data([1, 2, 3, 4]).base64EncodedString())
            let hasSelection = mode == .rewrite || mode == .ask
            XCTAssertEqual(parts.count, hasSelection ? 2 : 1, "\(mode)")
            if hasSelection { XCTAssertEqual(parts[1]["type"] as? String, "text"); XCTAssertEqual(parts[1]["text"] as? String, "选中的文字") }
            let ext = body["heytype"] as! [String: Any]
            XCTAssertEqual(ext["entry_id"] as? String, "6f9619ff-8b86-d011-b42d-00c04fc964ff")
            XCTAssertEqual(ext["language_hint"] as? String, "zh-CN")
            XCTAssertEqual(ext["whisper"] as? Bool, false)
            XCTAssertEqual(ext["target_language"] as? String, mode == .translate ? "日本語" : nil)
            XCTAssertEqual(ext["style"] as? String, mode == .dictate || mode == .translate ? "简洁" : "")
            let vocabulary = ext["vocabulary"] as? [String: Any]
            XCTAssertEqual(vocabulary?["source"] as? String, "inline")
            XCTAssertEqual(vocabulary?["terms"] as? [String], ["Kubernetes"])
            XCTAssertNil(body["temperature"])
        }
    }

    /// U-02 Vocabulary source: cloud when dictionary sync is on, inline terms otherwise, none when empty.
    func testVocabularySource() throws {
        let (client, _) = stubStack()
        func source(_ cloud: Bool, _ terms: [String]) throws -> [String: String]? {
            let body = try JSONSerialization.jsonObject(with: CloudJSON.encoder().encode(
                CloudSpeechProvider(client: client, cloudVocabulary: { cloud }).chatRequest(for: request(.dictate, vocabulary: terms)))) as! [String: Any]
            let v = (body["heytype"] as! [String: Any])["vocabulary"] as? [String: Any]
            return v.map { v in ["source": v["source"] as? String ?? "", "terms": (v["terms"] as? [String])?.joined(separator: ",") ?? "-"] }
        }
        XCTAssertEqual(try source(true, ["A"]), ["source": "cloud", "terms": "-"])
        XCTAssertEqual(try source(false, ["A", "B"]), ["source": "inline", "terms": "A,B"])
        XCTAssertEqual(try source(false, []), ["source": "none", "terms": "-"])
    }

    /// U-03 Response: text from choices[0], trace from heytype.calls (transcript on the first of two
    /// calls), quota with input and output, unknown fields ignored; headers carry token, client and key.
    func testResponseParsingAndHeaders() async throws {
        let (client, _) = stubStack()
        StubProtocol.install { request, _ in
            if request.url!.path == "/v1/auth/refresh" { return .init(status: 200, json: tokens("a1", "r1", user: false)) }
            return .init(status: 200, json: chatReply(calls: ["gemini-transcribe-1", "gemini-3.8-flash"], transcript: "原文"))
        }
        let outcomes = Box<[CloudChatOutcome]>([])
        let provider = CloudSpeechProvider(client: client, onOutcome: { outcome in outcomes.mutate { $0.append(outcome) } })
        let req = request(.dictate)
        let text = try await provider.process(req, apiKey: "token-1")
        XCTAssertEqual(text, "最终文字")
        XCTAssertEqual(req.trace.models, ["gemini-transcribe-1", "gemini-3.8-flash"])
        let quota = try XCTUnwrap(outcomes.value.first?.quota)
        XCTAssertEqual(quota.tokens.input, 713840)
        XCTAssertEqual(quota.tokens.output, 22036)
        XCTAssertEqual(quota.percent, 36)
        XCTAssertEqual(quota.percentText, "36.79")
        let sent = try XCTUnwrap(StubProtocol.requests.last?.request)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer token-1")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-HeyType-Client"), "mac/0.7.0 (41)")
        XCTAssertNotNil(sent.value(forHTTPHeaderField: "Idempotency-Key"))
        XCTAssertEqual(sent.url?.path, "/v1/chat/completions")
    }

    /// U-04 Error mapping table (design 4.5).
    func testErrorMapping() {
        func map(_ status: Int, _ code: String, _ details: CloudErrorDetails? = nil) -> DictationError {
            CloudErrorMapping.dictationError(CloudAPIError(status: status, code: code, details: details))
        }
        let resets = Date(cloudMillis: 1766332800000)
        XCTAssertEqual(map(401, "unauthorized"), .signInRequired)
        XCTAssertEqual(map(401, "session_revoked"), .signInRequired)
        XCTAssertEqual(map(402, "quota_exceeded", .init(resetsAt: 1766332800000, dimension: "tokens")), .cloudQuotaExceeded(resetsAt: resets))
        XCTAssertEqual(map(503, "daily_limit_reached", .init(resetsAt: 1766332800000, period: "day")), .cloudUnavailable(period: .day, resumesAt: resets))
        XCTAssertEqual(map(503, "daily_limit_reached", .init(period: "month")), .cloudUnavailable(period: .month, resumesAt: nil))
        XCTAssertEqual(map(403, "account_disabled"), .accountDisabled)
        XCTAssertEqual(map(403, "consent_required", .init(kind: "cloud_audio")), .consentRequired(kind: "cloud_audio"))
        XCTAssertEqual(map(426, "upgrade_required"), .upgradeRequired)
        XCTAssertEqual(map(422, "no_speech"), .noTranscript)
        XCTAssertEqual(map(429, "rate_limited"), .rateLimited)
        XCTAssertEqual(map(502, "provider_error", .init(status: 500)), .providerUnavailable(status: 500))
        XCTAssertEqual(map(504, "provider_timeout"), .requestTimedOut)
        XCTAssertEqual(map(400, "model_not_found"), .invalidRequest)
        XCTAssertEqual(map(413, "audio_too_long"), .invalidRequest)
        XCTAssertEqual(CloudErrorMapping.dictationError(CloudClientError.network) as? DictationError, .networkUnavailable)
        XCTAssertEqual(CloudErrorMapping.dictationError(CloudClientError.timedOut) as? DictationError, .requestTimedOut)
        let feature = CloudAPIError(status: 403, code: "forbidden", details: .init(feature: "history_sync"))
        XCTAssertEqual(feature.disabledFeature, .historySync)
    }

    /// U-05 Messages for the new errors exist in Chinese and English.
    func testNewErrorTexts() {
        let date = Date(cloudMillis: 1766332800000)
        for error in [DictationError.signInRequired, .accountDisabled, .upgradeRequired, .cloudQuotaExceeded(resetsAt: date),
                      .cloudQuotaExceeded(resetsAt: nil), .cloudUnavailable(period: .day, resumesAt: date),
                      .cloudUnavailable(period: .month, resumesAt: nil), .consentRequired(kind: "privacy")] {
            XCTAssertFalse(error.description(in: .chinese).isEmpty)
            XCTAssertFalse(error.description(in: .english).isEmpty)
        }
        XCTAssertTrue(DictationError.cloudUnavailable(period: .month, resumesAt: nil).description(in: .chinese).contains("本月"))
        XCTAssertTrue(DictationError.cloudUnavailable(period: .day, resumesAt: nil).description(in: .chinese).contains("今日"))
        XCTAssertEqual(DictationError.signInRequired.description(in: .chinese), "登录已失效，请重新登录 HeyType。")
    }

    /// U-06 A 401 refreshes once and retries with the new token; the refresh token rotates.
    func testUnauthorizedRefreshesOnce() async throws {
        let (client, store) = stubStack()
        StubProtocol.install { request, body in
            switch request.url!.path {
            case "/v1/auth/refresh":
                XCTAssertEqual(jsonBody(body)["refresh_token"] as? String, "r0")
                return .init(status: 200, json: tokens("a-new", "r1", user: false))
            default:
                return request.value(forHTTPHeaderField: "Authorization") == "Bearer a-new"
                    ? .init(status: 200, json: ["user": ["id": "u1", "email": "a@example.com"], "consents": ["privacy": "v1"]])
                    : apiError(401, "unauthorized")
            }
        }
        let me = try await client.me()
        XCTAssertEqual(me.user?.email, "a@example.com")
        XCTAssertEqual(StubProtocol.requests.map(\.request.url!.path), ["/v1/auth/refresh", "/v1/me"],
                       "no stored access token: refresh first, then one call")
        XCTAssertEqual(try store.load()?.refreshToken, "r1")

        // A rejected token: exactly one refresh and one retry.
        await client.account.setAccessTokenForTesting("stale", expiresAt: Date().addingTimeInterval(600).cloudMillis)
        StubProtocol.install { request, _ in
            switch request.url!.path {
            case "/v1/auth/refresh": return .init(status: 200, json: tokens("a-new", "r2", user: false))
            default:
                return request.value(forHTTPHeaderField: "Authorization") == "Bearer a-new"
                    ? .init(status: 200, json: ["user": ["id": "u1", "email": "a@example.com"]]) : apiError(401, "unauthorized")
            }
        }
        _ = try await client.me()
        XCTAssertEqual(StubProtocol.requests.map(\.request.url!.path), ["/v1/me", "/v1/auth/refresh", "/v1/me"])
    }

    /// U-07 Refresh rejected → signed out (expired), `signInRequired`; session_revoked → revoked.
    func testRefreshFailureSignsOut() async throws {
        for (code, reason) in [("unauthorized", SignOutReason.expired), ("session_revoked", .revoked)] {
            let (client, store) = stubStack()
            let events = Box<[AccountEvent]>([])
            await client.account.observe { e in events.mutate { $0.append(e) } }
            StubProtocol.install { _, _ in apiError(401, code) }
            do {
                _ = try await client.config()
                XCTFail("expected signInRequired")
            } catch {
                XCTAssertEqual(error as? CloudClientError, .signInRequired)
            }
            XCTAssertEqual(events.value, [.signedOut(reason)])
            XCTAssertNil(try store.load())
        }
    }

    /// U-08 account_disabled from any endpoint ends the session.
    func testAccountDisabledEndsSession() async throws {
        let (client, store) = stubStack()
        await client.account.setAccessTokenForTesting("a", expiresAt: Date().addingTimeInterval(600).cloudMillis)
        let events = Box<[AccountEvent]>([])
        await client.account.observe { e in events.mutate { $0.append(e) } }
        StubProtocol.install { _, _ in apiError(403, "account_disabled") }
        do { _ = try await client.devices(); XCTFail() } catch {
            XCTAssertEqual((error as? CloudClientError)?.code, "account_disabled")
        }
        XCTAssertEqual(events.value, [.signedOut(.disabled)])
        XCTAssertNil(try store.load())
    }

    /// U-09 A network failure is resent once with the same Idempotency-Key; a new request gets a new key.
    func testIdempotencyKeyReuse() async throws {
        let (client, _) = stubStack()
        let calls = Box(0)
        StubProtocol.install { _, _ in
            calls.mutate { $0 += 1 }
            return calls.value % 2 == 1 ? .init(status: 0, json: nil, error: .networkConnectionLost) : .init(status: 200, json: chatReply())
        }
        let provider = CloudSpeechProvider(client: client)
        _ = try await provider.process(request(.dictate), apiKey: "t")
        _ = try await provider.process(request(.dictate), apiKey: "t")
        let keys = StubProtocol.requests.compactMap { $0.request.value(forHTTPHeaderField: "Idempotency-Key") }
        XCTAssertEqual(keys.count, 4)
        XCTAssertEqual(keys[0], keys[1], "network resend reuses the attempt key")
        XCTAssertEqual(keys[2], keys[3])
        XCTAssertNotEqual(keys[0], keys[2], "a new request (user retry) uses a new key")
    }

    /// U-10 Learning uses heytype-learn with the CorrectionEdit JSON and validates the raw reply.
    func testLearnRequest() async throws {
        let (client, _) = stubStack()
        StubProtocol.install { _, _ in .init(status: 200, json: chatReply(text: #"{"old":"cloud code","new":"Claude Code"}"#)) }
        let edit = try XCTUnwrap(CorrectionEdit(original: "I use cloud code daily", edited: "I use Claude Code daily"))
        let term = try await CloudSpeechProvider(client: client).identify(edit, model: "ignored", apiKey: "t", timeoutSeconds: 5)
        XCTAssertEqual(term, "Claude Code")
        let body = jsonBody(StubProtocol.requests.last?.body)
        XCTAssertEqual(body["model"] as? String, "heytype-learn")
        let message = (body["messages"] as! [[String: Any]])[0]
        let content = try XCTUnwrap(message["content"] as? String)
        let sent = try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: String]
        XCTAssertEqual(sent, ["original": edit.original, "edited": edit.edited])
        XCTAssertEqual(body["heytype"] as? [String: String], ["learn_format": "multi"])
    }

    /// U-11 Legal text and consent: 409 conflict surfaces as an API error; success records the version.
    func testConsentFlow() async throws {
        let (client, _) = stubStack()
        await client.account.setAccessTokenForTesting("a", expiresAt: Date().addingTimeInterval(600).cloudMillis)
        StubProtocol.install { request, body in
            if request.url!.path.hasPrefix("/v1/legal/") {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "legal text needs no session")
                return .init(status: 200, json: ["kind": "history_sync", "version": "2026-12-17.1", "title": "历史同步说明",
                                                 "content_markdown": "**不含录音**", "published_at": 1])
            }
            return jsonBody(body)["version"] as? String == "2026-12-17.1"
                ? .init(status: 200, json: ["id": "c1", "granted_at": 1]) : apiError(409, "conflict")
        }
        let text = try await client.legal(.historySync)
        XCTAssertEqual(text.contentMarkdown, "**不含录音**")
        do { try await client.grantConsent(.historySync, version: "old"); XCTFail() } catch {
            XCTAssertEqual((error as? CloudClientError)?.code, "conflict")
        }
        try await client.grantConsent(.historySync, version: text.version)
        let saved = await client.account.account?.consentVersion(.historySync)
        XCTAssertEqual(saved, "2026-12-17.1")
    }

    /// U-12 Sign-in: invite_required surfaces; verify stores the refresh token and device info.
    func testSignInFlow() async throws {
        let (client, store) = stubStack(signedIn: false)
        StubProtocol.install { request, body in
            switch request.url!.path {
            case "/v1/auth/email/start":
                return jsonBody(body)["email"] as? String == "new@example.com" ? .init(status: 204, json: nil) : apiError(403, "invite_required")
            default:
                let device = jsonBody(body)["device"] as? [String: Any]
                XCTAssertEqual(device?["platform"] as? String, "mac")
                XCTAssertEqual(device?["app_version"] as? String, "0.7.0 (41)")
                return .init(status: 200, json: tokens("a", "r", user: true))
            }
        }
        do { try await client.account.startEmailSignIn("other@example.com"); XCTFail() } catch {
            XCTAssertEqual((error as? CloudClientError)?.code, "invite_required")
        }
        try await client.account.startEmailSignIn("  New@Example.com ")
        let result = try await client.account.verify(email: "new@example.com", code: " 123456 ")
        XCTAssertTrue(result.isNewUser)
        XCTAssertEqual(try store.load()?.refreshToken, "r")
        XCTAssertEqual(jsonBody(StubProtocol.requests.last?.body)["code"] as? String, "123456")
    }

    /// U-13 /v1/config limits decode optional vocabulary_limit for cloud dictionary display.
    func testConfigDecodesVocabularyLimit() throws {
        let withLimit = Data(#"""
        {
          "models": ["heytype-dictate"],
          "profile": {"id": "standard", "title": "标准"},
          "limits": {"max_audio_seconds": 300, "dictionary_capacity": 5000, "vocabulary_limit": 2000, "max_selected_text": 4000},
          "features": {"history_sync": true, "dictionary_sync": true},
          "consent_versions": {"privacy": "2026-12-16.1"}
        }
        """#.utf8)
        let cfg = try CloudJSON.decoder().decode(CloudConfig.self, from: withLimit)
        XCTAssertEqual(cfg.limits?.dictionaryCapacity, 5000)
        XCTAssertEqual(cfg.limits?.vocabularyLimit, 2000)

        let legacy = Data(#"""
        {
          "limits": {"max_audio_seconds": 300, "dictionary_capacity": 5000},
          "features": {"history_sync": true, "dictionary_sync": true},
          "consent_versions": {}
        }
        """#.utf8)
        let legacyCfg = try CloudJSON.decoder().decode(CloudConfig.self, from: legacy)
        XCTAssertNil(legacyCfg.limits?.vocabularyLimit)
    }

    /// U-14 If secure storage fails during token rotation (e.g. while screen-locked), in-memory tokens
    /// still advance so subsequent refreshes never replay a rotated refresh token, and the pending
    /// session is persisted automatically once storage becomes writable again.
    func testRefreshUpdatesMemoryWhenStoreSaveFailsAndFlushesLater() async throws {
        let initial = StoredSession(userID: "u1", email: "a@example.com", deviceID: "d1",
                                    refreshToken: "r0", refreshExpiresAt: Date().addingTimeInterval(86400).cloudMillis,
                                    consents: ["privacy": "v1"])
        let store = LockableSessionTokenStore(initial)
        let transport = CloudTransport(baseURL: URL(string: "https://api.example.test")!, clientHeader: "mac/0.7.1 (42)",
                                       session: StubProtocol.session(), timeout: 5)
        let device = CloudDeviceInfo(id: "d1", platform: "mac", model: "Mac15,3", osVersion: "15.2", appVersion: "0.7.1 (42)", name: "Mac")
        let account = AccountSession(transport: transport, store: store, deviceInfo: { device })

        // Simulate locked screen: disk/SEP writes fail during refresh.
        store.locked = true
        var sentRefreshTokens: [String] = []
        let lock = NSLock()
        StubProtocol.install { request, body in
            XCTAssertEqual(request.url?.path, "/v1/auth/refresh")
            let sent = jsonBody(body)["refresh_token"] as? String ?? ""
            let step: Int = lock.withLock {
                sentRefreshTokens.append(sent)
                return sentRefreshTokens.count
            }
            return .init(status: 200, json: tokens("a\(step)", "r\(step)", user: false))
        }

        // First refresh while locked must still succeed in memory and mark pending save.
        let t1 = try await account.validAccessToken()
        XCTAssertEqual(t1, "a1")
        let pending1 = await account.hasPendingSave
        XCTAssertTrue(pending1)
        XCTAssertEqual(try store.load()?.refreshToken, "r0", "disk still has r0 while locked")

        // Second refresh while STILL locked must send r1 (in-memory rotated token), NEVER stale r0!
        let t2 = try await account.validAccessToken(forceRefresh: true)
        XCTAssertEqual(t2, "a2")
        XCTAssertEqual(lock.withLock { sentRefreshTokens }, ["r0", "r1"])

        // Once unlocked, validAccessToken() (or flushPendingSave()) flushes r2 to persistent storage.
        store.locked = false
        let cached = try await account.validAccessToken()
        XCTAssertEqual(cached, "a2")
        let pending2 = await account.hasPendingSave
        XCTAssertFalse(pending2)
        XCTAssertEqual(try store.load()?.refreshToken, "r2")
    }
}

private final class LockableSessionTokenStore: SessionTokenStore, @unchecked Sendable {
    struct LockedError: Error {}
    private let lock = NSLock()
    private var value: StoredSession?
    private var isLocked = false

    init(_ initial: StoredSession?) { value = initial }

    var locked: Bool {
        get { lock.withLock { isLocked } }
        set { lock.withLock { isLocked = newValue } }
    }

    func load() throws -> StoredSession? { lock.withLock { value } }

    func save(_ session: StoredSession) throws {
        try lock.withLock {
            if isLocked { throw LockedError() }
            value = session
        }
    }

    func clear() throws { lock.withLock { value = nil } }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.withLock { stored } }
    func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&stored) } }
}
