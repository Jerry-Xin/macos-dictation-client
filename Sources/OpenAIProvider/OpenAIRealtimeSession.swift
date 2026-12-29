import DictationContracts
import Foundation

// Copied unchanged between the Mac and iOS repositories. No networking of its own: the app passes in
// `URLSessionRealtimeSocket.connector()` and `URLSessionHTTPTransport.make()`.

public struct OpenAIRealtimeProvider: RealtimeSpeechProvider, TextTaskProvider, TextCompletionClient {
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
        let model = models.streamModel(.openAI), family = models.streamFamily(.openAI)
        // The transcription endpoint takes the model in the session message, not in the address.
        let path = "/v1/realtime?" + (family == .openAITranscription ? "intent=transcription" : "model=" + model)
        guard supports(request), let url = models.socketEndpoint(.openAI, path) else { throw RealtimeFailure.batch("unsupported") }
        let key = try ProviderCredential.header(credential)
        let connector = connector
        let connection = RealtimeConnection(codec: OpenAIRealtimeCodec(model: model, family: family, request: request.request),
                                            step: TextTaskRunner(client: self).secondStep(for: request, provider: .openAI, credential: key),
                                            trace: request.request.trace, timeouts: timeouts, gate: gate) {
            try await connector(RealtimeEndpoint(url: url, headers: ["Authorization": "Bearer " + key]))
        }
        await connection.start()
        return connection
    }

    // MARK: Text

    public func run(_ task: TextTaskRequest, credential: String, onText: @escaping @Sendable (String) -> Void) async throws -> String {
        try await TextTaskRunner(client: self).run(task, credential: credential, onText: onText)
    }

    public func complete(_ prompt: TextPrompt, credential: String, onDelta: (@Sendable (String) -> Void)?) async throws -> String {
        guard let url = prompt.models.endpoint(.openAI, "/v1/chat/completions") else { throw DictationError.invalidRequest }
        var body: [String: Any] = ["model": prompt.model, "store": false, "messages": ChatCompletionsAPI.messages(prompt),
                                   "response_format": ["type": "json_object"]]
        if prompt.model.hasPrefix("gpt-6") || prompt.model.hasPrefix("gpt-5.4") { body["reasoning_effort"] = "none" }
        return try await ChatCompletionsAPI.complete(body, url: url, key: try ProviderCredential.header(credential), timeout: 45,
                                                     transport: transport, onDelta: onDelta) { status, data in
            let error = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any]
            switch (status, error?["code"] as? String) {
            case (_, "invalid_api_key"), (401, _): return .invalidCredential
            case (_, "insufficient_quota"), (_, "credit_balance_exhausted"), (_, "billing_hard_limit_reached"), (402, _): return .quotaExceeded
            case (429, _): return .rateLimited
            case (400, _), (413, _), (422, _): return .invalidRequest
            default: return .providerUnavailable(status: status)
            }
        }
    }
}

/// `/v1/realtime`. Accepts 24 kHz audio only and does not split sentences itself, so each pause ends a segment.
struct OpenAIRealtimeCodec: RealtimeCodec {
    let models: [String]
    private let model: String
    private let family: ModelFamily
    private let hint: String?
    private let terms: [String]
    private var upsampler = PCMUpsampler24k()
    private var pauses = PauseDetector()
    private var segments = RealtimeSegments()
    private var bufferedBytes = 0
    private var pending = 0
    private var ended = false
    var isTranscriptComplete: Bool { ended && pending == 0 }

    init(model: String, family: ModelFamily, request: ProviderRequest) {
        self.model = model
        self.family = family
        models = [model]
        let code = SpokenDialect.upstreamHint(request.languageHint)?.split(separator: "-").first?.lowercased()
        hint = ["cmn", "zho"].contains(code) ? "zh" : code
        let keywordLimit = hint == nil ? 998 : 997
        terms = Array(request.vocabulary.compactMap(DictionaryVocabulary.term)
            .filter { !$0.contains(where: { "<>".contains($0) }) }.suffix(keywordLimit))
    }

    private var transcribes: Bool { family == .openAITranscription }

    func opening() -> [RealtimeFrame] {
        var input: [String: Any] = ["format": ["type": "audio/pcm", "rate": 24_000], "noise_reduction": ["type": "near_field"]]
        input["turn_detection"] = NSNull()
        var session: [String: Any]
        if transcribes {
            var transcription: [String: Any] = ["model": model]
            if let hint { transcription["languages"] = [hint] }
            if !terms.isEmpty { transcription["keywords"] = terms }
            input["transcription"] = transcription
            session = ["type": "transcription"]
        } else {
            session = ["type": "realtime", "output_modalities": ["text"], "instructions": RealtimeSegments.transcriberInstruction]
        }
        session["audio"] = ["input": input]
        return [.json(["type": "session.update", "session": session])]
    }

    mutating func audio(_ pcm16k: Data) -> [RealtimeFrame] {
        let samples = RealtimeAudio.samples(pcm16k)
        bufferedBytes += pcm16k.count
        var frames: [RealtimeFrame] = [.json(["type": "input_audio_buffer.append",
                                              "audio": RealtimeAudio.data(upsampler.convert(samples)).base64EncodedString()])]
        if pauses.isPause(after: samples) { frames += commit() }
        return frames
    }

    private mutating func commit() -> [RealtimeFrame] {
        // Less than 100 ms is rejected by the service.
        guard bufferedBytes >= RealtimeAudio.frameBytes else { return [] }
        bufferedBytes = 0
        pending += 1
        let commit = RealtimeFrame.json(["type": "input_audio_buffer.commit"])
        return transcribes ? [commit] : [commit, .json(["type": "response.create"])]
    }

    mutating func endOfAudio() -> [RealtimeFrame] {
        // A few samples after the last pause are padded with silence instead of being lost.
        var frames: [RealtimeFrame] = []
        if bufferedBytes > 0, bufferedBytes < RealtimeAudio.frameBytes {
            frames += audio(Data(count: RealtimeAudio.frameBytes - bufferedBytes))
        }
        ended = true
        return frames + commit()
    }

    mutating func receive(_ frame: RealtimeFrame) -> [RealtimeEvent] {
        guard let message = frame.object, let type = message["type"] as? String else { return [] }
        let item = message["item_id"] as? String ?? "last"
        let response = message["response_id"] as? String ?? "last"
        switch type {
        case "session.updated": return [.ready]
        case "error":
            let code = (message["error"] as? [String: Any])?["code"] as? String ?? "error"
            return [.failure(code == "invalid_api_key" ? .fatal(.invalidCredential) : .batch(code))]
        case "input_audio_buffer.committed":
            if transcribes { segments.begin(item) }
            return []
        case "conversation.item.input_audio_transcription.delta" where transcribes:
            segments.append(item, message["delta"] as? String ?? "")
            return [.update(segments.transcript)]
        case "conversation.item.input_audio_transcription.completed" where transcribes:
            return finished(item, message["transcript"] as? String)
        case "conversation.item.input_audio_transcription.failed" where transcribes:
            return [.failure(.batch("transcription_failed"))]
        case "response.output_text.delta" where !transcribes, "response.text.delta" where !transcribes:
            segments.append(response, message["delta"] as? String ?? "")
            return [.update(segments.transcript)]
        case "response.output_text.done" where !transcribes, "response.text.done" where !transcribes:
            return finished(response, message["text"] as? String)
        default: return []
        }
    }

    private mutating func finished(_ id: String, _ text: String?) -> [RealtimeEvent] {
        segments.complete(id, text)
        pending = max(0, pending - 1)
        return [.update(segments.transcript)]
    }
}
