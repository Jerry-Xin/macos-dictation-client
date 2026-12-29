import DictationContracts
import Foundation

/// What a successful cloud request reports besides the text (for the history and usage display).
public struct CloudChatOutcome: Sendable {
    public let entryID: UUID?
    public let provider: String?
    public let models: [String]
    public let quota: CloudUsage?
    public let words: Int?
}

/// HeyType Cloud implementation of both provider protocols, using `POST /v1/chat/completions`.
///
/// Never add it to the BYOK `services` array: providers are keyed by `id` and the cloud has no
/// `ProviderID`. It is reached only through the service resolver and the learner's cloud path.
public struct CloudSpeechProvider: SpeechProvider, CorrectionProvider {
    /// Required by the protocols; not read by any code path (see the type comment).
    public var id: ProviderID { .google }

    private let client: CloudClient
    private let cloudVocabulary: @Sendable () -> Bool
    private let onOutcome: @Sendable (CloudChatOutcome) -> Void
    private let timeout: TimeInterval
    private let networkRetries: Int

    /// - Parameters:
    ///   - cloudVocabulary: `true` while dictionary sync is on for the account (`vocabulary.source = cloud`).
    ///   - onOutcome: receives provider, models and the fresh weekly quota after each success.
    public init(client: CloudClient, timeout: TimeInterval = 60, networkRetries: Int = 1,
                cloudVocabulary: @escaping @Sendable () -> Bool = { false },
                onOutcome: @escaping @Sendable (CloudChatOutcome) -> Void = { _ in }) {
        self.client = client
        self.timeout = timeout
        self.networkRetries = networkRetries
        self.cloudVocabulary = cloudVocabulary
        self.onOutcome = onOutcome
    }

    public static func model(for mode: DictationMode) -> String {
        switch mode {
        case .dictate: "heytype-dictate"
        case .verbatim: "heytype-verbatim"
        case .translate: "heytype-translate"
        case .rewrite: "heytype-rewrite"
        case .ask: "heytype-ask"
        }
    }

    /// The server applies spelling instructions and returns the finished text.
    static let rewriteSchema = "instruction_v1"

    public static let learnModel = "heytype-learn"

    /// The documented request body. Only one `user` message; prompts are built on the server.
    public func chatRequest(for request: ProviderRequest) -> ChatRequest {
        var parts: [ContentPart] = [.inputAudio(data: request.audio.wav.base64EncodedString(), format: "wav")]
        let selection = request.selectedText.flatMap { $0.isEmpty ? nil : $0 }
        if let selection, request.mode == .rewrite || request.mode == .ask { parts.append(.text(selection)) }
        let terms = Array(request.vocabulary.suffix(DictionaryVocabulary.capacity))
        let vocabulary: VocabularySource = cloudVocabulary() ? .cloud : (terms.isEmpty ? .none : .inline(terms))
        let style = request.mode == .dictate || request.mode == .translate ? request.style : nil
        var ext = HeyTypeExtension(
            entryId: request.entryID?.uuidString.lowercased(),
            languageHint: request.languageHint, writingVariant: request.writingVariant,
            targetLanguage: request.mode == .translate ? request.targetLanguage : nil,
            style: style, vocabulary: vocabulary)
        ext.apply(request.options, mode: request.mode)
        if request.mode == .rewrite { ext.rewriteSchema = Self.rewriteSchema }
        return ChatRequest(model: Self.model(for: request.mode),
                           messages: [ChatMessage(content: .parts(parts))], heytype: ext)
    }

    /// `apiKey` is the access token resolved for this request.
    public func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
        let body = chatRequest(for: request)
        let response = try await send(body, token: apiKey, timeout: timeout, key: request.options.idempotencyKey)
        let calls = response.heytype?.calls ?? []
        for (index, call) in calls.enumerated() {
            request.trace.record(call.model, transcript: index == 0 && calls.count > 1 ? response.heytype?.transcript : nil)
        }
        if calls.isEmpty { for model in response.heytype?.models ?? [] { request.trace.record(model) } }
        onOutcome(CloudChatOutcome(entryID: request.entryID, provider: response.heytype?.provider,
                                   models: calls.map(\.model), quota: response.heytype?.quota,
                                   words: response.heytype?.words))
        guard let text = response.text else { throw DictationError.invalidResponse }
        if request.mode == .rewrite { request.trace.recordCloudRewrite(response.heytype, text: text) }
        return text
    }

    /// Dictionary learning through `heytype-learn`; the model's raw reply is validated locally.
    public func identify(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> String? {
        try await identifyTerms(edit, model: model, apiKey: apiKey, timeoutSeconds: timeoutSeconds).first
    }

    /// Asks the server for every corrected term (`heytype.learn_format = multi`).
    public func identifyTerms(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> [String] {
        let body = ChatRequest(model: Self.learnModel, messages: [ChatMessage(content: .text(try edit.json()))],
                               heytype: HeyTypeExtension(learnFormat: Self.learnFormat))
        let response = try await send(body, token: apiKey, timeout: TimeInterval(timeoutSeconds))
        guard let reply = response.text else { throw DictationError.invalidResponse }
        return try edit.validatedTerms(from: reply)
    }

    public static let learnFormat = "multi"

    /// One attempt ID per request; a network resend reuses it so the server never bills twice.
    private func send(_ body: ChatRequest, token: String, timeout: TimeInterval, key: String? = nil) async throws -> ChatResponse {
        let attemptID = key ?? UUID().uuidString.lowercased()
        var retries = networkRetries
        while true {
            do {
                return try await client.chat(body, idempotencyKey: attemptID, token: token, timeout: timeout)
            } catch CloudClientError.network where retries > 0 {
                retries -= 1
                try await Task.sleep(nanoseconds: 300_000_000)
            } catch {
                throw CloudErrorMapping.dictationError(error)
            }
        }
    }
}

extension RequestTrace {
    func recordCloudRewrite(_ result: HeyTypeResult?, text: String) {
        recordServerRewrite(kind: result?.rewriteKind,
                            scalars: result?.spellingRange.map { ($0.start, $0.length) }, in: text)
    }
}
