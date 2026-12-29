import DictationContracts
import Foundation

// Copied unchanged between the Mac and iOS repositories. No networking of its own: the app passes in
// `URLSessionRealtimeSocket.connector()` and `URLSessionHTTPTransport.make()`.

public struct GoogleRealtimeProvider: RealtimeSpeechProvider, TextTaskProvider, TextCompletionClient {
    private static let socketPath = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    private let connector: RealtimeConnector
    private let transport: HTTPTransport
    private let timeouts: RealtimeTimeouts
    private let gate: NetworkGate

    public init(connector: @escaping RealtimeConnector, transport: @escaping HTTPTransport,
                timeouts: RealtimeTimeouts = RealtimeTimeouts(), gate: NetworkGate = .shared) {
        self.connector = connector
        self.transport = transport
        self.timeouts = timeouts
        self.gate = gate
    }

    public func supports(_ request: RealtimeRequest) -> Bool { request.request.mode != .rewrite }

    public func open(_ request: RealtimeRequest, credential: String) async throws -> any RealtimeSpeechSession {
        let models = request.request.options.models
        guard supports(request), let url = models.socketEndpoint(.google, Self.socketPath) else {
            throw RealtimeFailure.batch("unsupported")
        }
        let key = try ProviderCredential.header(credential)
        let codec = GeminiLiveCodec(model: models.streamModel(.google), family: models.streamFamily(.google), request: request.request)
        let connector = connector
        let connection = RealtimeConnection(codec: codec, step: TextTaskRunner(client: self).secondStep(for: request, provider: .google, credential: key),
                                            trace: request.request.trace, timeouts: timeouts, gate: gate) {
            try await connector(RealtimeEndpoint(url: url, headers: ["x-goog-api-key": key]))
        }
        await connection.start()
        return connection
    }

    // MARK: Text

    public func run(_ task: TextTaskRequest, credential: String, onText: @escaping @Sendable (String) -> Void) async throws -> String {
        try await TextTaskRunner(client: self).run(task, credential: credential, onText: onText)
    }

    public func complete(_ prompt: TextPrompt, credential: String, onDelta: (@Sendable (String) -> Void)?) async throws -> String {
        // "low" takes 2 to 14 seconds for this step, "minimal" about 0.3. A model without "minimal"
        // rejects the request at once, so one more try costs little.
        do {
            return try await interact(prompt, thinking: "minimal", credential: credential)
        } catch DictationError.invalidRequest {
            return try await interact(prompt, thinking: "low", credential: credential)
        }
    }

    private func interact(_ prompt: TextPrompt, thinking: String, credential: String) async throws -> String {
        guard let url = prompt.models.endpoint(.google, "/v1beta/interactions") else { throw DictationError.invalidRequest }
        let schema: [String: Any] = ["type": "object", "properties": ["final_text": ["type": "string"]],
                                     "required": ["final_text"], "additionalProperties": false]
        let body: [String: Any] = [
            "model": prompt.model, "store": false, "system_instruction": prompt.system, "input": prompt.user,
            "generation_config": ["thinking_level": thinking],
            "response_format": ["type": "text", "mime_type": "application/json", "schema": schema],
        ]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        let reply = try await transport(HTTPCall(url: url, headers: ["x-goog-api-key": try ProviderCredential.header(credential),
                                                                     "Content-Type": "application/json", "Api-Revision": "2026-05-20"],
                                                 body: data, timeout: 45), nil)
        let object = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
        guard (200..<300).contains(reply.status) else { throw Self.failure(reply.status, object) }
        guard let object, object["status"] as? String == "completed", object["error"] == nil || object["error"] is NSNull,
              let steps = object["steps"] as? [[String: Any]] else { throw DictationError.invalidResponse }
        return steps.filter { $0["type"] as? String == "model_output" }
            .flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .compactMap { $0["text"] as? String }.joined()
    }

    private static func failure(_ status: Int, _ object: [String: Any]?) -> DictationError {
        let details = (object?["error"] as? [String: Any])?["details"] as? [[String: Any]] ?? []
        let reasons = Set(details.compactMap { $0["reason"] as? String })
        if status == 401 || !reasons.isDisjoint(with: ["API_KEY_INVALID", "API_KEY_EXPIRED"]) { return .invalidCredential }
        if status == 402 || !reasons.isDisjoint(with: ["BILLING_DISABLED", "BILLING_NOT_ACTIVE"]) { return .quotaExceeded }
        if status == 429 { return .rateLimited }
        return [400, 413, 422].contains(status) ? .invalidRequest : .providerUnavailable(status: status)
    }
}

/// `BidiGenerateContent`. Transcription models, and general live models used for their input transcription.
struct GeminiLiveCodec: RealtimeCodec {
    let models: [String]
    /// `turnComplete` is not guaranteed. 0.8 s cut off the last characters in one of five test runs.
    let drainWindow: TimeInterval? = 1.2
    private let model: String
    private let family: ModelFamily
    private let hint: String?
    private let terms: [String]
    private var committed = ""
    private var ended = false

    init(model: String, family: ModelFamily, request: ProviderRequest) {
        self.model = model
        self.family = family
        models = [model]
        hint = SpokenDialect.upstreamHint(request.languageHint)
        terms = Array(request.vocabulary.compactMap(DictionaryVocabulary.term).suffix(DictionaryVocabulary.transcribeLimit))
    }

    func opening() -> [RealtimeFrame] {
        var setup: [String: Any] = ["model": "models/" + model, "generationConfig": ["responseModalities": ["TEXT"]]]
        if family == .geminiTranscribeLive {
            // VERBATIM results are appended segment by segment. SMART repeats the whole text each time.
            var transcription: [String: Any] = ["mode": "VERBATIM", "languageCodes": hint.map { [$0] } ?? []]
            if !terms.isEmpty { transcription["customVocabulary"] = terms }
            setup["inputAudioTranscription"] = transcription
        } else {
            setup["inputAudioTranscription"] = [String: Any]()
        }
        return [.json(["setup": setup])]
    }

    func audio(_ pcm16k: Data) -> [RealtimeFrame] {
        [.json(["realtimeInput": ["audio": ["mimeType": "audio/pcm;rate=16000", "data": pcm16k.base64EncodedString()]]])]
    }

    mutating func endOfAudio() -> [RealtimeFrame] {
        ended = true
        return [.json(["realtimeInput": ["audioStreamEnd": true]])]
    }

    mutating func receive(_ frame: RealtimeFrame) -> [RealtimeEvent] {
        guard let message = frame.object else { return [] }
        if message["setupComplete"] != nil { return [.ready] }
        if message["goAway"] != nil, !ended { return [.failure(.batch("go_away"))] }
        guard let content = message["serverContent"] as? [String: Any] else { return [] }
        var events: [RealtimeEvent] = []
        if let text = (content["inputTranscription"] as? [String: Any])?["text"] as? String, !text.isEmpty {
            committed += text
            events.append(.update(StreamingTranscript(committed: committed)))
        } else if let text = (content["interimInputTranscription"] as? [String: Any])?["text"] as? String, !text.isEmpty {
            events.append(.update(StreamingTranscript(committed: committed, tail: text)))
        }
        if ended, content["turnComplete"] as? Bool == true { events.append(.transcriptComplete) }
        return events
    }
}
