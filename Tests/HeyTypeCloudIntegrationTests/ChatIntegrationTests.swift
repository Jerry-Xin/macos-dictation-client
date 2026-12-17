import DictationContracts
import Foundation
@testable import HeyTypeCloud
import XCTest

/// CIT-10 … CIT-19: cloud dictation and learning through `POST /v1/chat/completions`.
final class ChatIntegrationTests: XCTestCase {
    var admin: AdminClient!

    override func setUp() async throws {
        _ = try IT.requireServer()
        admin = try await AdminClient.signIn()
        try await MockProvider.reset()
    }

    override func tearDown() async throws {
        try await MockProvider.reset()
    }

    private func signedInDevice(_ tag: String, consents: [ConsentKind] = [.privacy, .cloudAudio]) async throws -> (TestDevice, String) {
        let email = IT.uniqueEmail(tag)
        try await admin.invite([email])
        let device = try TestDevice()
        try await device.signInAndConsent(email, consents)
        return (device, email)
    }

    /// CIT-10 All five modes return the final text; the trace records the server's model calls and the
    /// weekly quota (input and output tokens) is reported back.
    func testAllFiveModes() async throws {
        let (device, _) = try await signedInDevice("modes")
        let outcomes = OutcomeLog()
        let provider = device.speech(onOutcome: { outcomes.append($0) })
        for mode in DictationMode.allCases {
            let entry = UUID()
            let request = ProviderRequest(audio: testAudio(), mode: mode, vocabulary: ["HeyType"], targetLanguage: "English",
                                          selectedText: mode == .rewrite || mode == .ask ? "需要改写的选中文字" : nil,
                                          style: "简洁", languageHint: "zh-CN", entryID: entry)
            let text = try await provider.process(request, apiKey: try await device.token())
            XCTAssertFalse(text.isEmpty, "\(mode) returns text")
            XCTAssertFalse(request.trace.models.isEmpty, "\(mode) records the model calls")
            let outcome = try XCTUnwrap(outcomes.items.last)
            XCTAssertEqual(outcome.entryID, entry)
            XCTAssertEqual(outcome.provider, "google")
            XCTAssertEqual(outcome.models, request.trace.models)
        }
        let quota = try XCTUnwrap(outcomes.items.last?.quota)
        XCTAssertGreaterThan(quota.tokens.used, 0)
        XCTAssertEqual(quota.tokens.used, (quota.tokens.input ?? 0) + (quota.tokens.output ?? 0))
        XCTAssertEqual(quota.tokens.limit, 2_000_000)
        XCTAssertNotNil(quota.resetsAt)

        // The provider saw the selected text and target language, never a client prompt.
        let requests = try await MockProvider.requests()
        let texts = requests.compactMap { $0["text"] as? String }
        XCTAssertTrue(texts.contains { $0.contains("需要改写的选中文字") }, "selection reaches the provider")
        XCTAssertTrue(texts.contains { $0.contains("English") }, "translation target reaches the provider")

        let config = try await device.client.config()
        XCTAssertEqual(config.usage?.tokens.used, quota.tokens.used)
        let usage = try await device.client.usage(.day)
        let today = try XCTUnwrap(usage.items.last)
        XCTAssertEqual(today.requests, Int64(DictationMode.allCases.count))
        XCTAssertGreaterThan(today.inputTokens, 0)
        XCTAssertGreaterThan(today.outputTokens, 0)
    }

    /// CIT-11 Without the `cloud_audio` consent an audio request asks for it.
    func testCloudAudioConsentRequired() async throws {
        let (device, _) = try await signedInDevice("audioconsent", consents: [.privacy])
        do {
            _ = try await device.speech().process(ProviderRequest(audio: testAudio(), mode: .dictate), apiKey: try await device.token())
            XCTFail("expected consent_required")
        } catch {
            XCTAssertEqual(error as? DictationError, .consentRequired(kind: "cloud_audio"))
        }
        try await device.consent(.cloudAudio)
        let text = try await device.speech().process(ProviderRequest(audio: testAudio(), mode: .dictate), apiKey: try await device.token())
        XCTAssertEqual(text, "你好，世界。")
    }

    /// CIT-12 Learning goes through `heytype-learn`; the raw reply is validated locally.
    func testLearnThroughCloud() async throws {
        let (device, _) = try await signedInDevice("learn")
        let edit = try XCTUnwrap(CorrectionEdit(original: "我每天都用 cloud code 写代码", edited: "我每天都用 Claude Code 写代码"))
        let term = try await device.speech().identify(edit, model: "ignored", apiKey: try await device.token(), timeoutSeconds: 20)
        XCTAssertEqual(term, "Claude Code")
        let learn = try await MockProvider.requests().last
        XCTAssertEqual(learn?["kind"] as? String, "learn")
    }

    /// CIT-13 The same Idempotency-Key returns the first result without billing twice.
    func testIdempotencyKeyIsNotBilledTwice() async throws {
        let (device, _) = try await signedInDevice("idem")
        let body = device.speech().chatRequest(for: ProviderRequest(audio: testAudio(), mode: .dictate, entryID: UUID()))
        let key = UUID().uuidString.lowercased()
        let first = try await device.client.chat(body, idempotencyKey: key)
        let second = try await device.client.chat(body, idempotencyKey: key)
        XCTAssertEqual(first.id, second.id)
        let config = try await device.client.config()
        XCTAssertEqual(config.usage?.tokens.used, first.usage?.totalTokens, "billed once")
        let calls = try await MockProvider.requests().count
        XCTAssertEqual(calls, 1, "the provider is called once")
    }

    /// CIT-14 With dictionary sync the request asks for the account dictionary (`source: cloud`).
    func testCloudVocabularyUsesAccountDictionary() async throws {
        let (device, _) = try await signedInDevice("cloudvocab")
        _ = device.dictionary.add("Kubernetes", source: .manual)
        _ = device.dictionary.add("gRPC", source: .manual)
        try await device.dictionarySync().run()
        let body = device.speech(cloudVocabulary: true).chatRequest(for: ProviderRequest(audio: testAudio(), mode: .dictate))
        let response = try await device.client.chat(body, idempotencyKey: UUID().uuidString)
        XCTAssertEqual(response.heytype?.vocabulary?.total, 2)
        let inline = device.speech().chatRequest(for: ProviderRequest(audio: testAudio(), mode: .dictate, vocabulary: ["Swift"]))
        let r2 = try await device.client.chat(inline, idempotencyKey: UUID().uuidString)
        XCTAssertEqual(r2.heytype?.vocabulary?.total, 1)
    }

    /// CIT-15 No speech: `422 no_speech` maps to the existing "no text" result.
    func testNoSpeech() async throws {
        let (device, _) = try await signedInDevice("nospeech")
        try await MockProvider.set(["final_text": ""])
        do {
            _ = try await device.speech().process(ProviderRequest(audio: testAudio(), mode: .dictate), apiKey: try await device.token())
            XCTFail("expected no_speech")
        } catch {
            XCTAssertEqual(error as? DictationError, .noTranscript)
        }
    }

    /// CIT-16 Provider failure: `502 provider_error` is a retryable provider error.
    func testProviderErrorIsRetryable() async throws {
        let (device, _) = try await signedInDevice("provider")
        try await MockProvider.set(["status": 500])
        do {
            _ = try await device.speech().process(ProviderRequest(audio: testAudio(), mode: .dictate), apiKey: try await device.token())
            XCTFail("expected provider error")
        } catch {
            guard case .providerUnavailable = error as? DictationError else { return XCTFail("got \(error)") }
        }
    }

    /// CIT-17 Personal weekly quota reached: `402 quota_exceeded` with the reset time; no automatic
    /// fallback to the user's own key.
    func testPersonalQuotaExceeded() async throws {
        let (device, email) = try await signedInDevice("quota")
        let id = try await admin.userID(email)
        try await admin.setWeeklyTokens(id, 1)
        defer { Task { try? await self.admin.setWeeklyTokens(id, nil) } }
        let provider = device.speech()
        _ = try? await provider.process(ProviderRequest(audio: testAudio(), mode: .dictate), apiKey: try await device.token())
        do {
            _ = try await provider.process(ProviderRequest(audio: testAudio(), mode: .dictate), apiKey: try await device.token())
            XCTFail("expected quota_exceeded")
        } catch {
            guard case .cloudQuotaExceeded(let resetsAt) = error as? DictationError else { return XCTFail("got \(error)") }
            XCTAssertNotNil(resetsAt)
            XCTAssertGreaterThan(resetsAt ?? .distantPast, Date())
        }
    }

    /// CIT-18 Client older than the minimum version: `426` → "update HeyType".
    func testUpgradeRequired() async throws {
        let email = IT.uniqueEmail("old")
        try await admin.invite([email])
        let device = try TestDevice()
        try await device.signInAndConsent(email)
        let old = device.client(clientHeader: itPrimaryPlatform == "ios" ? "ios/0.1.9 (38)" : "mac/0.6.9 (39)")
        do {
            _ = try await CloudSpeechProvider(client: old).process(ProviderRequest(audio: testAudio(), mode: .dictate),
                                                                   apiKey: try await device.token())
            XCTFail("expected upgrade_required")
        } catch {
            XCTAssertEqual(error as? DictationError, .upgradeRequired)
        }
    }

    /// CIT-19 Network resend reuses the attempt's Idempotency-Key; a user retry gets a new one.
    func testUserRetryUsesNewAttempt() async throws {
        let (device, _) = try await signedInDevice("retry")
        let provider = device.speech()
        let request = ProviderRequest(audio: testAudio(), mode: .dictate, entryID: UUID())
        _ = try await provider.process(request, apiKey: try await device.token())
        _ = try await provider.process(request, apiKey: try await device.token())
        let calls = try await MockProvider.requests().count
        XCTAssertEqual(calls, 2, "two user attempts are two provider calls")
    }
}

final class OutcomeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [CloudChatOutcome] = []
    func append(_ value: CloudChatOutcome) { lock.withLock { values.append(value) } }
    var items: [CloudChatOutcome] { lock.withLock { values } }
}
