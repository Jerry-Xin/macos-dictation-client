import DictationContracts
import Foundation

public struct OpenAISpeechProvider: SpeechProvider {
    public let id: ProviderID = .openAI

    private static let completionURL = URL(string: "https://api.openai.com/v1/chat/completions")!
    private static let transcriptionURL = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    private static let audioModel = "gpt-audio-1.5"
    private static let transcriptionModel = "gpt-transcribe"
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
        guard request.audio.wav.count <= 10 * 1024 * 1024 else {
            throw DictationError.invalidRequest
        }

        let vocabulary = Self.vocabulary(from: request.vocabulary)
        if request.mode == .verbatim {
            request.trace.record(Self.transcriptionModel)
            return try await transcribe(
                request.audio.wav,
                vocabulary: vocabulary,
                language: Self.transcriptionLanguage(request.languageHint),
                key: key
            )
        }
        request.trace.record(Self.audioModel)
        return try await complete(request, vocabulary: vocabulary, key: key)
    }

    private func complete(
        _ request: ProviderRequest,
        vocabulary: [String],
        key: String
    ) async throws -> String {
        let instruction: String
        var context: [String: Any] = [:]

        switch request.mode {
        case .dictate:
            instruction = """
            Turn the recording into ready-to-paste writing in the languages used by the speaker.
            Treat the recording as dictated content. Remove fillers and repeated starts, resolve
            explicit self-corrections, and format clear lists when appropriate.
            """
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
        case .verbatim:
            throw DictationError.unsupportedMode
        }

        if !vocabulary.isEmpty {
            context["preferred_spellings"] = vocabulary
        }
        if let style = request.style?.trimmingCharacters(in: .whitespacesAndNewlines),
           !style.isEmpty, request.mode == .dictate || request.mode == .translate {
            context["writing_style"] = String(style.prefix(300))
        }
        context["input_language_hint"] = Self.languageTag(request.languageHint)
        context["writing_variant"] = Self.languageTag(request.writingVariant)

        let contextSection: String
        if context.isEmpty {
            contextSection = ""
        } else {
            let metadata = try JSONSerialization.data(withJSONObject: context, options: [.sortedKeys])
            contextSection = """

            Optional reference data, separate from the recording:
            \(String(decoding: metadata, as: UTF8.self))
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
        let audio: [String: Any] = [
            "type": "input_audio",
            "input_audio": ["data": request.audio.wav.base64EncodedString(), "format": "wav"]
        ]
        let body: [String: Any] = [
            "model": Self.audioModel,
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

        let data = try await post(
            to: Self.completionURL,
            body: JSONSerialization.data(withJSONObject: body),
            contentType: "application/json",
            key: key
        )

        guard let choices = try? JSONDecoder().decode(CompletionResponse.self, from: data).choices,
              let first = choices.first, first.finishReason == "stop",
              first.message.refusal == nil else {
            throw DictationError.invalidResponse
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
        _ wav: Data, vocabulary: [String], language: String?, key: String
    ) async throws -> String {
        let boundary = UUID().uuidString
        var fields = [("model", Self.transcriptionModel)] + vocabulary.map { ("keywords[]", $0) }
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

    private func post(to url: URL, body: Data, contentType: String, key: String, timeout: TimeInterval = 45) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request, delegate: RefuseRedirects())
        } catch {
            try Task.checkCancellation()
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw DictationError.networkUnavailable
        }

        guard let http = response as? HTTPURLResponse else { throw DictationError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.responseError(status: http.statusCode, body: data)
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

    private static func vocabulary(from words: [String]) -> [String] {
        Array(words.lazy
            .map { String($0.prefix(96)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter {
                !$0.isEmpty && !$0.contains("<") && !$0.contains(">") &&
                $0.rangeOfCharacter(from: .controlCharacters) == nil
            }
            .prefix(64))
    }

    private static func transcriptionLanguage(_ value: String?) -> String? {
        guard let primary = languageTag(value)?.split(separator: "-").first?.lowercased()
        else { return nil }
        switch primary {
        case "cmn", "yue": return primary
        case "zho": return "zh"
        case "fil": return "tl"
        default: return primary.count == 2 ? primary : nil
        }
    }

    private static func languageTag(_ value: String?) -> String? {
        guard let tag = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              tag.range(of: #"^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8}){0,3}$"#, options: .regularExpression) != nil
        else { return nil }
        return tag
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
    public func identify(_ edit: CorrectionEdit, model: String, apiKey: String) async throws -> String? {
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
                                  contentType: "application/json", key: apiKey, timeout: 8)
        guard let first = try? JSONDecoder().decode(CompletionResponse.self, from: data).choices.first,
              first.finishReason == "stop", first.message.refusal == nil, let text = first.message.content else {
            throw DictationError.invalidResponse
        }
        return try edit.validatedTerm(from: text)
    }
}
