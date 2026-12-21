import DictationContracts
import Foundation

public struct QwenSpeechProvider: SpeechProvider, CorrectionProvider {
    public let id: ProviderID = .qwen
    private let session: URLSession
    private let endpoint: @MainActor @Sendable () -> QwenEndpoint?

    public init(session: URLSession? = nil, endpoint: @escaping @MainActor @Sendable () -> QwenEndpoint?) {
        self.session = session ?? URLSession(configuration: .ephemeral)
        self.endpoint = endpoint
    }

    public func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
        guard request.audio.hasSpeech, !request.audio.wav.isEmpty else { throw DictationError.emptyAudio }
        guard (0...SpeechAudio.maximumDuration).contains(request.audio.duration),
              request.audio.wav.count <= SpeechAudio.maximumSamples * 2 + 44 else { throw DictationError.invalidRequest }
        // A URL change during recording must never pair the old recording with a new region.
        guard let destination = request.qwenEndpoint, destination == (await endpoint()) else {
            throw DictationError.invalidRequest
        }
        let route = request.route(for: id)
        let terms = route.terms(request.vocabulary)
        let asr = request.mode == .verbatim
        let wav = asr && !destination.isUS ? request.audio.wav : try InlineAudio.wav(request.audio.wav)
        let uri = "data:audio/wav;base64," + wav.base64EncodedString()
        if asr {
            let qwen3 = destination.isUS || route.modelID.lowercased().hasPrefix("qwen3-asr")
            let payload = asrPayload(model: route.modelID, uri: uri, terms: terms, hint: request.languageHint, us: destination.isUS, qwen3: qwen3)
            let data = try await post(payload, to: destination, key: apiKey, asr: true, trace: request.trace)
            return try transcript(data, qwen3: qwen3)
        }

        let prompt: String
        let reference: [String: Any]
        let contract = try DictationPrompt(request, terms: terms, provider: id)
        if request.mode == .dictate {
            prompt = contract.text
            reference = [:]
        } else {
            (prompt, reference) = try AudioTaskPrompt.make(request, vocabulary: terms)
        }
        let content: [[String: Any]] = [
            ["type": "text", "text": prompt],
            ["type": "input_audio", "input_audio": ["data": uri, "format": "wav"]]
        ]
        let body: [String: Any] = [
            "model": route.modelID, "reasoning_effort": route.thinkingLevel ?? "none",
            "messages": [["role": "user", "content": content]], "stream": true
        ]
        let data = try await post(body, to: destination, key: apiKey, trace: request.trace)
        let text = try contract.finalText(from: String(decoding: data, as: UTF8.self))
        guard !AudioTaskPrompt.echoesContext(text, context: reference) else { throw DictationError.invalidResponse }
        return text
    }

    private func asrPayload(model: String, uri: String, terms: [String], hint: String?, us: Bool, qwen3: Bool) -> [String: Any] {
        var messages = [[String: Any]]()
        var parameters: [String: Any]
        let language = asrLanguage(hint, us: us)
        if qwen3 {
            // Qwen3-ASR accepts contextual text (bounded below DashScope's 10,000-token limit) instead of weighted terms.
            if !terms.isEmpty {
                var bounded = [String]()
                var bytes = 0
                for term in terms.reversed() {
                    let cost = term.utf8.count + (bounded.isEmpty ? 0 : 2)
                    if bytes + cost > 8_000 { break }
                    bytes += cost
                    bounded.append(term)
                }
                if !bounded.isEmpty {
                    messages.append(["role": "system", "content": [["text": bounded.reversed().joined(separator: ", ")]]])
                }
            }
            messages.append(["role": "user", "content": [["audio": uri]]])
            var options: [String: Any] = ["enable_itn": false]
            options["language"] = language
            parameters = ["asr_options": options]
        } else {
            let content: [[String: Any]] = [["type": "input_audio", "input_audio": ["data": uri]]]
            messages.append(["role": "user", "content": content])
            parameters = ["format": "wav", "sample_rate": String(SpeechAudio.sampleRate), "keep_dialect": true]
            if let language { parameters["language_hints"] = [language] }
            if !terms.isEmpty { parameters["vocabulary"] = Dictionary(uniqueKeysWithValues: terms.map { ($0, 4) }) }
        }
        return ["model": model, "input": ["messages": messages], "parameters": parameters]
    }

    private func asrLanguage(_ hint: String?, us: Bool) -> String? {
        guard var code = DictationPrompt.languageTag(hint)?.split(separator: "-").first?.lowercased()
        else { return nil }
        if ["cmn", "zho"].contains(code) || (code == "yue" && !us) { code = "zh" }
        if code == "fil" && !us { code = "tl" }
        let supported = us
            ? "zh yue en ja de ko ru fr pt ar it es hi id th tr uk vi cs da fil fi is ms no pl sv"
            : "zh en ja ko vi th id ms tl hi ar fr de es pt ru it nl sv da fi no el pl cs hu ro bg hr sk tr fa mr ml ne ky az ka hy sl sq et lv lt ca eu gl or dv as kmr tig fy ba be tt ia mhr tok"
        return supported.split(separator: " ").contains(Substring(code)) ? code : nil
    }

    private func transcript(_ data: Data, qwen3: Bool) throws -> String {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = body["output"] as? [String: Any] else { throw DictationError.invalidResponse }
        let result: String
        if qwen3 {
            guard let choice = (output["choices"] as? [[String: Any]])?.first,
                  choice["finish_reason"] as? String == "stop",
                  let message = choice["message"] as? [String: Any],
                  let parts = message["content"] as? [[String: Any]],
                  parts.isEmpty || parts.contains(where: { $0["text"] is String }) else { throw DictationError.invalidResponse }
            result = parts.compactMap { $0["text"] as? String }.joined()
        } else {
            // sentence.text may contain only the last sentence.
            guard let text = output["text"] as? String else { throw DictationError.invalidResponse }
            result = text
        }
        let clean = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw DictationError.noTranscript }
        guard clean.count <= 32_000 else { throw DictationError.invalidResponse }
        return clean
    }

    public func identify(_ edit: CorrectionEdit, model: String, apiKey: String,
                         timeoutSeconds: Int = CorrectionSettings.defaultTimeout) async throws -> String? {
        try await identifyTerms(edit, model: model, apiKey: apiKey, timeoutSeconds: timeoutSeconds).first
    }

    public func identifyTerms(_ edit: CorrectionEdit, model: String, apiKey: String,
                              timeoutSeconds: Int = CorrectionSettings.defaultTimeout) async throws -> [String] {
        guard model == CorrectionEngine.qwen.defaultModel, let destination = await endpoint() else { throw DictationError.invalidRequest }
        let body: [String: Any] = [
            "model": model, "enable_thinking": false, "max_tokens": 256,
            "messages": [["role": "system", "content": CorrectionEdit.instruction + CorrectionEdit.qwenSuffix],
                         ["role": "user", "content": try edit.json()]],
            "response_format": ["type": "json_object"]
        ]
        let data = try await post(body, to: destination, key: apiKey, correctionTimeout: timeoutSeconds)
        return try edit.validatedTerms(from: completion(data))
    }

    private func completion(_ data: Data) throws -> String {
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (body["choices"] as? [[String: Any]])?.first,
              choice["finish_reason"] as? String == "stop",
              let message = choice["message"] as? [String: Any], message["refusal"] as? String == nil,
              let text = message["content"] as? String else { throw DictationError.invalidResponse }
        return text
    }

    private func post(_ payload: [String: Any], to destination: QwenEndpoint, key: String, asr: Bool = false,
                      trace: RequestTrace? = nil, correctionTimeout: Int? = nil) async throws -> Data {
        let token = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw DictationError.invalidCredential
        }
        let path = asr ? QwenEndpoint.asrPath : QwenEndpoint.chatPath
        guard let url = URL(string: destination.baseURL + path),
              let model = payload["model"] as? String else { throw DictationError.invalidRequest }
        let body = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        let timeout = TimeInterval(correctionTimeout ?? (body.count > 4_194_304 ? 180 : 45))
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if asr { request.setValue("disable", forHTTPHeaderField: "X-DashScope-SSE") }
        let streaming = payload["stream"] as? Bool == true
        if streaming { request.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        request.httpBody = body
        try Task.checkCancellation()
        trace?.record(model)
        let response: URLResponse
        let data: Data
        do {
            if streaming {
                let started = ProcessInfo.processInfo.systemUptime
                let (bytes, reply) = try await session.bytes(for: request, delegate: RefuseRedirects())
                defer { if bytes.task.state == .running { bytes.task.cancel() } }
                guard let http = reply as? HTTPURLResponse else { throw DictationError.invalidResponse }
                if (200..<300).contains(http.statusCode) {
                    return try await OmniStream.read(bytes, started: started)
                }
                // Preserve the existing status/quota mapping without buffering an unbounded error.
                var errorBody = Data()
                for try await byte in bytes {
                    if errorBody.count == 65_536 { break }
                    errorBody.append(byte)
                }
                data = errorBody
                response = reply
            } else {
                (data, response) = try await session.data(for: request, delegate: RefuseRedirects())
            }
        } catch let error as DictationError {
            throw error
        } catch {
            try Task.checkCancellation()
            let network = error as? URLError
            if network?.code == .cancelled { throw CancellationError() }
            if correctionTimeout != nil, let network { throw CorrectionRequestFailure.transport(network.errorCode) }
            throw network?.code == .timedOut ? DictationError.requestTimedOut : DictationError.networkUnavailable
        }
        guard let http = response as? HTTPURLResponse else { throw DictationError.invalidResponse }
        if (200..<300).contains(http.statusCode) { return data }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let code = json?["code"] as? String ?? (json?["error"] as? [String: Any])?["code"] as? String
        let failure: DictationError
        switch (http.statusCode, code) {
        case (401, _), (_, "InvalidApiKey"), (_, "invalid_api_key"): failure = .invalidCredential
        case (402, _), (_, "Arrearage"), (_, "AllocationQuota.FreeTierOnly"), (_, "insufficient_quota"): failure = .quotaExceeded
        case (429, _): failure = .rateLimited
        case (408, _), (504, _): failure = .requestTimedOut
        case (400, _), (413, _), (422, _): failure = .invalidRequest
        default: failure = .providerUnavailable(status: http.statusCode)
        }
        if correctionTimeout != nil {
            throw CorrectionRequestFailure.http(http.statusCode, failure, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        throw failure
    }
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
