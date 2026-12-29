import DictationContracts
import Foundation

// Copied unchanged between the Mac and iOS repositories. No networking of its own: the app passes in
// `URLSessionRealtimeSocket.connector()` and `URLSessionHTTPTransport.make()`.

public struct QwenRealtimeProvider: RealtimeSpeechProvider, TextTaskProvider, TextCompletionClient {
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

    /// Realtime models are confirmed for the Beijing and Singapore workspaces only.
    public func supports(_ request: RealtimeRequest) -> Bool {
        guard let endpoint = request.request.qwenEndpoint else { return false }
        return !endpoint.isUS && request.request.mode != .rewrite
    }

    public func open(_ request: RealtimeRequest, credential: String) async throws -> any RealtimeSpeechSession {
        guard supports(request), let endpoint = request.request.qwenEndpoint else { throw RealtimeFailure.batch("unsupported") }
        let key = try ProviderCredential.header(credential)
        let models = request.request.options.models
        let model = models.streamModel(.qwen)
        let step = TextTaskRunner(client: self).secondStep(for: request, provider: .qwen, credential: key)
        let base = "wss" + endpoint.baseURL.dropFirst("https".count)
        let headers = ["Authorization": "Bearer " + key]
        let trace = request.request.trace, connector = connector
        if models.streamFamily(.qwen) == .qwenRealtime {
            guard let url = URL(string: base + "/api-ws/v1/realtime?model=" + model) else { throw RealtimeFailure.batch("url") }
            let connection = RealtimeConnection(codec: QwenRealtimeCodec(model: model, request: request.request), step: step, trace: trace,
                                                timeouts: timeouts, gate: gate) {
                try await connector(RealtimeEndpoint(url: url, headers: headers))
            }
            await connection.start()
            return connection
        }
        guard let url = URL(string: base + "/api-ws/v1/inference") else { throw RealtimeFailure.batch("url") }
        let connection = RealtimeConnection(codec: DashScopeASRCodec(model: model, request: request.request), step: step, trace: trace,
                                            timeouts: timeouts, gate: gate) {
            try await connector(RealtimeEndpoint(url: url, headers: headers))
        }
        await connection.start()
        return connection
    }

    // MARK: Text

    public func run(_ task: TextTaskRequest, credential: String, onText: @escaping @Sendable (String) -> Void) async throws -> String {
        try await TextTaskRunner(client: self).run(task, credential: credential, onText: onText)
    }

    public func complete(_ prompt: TextPrompt, credential: String, onDelta: (@Sendable (String) -> Void)?) async throws -> String {
        guard let endpoint = prompt.qwenEndpoint, let url = URL(string: endpoint.baseURL + QwenEndpoint.chatPath) else {
            throw DictationError.invalidRequest
        }
        let body: [String: Any] = ["model": prompt.model, "enable_thinking": false, "messages": ChatCompletionsAPI.messages(prompt),
                                   "response_format": ["type": "json_object"]]
        return try await ChatCompletionsAPI.complete(body, url: url, key: try ProviderCredential.header(credential), timeout: 45,
                                                     transport: transport, onDelta: onDelta) { status, data in
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let code = json?["code"] as? String ?? (json?["error"] as? [String: Any])?["code"] as? String
            switch (status, code) {
            case (401, _), (_, "InvalidApiKey"), (_, "invalid_api_key"): return .invalidCredential
            case (402, _), (_, "Arrearage"), (_, "AllocationQuota.FreeTierOnly"), (_, "insufficient_quota"): return .quotaExceeded
            case (429, _): return .rateLimited
            case (408, _), (504, _): return .requestTimedOut
            case (400, _), (413, _), (422, _): return .invalidRequest
            default: return .providerUnavailable(status: status)
            }
        }
    }
}

/// `/api-ws/v1/inference`: run-task, binary PCM, finish-task.
struct DashScopeASRCodec: RealtimeCodec {
    let models: [String]
    private let taskID = UUID().uuidString.lowercased()
    private let model: String
    private let hint: String?
    private let terms: [String]
    private let keepsDialect: Bool
    /// Finished sentences by ID. A late or repeated event replaces its own sentence only.
    private var sentences: [(id: Int, text: String)] = []

    init(model: String, request: ProviderRequest) {
        self.model = model
        models = [model]
        hint = SpokenDialect.upstreamHint(request.languageHint)?.split(separator: "-").first.map { $0.lowercased() }
        keepsDialect = request.options.dialectOutput == .preserve
        var seen = Set<String>()
        terms = request.vocabulary.reversed().compactMap(DictionaryVocabulary.term)
            .filter { SpeechRoute.isValidQwenHotword($0) && seen.insert($0).inserted }
            .prefix(DictionaryVocabulary.qwenHotwordLimit).reversed()
    }

    private func command(_ action: String, _ payload: [String: Any]) -> [RealtimeFrame] {
        [.json(["header": ["action": action, "task_id": taskID, "streaming": "duplex"], "payload": payload])]
    }

    func opening() -> [RealtimeFrame] {
        var parameters: [String: Any] = ["format": "pcm", "sample_rate": SpeechAudio.sampleRate, "heartbeat": true]
        switch hint {
        case "cmn", "zho", "yue", "zh": parameters["language_hints"] = ["zh"]
        case .some(let code) where code.count == 2: parameters["language_hints"] = [code]
        default: break
        }
        if !terms.isEmpty { parameters["vocabulary"] = Dictionary(uniqueKeysWithValues: terms.map { ($0, 4) }) }
        // Without this switch the message model returns no intermediate text.
        if model.hasSuffix("-message") { parameters["intermediate_result_enabled"] = true }
        if keepsDialect, model.hasPrefix("qwen-audio-3.1") { parameters["keep_dialect"] = true }
        return command("run-task", ["task_group": "audio", "task": "asr", "function": "recognition", "model": model,
                                    "parameters": parameters, "input": [String: Any]()])
    }

    func audio(_ pcm16k: Data) -> [RealtimeFrame] { [.binary(pcm16k)] }
    func endOfAudio() -> [RealtimeFrame] { command("finish-task", ["input": [String: Any]()]) }

    mutating func receive(_ frame: RealtimeFrame) -> [RealtimeEvent] {
        guard case .text = frame, let message = frame.object, let header = message["header"] as? [String: Any] else { return [] }
        switch header["event"] as? String {
        case "task-started": return [.ready]
        case "task-finished": return [.transcriptComplete]
        case "task-failed":
            let code = header["error_code"] as? String ?? "task_failed"
            return [.failure(code == "InvalidApiKey" ? .fatal(.invalidCredential) : .batch(code))]
        case "result-generated":
            guard let output = (message["payload"] as? [String: Any])?["output"] as? [String: Any],
                  let sentence = output["sentence"] as? [String: Any], sentence["heartbeat"] as? Bool != true else { return [] }
            let text = sentence["text"] as? String ?? ""
            var tail = text
            if sentence["sentence_end"] as? Bool == true {
                let id = sentence["sentence_id"] as? Int ?? (sentences.last?.id ?? 0) + 1
                if !sentences.contains(where: { $0.id == id }) { sentences.append((id, text)) }
                tail = ""
            }
            return [.update(StreamingTranscript(committed: sentences.map(\.text).joined(), tail: tail))]
        default: return []
        }
    }
}

/// `/api-ws/v1/realtime`: general realtime models used as transcribers. Each pause ends one segment.
struct QwenRealtimeCodec: RealtimeCodec {
    let models: [String]
    private let model: String
    private let isASR: Bool
    private let hint: String?
    private var segments = RealtimeSegments()
    private var pauses = PauseDetector()
    private var hasAudio = false
    private var ended = false
    var isTranscriptComplete: Bool { ended && pending == 0 }
    private var pending = 0

    init(model: String, request: ProviderRequest) {
        self.model = model
        models = [model]
        isASR = ModelCatalog.isTranscriptionModel(model)
        hint = SpokenDialect.upstreamHint(request.languageHint)?.split(separator: "-").first.map { $0.lowercased() }
    }

    func opening() -> [RealtimeFrame] {
        var session: [String: Any] = ["modalities": ["text"], "input_audio_format": "pcm", "sample_rate": SpeechAudio.sampleRate]
        session["turn_detection"] = NSNull()
        if isASR {
            if let hint { session["input_audio_transcription"] = ["language": ["cmn", "zho", "yue"].contains(hint) ? "zh" : hint] }
        } else {
            session["instructions"] = RealtimeSegments.transcriberInstruction
        }
        return [.json(["type": "session.update", "session": session])]
    }

    mutating func audio(_ pcm16k: Data) -> [RealtimeFrame] {
        hasAudio = true
        var frames: [RealtimeFrame] = [.json(["type": "input_audio_buffer.append", "audio": pcm16k.base64EncodedString()])]
        if pauses.isPause(after: RealtimeAudio.samples(pcm16k)) { frames += commit() }
        return frames
    }

    private mutating func commit() -> [RealtimeFrame] {
        guard hasAudio else { return [] }
        hasAudio = false
        pending += 1
        let commit = RealtimeFrame.json(["type": "input_audio_buffer.commit"])
        return isASR ? [commit] : [commit, .json(["type": "response.create"])]
    }

    mutating func endOfAudio() -> [RealtimeFrame] {
        ended = true
        return commit() + (isASR ? [.json(["type": "session.finish"])] : [])
    }

    mutating func receive(_ frame: RealtimeFrame) -> [RealtimeEvent] {
        guard let message = frame.object, let type = message["type"] as? String else { return [] }
        let id = (isASR ? message["item_id"] : message["response_id"]) as? String ?? "last"
        switch type {
        case "session.updated": return [.ready]
        case "session.finished": return [.transcriptComplete]
        case "error":
            let code = (message["error"] as? [String: Any])?["code"] as? String ?? "error"
            return [.failure(.batch(code))]
        case "input_audio_buffer.committed":
            if isASR, let item = message["item_id"] as? String { segments.begin(item) }
            return []
        case "conversation.item.input_audio_transcription.text" where isASR:
            // `text` is stable, `stash` may still change. Both cover the whole segment.
            segments.replace(id, (message["text"] as? String ?? "") + (message["stash"] as? String ?? ""))
            return [.update(segments.transcript)]
        case "conversation.item.input_audio_transcription.completed" where isASR:
            return finished(id, message["transcript"] as? String)
        case "response.text.delta" where !isASR:
            segments.append(id, message["delta"] as? String ?? "")
            return [.update(segments.transcript)]
        case "response.text.done" where !isASR:
            return finished(id, message["text"] as? String)
        case "conversation.item.input_audio_transcription.failed" where isASR, "response.failed":
            return [.failure(.batch("segment_failed"))]
        default: return []
        }
    }

    private mutating func finished(_ id: String, _ text: String?) -> [RealtimeEvent] {
        segments.complete(id, text)
        pending = max(0, pending - 1)
        return [.update(segments.transcript)]
    }
}
