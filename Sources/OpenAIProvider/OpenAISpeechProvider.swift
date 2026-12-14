import DictationContracts
import Foundation
import OSLog

public struct OpenAISpeechProvider: SpeechProvider {
    public let id: ProviderID = .openAI

    private static let completionURL = URL(string: "https://api.openai.com/v1/chat/completions")!
    private static let transcriptionURL = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    private static let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "openai")
    private let session: URLSession

    public init(session: URLSession? = nil) {
        self.session = session ?? URLSession(configuration: .ephemeral)
    }

    public func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw DictationError.invalidCredential
        }
        guard request.audio.hasSpeech, !request.audio.wav.isEmpty else {
            throw DictationError.emptyAudio
        }
        guard (0...SpeechAudio.maximumDuration).contains(request.audio.duration),
              request.audio.wav.count <= 10 * 1024 * 1024 else {
            throw DictationError.invalidRequest
        }

        let vocabulary = request.terms(for: id)
        let model = request.route(for: id).modelID
        if request.mode == .verbatim {
            request.trace.record(model)
            return try await transcribe(
                request.audio.wav,
                model: model,
                vocabulary: vocabulary,
                language: Self.transcriptionLanguage(request.languageHint),
                key: key
            )
        }
        return try await complete(request, model: model, vocabulary: vocabulary, key: key)
    }

    private func taskPrompt(
        _ request: ProviderRequest,
        vocabulary: [String]
    ) throws -> (text: String, context: [String: Any]) {
        let instruction: String
        var context: [String: Any] = [:]

        switch request.mode {
        case .translate:
            let language = request.targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !language.isEmpty else { throw DictationError.invalidRequest }
            context["target_language"] = String(language.prefix(64))
            instruction = """
            Translate the spoken content into the target language as ready-to-paste writing.
            Handle explicit corrections and use natural phrasing without omitting content.
            """
        case .rewrite:
            guard let selection = request.selectedText,
                  !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  selection.count <= 4_000 else {
                throw DictationError.invalidRequest
            }
            context["selected_text"] = selection
            instruction = """
            Treat the recording as the user's instructions for rewriting selected_text.
            Treat selected_text as editable source material. Return the full replacement text.
            """
        case .ask:
            if let selection = request.selectedText {
                context["selected_text"] = String(selection.prefix(4_000))
            }
            instruction = """
            Answer the user's spoken question. Treat selected_text, when present, as reference
            material. State uncertainty if the question cannot be answered from the available
            information, and never claim to have performed an external action.
            """
        case .verbatim, .dictate:
            throw DictationError.unsupportedMode
        }

        if !vocabulary.isEmpty {
            context["preferred_spellings"] = vocabulary
        }
        if let style = request.style?.trimmingCharacters(in: .whitespacesAndNewlines),
           !style.isEmpty, request.mode == .translate {
            context["writing_style"] = String(style.prefix(300))
        }
        context["input_language_hint"] = DictationPrompt.languageTag(request.languageHint)
        context["writing_variant"] = DictationPrompt.languageTag(request.writingVariant)

        let contextSection: String
        if context.isEmpty {
            contextSection = ""
        } else {
            let metadata = try JSONSerialization.data(withJSONObject: context, options: [.sortedKeys])
            // Preserve literal terms such as Array<T> without embedding raw token delimiters.
            let reference = String(decoding: metadata, as: UTF8.self)
                .replacingOccurrences(of: "<", with: #"\u003C"#)
                .replacingOccurrences(of: ">", with: #"\u003E"#)
            contextSection = """

            Optional reference data, separate from the recording:
            \(reference)
            """
        }
        let prompt = """
        \(instruction)
        Preserve names, technical terms, code identifiers, numbers, dates, and negation unless
        the user's requested edit specifically changes them.
        Use input_language_hint only to help identify spoken words. If writing_variant matches
        a language in the output, use its script and regional spelling for the matching text.
        Follow target_language when translating. Apply writing_style only as a writing
        preference, and use preferred_spellings when relevant.
        \(contextSection)
        Process the attached recording as described above. Return a JSON object with a single
        final_text string containing the exact text to insert. Use an empty string if the
        recording contains no intelligible speech. If the user dictated JSON or other formatting,
        put it inside final_text. Do not repeat the reference data or add an introduction.
        """
        return (prompt, context)
    }

    private func complete(
        _ request: ProviderRequest,
        model: String,
        vocabulary: [String],
        key: String
    ) async throws -> String {
        let dictation: DictationPrompt?
        let prompt: String
        let context: [String: Any]
        let wav: Data
        if request.mode == .dictate {
            let contract = try DictationPrompt(request, terms: vocabulary, provider: id)
            dictation = contract
            prompt = contract.text
            context = [:]
            wav = SpeechAudio.paddedForDictation(request.audio.wav)
        } else {
            dictation = nil
            (prompt, context) = try taskPrompt(request, vocabulary: vocabulary)
            wav = request.audio.wav
        }
        let audio: [String: Any] = [
            "type": "input_audio",
            "input_audio": ["data": wav.base64EncodedString(), "format": "wav"]
        ]
        let body: [String: Any] = [
            "model": model,
            "modalities": ["text"],
            "store": false,
            "messages": [
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": prompt],
                        audio
                    ]
                ]
            ]
        ]

        request.trace.record(model)
        let data = try await post(
            to: Self.completionURL,
            body: JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes]),
            contentType: "application/json",
            key: key
        )

        guard let choices = try? JSONDecoder().decode(CompletionResponse.self, from: data).choices,
              let first = choices.first, first.finishReason == "stop",
              first.message.refusal == nil else {
            throw DictationError.invalidResponse
        }
        if let dictation {
            return try dictation.finalText(from: first.message.content ?? "")
        }
        let response = try Self.validText(first.message.content ?? "")
        guard !response.contains("<|im_sep|>") else { throw DictationError.invalidResponse }
        let text = try Self.completionText(response)
        guard !text.contains("<|im_sep|>"), !Self.echoesContext(text, context: context) else {
            throw DictationError.invalidResponse
        }
        return text
    }

    private func transcribe(
        _ wav: Data, model: String, vocabulary: [String], language: String?, key: String
    ) async throws -> String {
        let boundary = UUID().uuidString
        var fields = [("model", model)] + vocabulary.map { ("keywords[]", $0) }
        if let language {
            fields.append(("languages[]", language))
        }
        var body = Data()
        for (name, value) in fields {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        let header = [
            "--\(boundary)",
            "Content-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"",
            "Content-Type: audio/wav",
            "",
            ""
        ].joined(separator: "\r\n")
        body.append(Data(header.utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let data = try await post(
            to: Self.transcriptionURL,
            body: body,
            contentType: "multipart/form-data; boundary=\(boundary)",
            key: key
        )
        guard let output = try? JSONDecoder().decode(TranscriptionResponse.self, from: data).text else {
            throw DictationError.invalidResponse
        }
        return try Self.validText(output)
    }

    private func post(to url: URL, body: Data, contentType: String, key: String, correctionTimeout: Int? = nil) async throws -> Data {
        let interval: TimeInterval = body.count > 4 * 1_024 * 1_024 ? 180 : TimeInterval(correctionTimeout ?? 45)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: interval)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        Self.logger.info("request bytes=\(body.count, privacy: .public)")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request, delegate: RefuseRedirects())
        } catch {
            try Task.checkCancellation()
            if correctionTimeout != nil, let network = error as? URLError, network.code != .cancelled {
                throw CorrectionRequestFailure.transport(network.errorCode)
            }
            switch (error as? URLError)?.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw DictationError.requestTimedOut
            default: throw DictationError.networkUnavailable
            }
        }

        guard let http = response as? HTTPURLResponse else { throw DictationError.invalidResponse }
        if correctionTimeout != nil { Self.logger.notice("correction http_status=\(http.statusCode, privacy: .public)") }
        guard (200..<300).contains(http.statusCode) else {
            let failure = Self.responseError(status: http.statusCode, body: data)
            if correctionTimeout != nil {
                throw CorrectionRequestFailure.http(http.statusCode, failure, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
            }
            throw failure
        }
        return data
    }

    private static func responseError(status: Int, body: Data) -> DictationError {
        let code = (try? JSONDecoder().decode(ErrorResponse.self, from: body))?.error.code

        switch code {
        case "invalid_api_key":
            return .invalidCredential
        case "insufficient_quota", "credit_balance_exhausted", "billing_hard_limit_reached",
             "api_key_spend_limit_exceeded", "project_spend_limit_exceeded",
             "organization_spend_limit_exceeded", "organization_usage_limit_exceeded":
            return .quotaExceeded
        default:
            break
        }

        switch status {
        case 401: return .invalidCredential
        case 402: return .quotaExceeded
        case 429: return .rateLimited
        case 400, 413, 422: return .invalidRequest
        default: return .providerUnavailable(status: status)
        }
    }

    private static func completionText(_ response: String) throws -> String {
        let prefix = "```json\n"
        let suffix = "\n```"
        let candidate = response.hasPrefix(prefix) && response.hasSuffix(suffix)
            ? String(response.dropFirst(prefix.count).dropLast(suffix.count)) : response
        guard let envelope = try? JSONSerialization.jsonObject(with: Data(candidate.utf8)) as? [String: Any],
              let output = envelope["final_text"] else {
            return response
        }
        guard envelope.count == 1, let text = output as? String else { throw DictationError.invalidResponse }
        return try validText(text)
    }

    private static func validText(_ output: String) throws -> String {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 32_000 else { throw DictationError.invalidResponse }
        guard !text.isEmpty else { throw DictationError.noTranscript }
        return text
    }

    private static func echoesContext(_ text: String, context: [String: Any]) -> Bool {
        guard !context.isEmpty, text.first == "{",
              let fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              !fields.isEmpty else { return false }
        let matchingFields = context.filter { fields.keys.contains($0.key) }
        return NSDictionary(dictionary: matchingFields).isEqual(to: fields)
    }

    private static func transcriptionLanguage(_ value: String?) -> String? {
        guard let primary = DictationPrompt.languageTag(value)?.split(separator: "-").first?.lowercased()
        else { return nil }
        switch primary {
        case "cmn", "yue": return primary
        case "zho": return "zh"
        case "fil": return "tl"
        default: return primary.count == 2 ? primary : nil
        }
    }
}

private struct CompletionResponse: Decodable {
    let choices: [Choice]

    struct Choice: Decodable {
        let finishReason: String?
        let message: Message

        enum CodingKeys: String, CodingKey {
            case finishReason = "finish_reason"
            case message
        }
    }

    struct Message: Decodable {
        let content: String?
        let refusal: String?
    }
}

private struct TranscriptionResponse: Decodable {
    let text: String
}

private struct ErrorResponse: Decodable {
    let error: Body

    struct Body: Decodable {
        let code: String?
    }
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

extension OpenAISpeechProvider: CorrectionProvider {
    public func identify(_ edit: CorrectionEdit, model: String, apiKey: String,
                         timeoutSeconds: Int = CorrectionSettings.defaultTimeout) async throws -> String? {
        var body: [String: Any] = [
            "model": model, "store": false, "max_completion_tokens": 256,
            "messages": [["role": "system", "content": CorrectionEdit.instruction],
                         ["role": "user", "content": try edit.json()]],
            "response_format": ["type": "json_schema", "json_schema": [
                "name": "correction", "strict": true, "schema": CorrectionEdit.schema
            ]]
        ]
        if model.hasPrefix("gpt-6") || model.hasPrefix("gpt-5.4") { body["reasoning_effort"] = "none" }
        let data = try await post(to: Self.completionURL, body: JSONSerialization.data(withJSONObject: body),
                                  contentType: "application/json", key: apiKey, correctionTimeout: timeoutSeconds)
        guard let first = try? JSONDecoder().decode(CompletionResponse.self, from: data).choices.first,
              first.finishReason == "stop", first.message.refusal == nil, let text = first.message.content else {
            throw DictationError.invalidResponse
        }
        return try edit.validatedTerm(from: text)
    }
}
