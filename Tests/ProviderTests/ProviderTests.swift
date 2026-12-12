import DictationContracts
import Foundation
import GoogleProvider
import OpenAIProvider
import XCTest

final class ProviderTests: XCTestCase {
    private let audio = AudioRecording(wav: Data([0x52, 0x49, 0x46, 0x46]), duration: 1, hasSpeech: true)

    override func tearDown() {
        StubURLProtocol.install(nil)
        super.tearDown()
    }

    func testGoogleSmartInteractionsRequest() async throws {
        let session = makeSession { request in
            let body = try Self.jsonBody(request)
            let audio = try XCTUnwrap((body["input"] as? [[String: String]])?.first)
            let configuration = try XCTUnwrap(body["generation_config"] as? [String: [String: Any]])

            XCTAssertEqual(request.url?.host, "generativelanguage.googleapis.com")
            XCTAssertEqual(request.url?.path, "/v1beta/interactions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test-key")
            XCTAssertEqual(body["model"] as? String, "gemini-transcribe-1")
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertEqual(audio["type"], "audio")
            XCTAssertEqual(audio["mime_type"], "audio/wav")
            XCTAssertEqual(audio["data"], "UklGRg==")
            XCTAssertEqual(configuration["transcription_config"]?["mode"] as? String, "smart")
            XCTAssertEqual(configuration["transcription_config"]?["language_codes"] as? [String], nil)
            XCTAssertEqual(
                configuration["transcription_config"]?["custom_vocabulary"] as? [String],
                ["PostgreSQL"]
            )

            return (200, """
            {"status":"completed","steps":[{"type":"model_output","content":[
              {"type":"text","text":"把 PostgreSQL 的迁移安排在周三。"}
            ]}]}
            """)
        }
        let request = ProviderRequest(audio: audio, mode: .dictate, vocabulary: ["PostgreSQL"])
        let result = try await GoogleSpeechProvider(session: session).process(request, apiKey: "test-key")

        XCTAssertEqual(result, "把 PostgreSQL 的迁移安排在周三。")
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testGoogleWritingVariantDoesNotSetInputLanguage() async throws {
        let session = makeSession { request in
            let payload = try Self.jsonBody(request)
            if payload["model"] as? String == "gemini-transcribe-1" {
                let config = try XCTUnwrap(payload["generation_config"] as? [String: [String: Any]])
                XCTAssertEqual(config["transcription_config"]?["language_codes"] as? [String], nil)
                return (200, Self.interactionText("Change the color."))
            }
            XCTAssertEqual(payload["model"] as? String, "gemini-3.5-flash-lite")
            let input = try XCTUnwrap(payload["input"] as? String)
            let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: String])
            XCTAssertEqual(context["writing_variant"], "en-GB")
            XCTAssertEqual(context["spoken_text"], "Change the color.")
            return (200, Self.interactionText("Change the colour."))
        }
        let request = ProviderRequest(audio: audio, mode: .dictate, writingVariant: "en-GB")
        let result = try await GoogleSpeechProvider(session: session).process(request, apiKey: "test-key")

        XCTAssertEqual(result, "Change the colour.")
        XCTAssertEqual(StubURLProtocol.requestCount, 2)
    }

    func testGoogleRewriteKeepsSelectionSeparateFromInstructions() async throws {
        let session = makeSession { request in
            let body = try Self.jsonBody(request)
            XCTAssertEqual(body["store"] as? Bool, false)
            if body["model"] as? String == "gemini-transcribe-1" {
                let configuration = try XCTUnwrap(body["generation_config"] as? [String: [String: Any]])
                XCTAssertEqual(configuration["transcription_config"]?["mode"] as? String, "verbatim")
                return (200, """
                {"status":"completed","steps":[{"type":"model_output","content":[
                  {"type":"text","text":"把时间改到周三"}
                ]}]}
                """)
            }
            XCTAssertEqual(body["model"] as? String, "gemini-3.5-flash-lite")
            let instruction = try XCTUnwrap(body["system_instruction"] as? String)
            XCTAssertTrue(instruction.contains("rewriting selected_text"))
            XCTAssertFalse(instruction.contains("周二下午"))
            let input = try XCTUnwrap(body["input"] as? String)
            let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: String])
            XCTAssertEqual(context["selected_text"], " 周二下午三点。 ")
            XCTAssertEqual(context["spoken_text"], "把时间改到周三")
            return (200, """
            {"status":"completed","steps":[{"type":"model_output","content":[
              {"type":"text","text":"周三下午三点。"}
            ]}]}
            """)
        }
        let request = ProviderRequest(audio: audio, mode: .rewrite, selectedText: " 周二下午三点。 ")
        let result = try await GoogleSpeechProvider(session: session).process(request, apiKey: "test-key")

        XCTAssertEqual(result, "周三下午三点。")
    }

    func testOpenAIDirectAudioRequestsTextOnly() async throws {
        let session = makeSession { request in
            let body = try Self.jsonBody(request)
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            let parts = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
            let audio = try XCTUnwrap(parts.last?["input_audio"] as? [String: String])
            let prompt = try XCTUnwrap(parts.first?["text"] as? String)

            XCTAssertEqual(request.url?.host, "api.openai.com")
            XCTAssertEqual(request.url?.path, "/v1/chat/completions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
            XCTAssertEqual(body["model"] as? String, "gpt-audio-1.5")
            XCTAssertEqual(body["modalities"] as? [String], ["text"])
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertEqual(messages.compactMap { $0["role"] as? String }, ["user"])
            XCTAssertEqual(parts.compactMap { $0["type"] as? String }, ["text", "input_audio"])
            XCTAssertEqual(audio["format"], "wav")
            XCTAssertEqual(audio["data"], "UklGRg==")
            XCTAssertTrue(prompt.hasPrefix("Turn the recording into ready-to-paste writing"))
            XCTAssertTrue(prompt.contains("explicit self-corrections"))
            XCTAssertTrue(prompt.contains("Do not repeat the reference data"))
            XCTAssertTrue(prompt.contains(#""input_language_hint":"cmn-Hans-CN""#))
            XCTAssertTrue(prompt.contains(#""writing_variant":"zh-Hant-TW""#))

            return (200, """
            {"choices":[{"finish_reason":"stop","message":{"content":"周三下午三点。"}}]}
            """)
        }
        let request = ProviderRequest(
            audio: audio, mode: .dictate, languageHint: "cmn-Hans-CN", writingVariant: "zh-Hant-TW"
        )
        let result = try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")

        XCTAssertEqual(result, "周三下午三点。")
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testOpenAIVerbatimUploadsMultipartWAV() async throws {
        let session = makeSession { request in
            let contentType = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
            let boundary = try XCTUnwrap(contentType.components(separatedBy: "boundary=").last)
            let body = String(decoding: try Self.body(request), as: UTF8.self)

            XCTAssertEqual(request.url?.path, "/v1/audio/transcriptions")
            XCTAssertTrue(contentType.hasPrefix("multipart/form-data; boundary="))
            XCTAssertTrue(body.contains("name=\"model\"\r\n\r\ngpt-transcribe\r\n"))
            XCTAssertTrue(body.contains("name=\"keywords[]\"\r\n\r\nSlack\r\n"))
            XCTAssertTrue(body.contains("Content-Type: audio/wav\r\n\r\nRIFF\r\n--\(boundary)--\r\n"))

            return (200, """
            {"text":"提醒 Slack。"}
            """)
        }
        let request = ProviderRequest(audio: audio, mode: .verbatim, vocabulary: ["Slack"])
        let result = try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")

        XCTAssertEqual(result, "提醒 Slack。")
    }

    func testOpenAIVerbatimPreservesMandarinAndCantoneseHints() async throws {
        for (hint, code) in [("cmn-Hans-CN", "cmn"), ("yue-Hant-HK", "yue"), ("en-GB", "en")] {
            let session = makeSession { request in
                let body = String(decoding: try Self.body(request), as: UTF8.self)
                XCTAssertEqual(request.url?.path, "/v1/audio/transcriptions")
                XCTAssertTrue(body.contains("name=\"languages[]\"\r\n\r\n\(code)\r\n"))
                XCTAssertFalse(body.contains("name=\"language\""))
                XCTAssertFalse(body.contains("zh-Hant-TW"))
                return (200, #"{"text":"Original words"}"#)
            }
            let request = ProviderRequest(
                audio: audio, mode: .verbatim, languageHint: hint, writingVariant: "zh-Hant-TW"
            )
            let result = try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")
            XCTAssertEqual(result, "Original words")
            XCTAssertEqual(StubURLProtocol.requestCount, 1)
        }
    }

    func testInvalidInputDoesNotStartARequest() async {
        let session = makeSession { _ in
            XCTFail("Invalid input reached the API")
            throw URLError(.badURL)
        }
        let providers: [any SpeechProvider] = [
            GoogleSpeechProvider(session: session),
            OpenAISpeechProvider(session: session)
        ]
        let silent = AudioRecording(wav: audio.wav, duration: audio.duration, hasSpeech: false)

        for provider in providers {
            await assertError(.invalidCredential) {
                try await provider.process(ProviderRequest(audio: audio, mode: .dictate), apiKey: "key\ninvalid")
            }
            await assertError(.emptyAudio) {
                try await provider.process(ProviderRequest(audio: silent, mode: .dictate), apiKey: "test-key")
            }
            await assertError(.invalidRequest) {
                let request = ProviderRequest(audio: audio, mode: .translate, targetLanguage: " ")
                return try await provider.process(request, apiKey: "test-key")
            }
            await assertError(.invalidRequest) {
                try await provider.process(ProviderRequest(audio: audio, mode: .rewrite), apiKey: "test-key")
            }
        }
        XCTAssertEqual(StubURLProtocol.requestCount, 0)
    }

    func testGoogleTranslationTranscribesBeforeTextGeneration() async throws {
        let session = makeSession { request in
            let payload = try Self.jsonBody(request)
            XCTAssertEqual(request.url?.path, "/v1beta/interactions")
            XCTAssertEqual(payload["store"] as? Bool, false)
            if payload["model"] as? String == "gemini-transcribe-1" {
                let config = try XCTUnwrap(payload["generation_config"] as? [String: [String: Any]])
                XCTAssertEqual(config["transcription_config"]?["mode"] as? String, "verbatim")
                XCTAssertEqual(config["transcription_config"]?["language_codes"] as? [String], ["cmn-Hans-CN"])
                return (200, Self.interactionText("下午好"))
            }
            XCTAssertEqual(payload["model"] as? String, "gemini-3.5-flash-lite")
            let input = try XCTUnwrap(payload["input"] as? String)
            let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: String])
            XCTAssertEqual(context["spoken_text"], "下午好")
            XCTAssertEqual(context["target_language"], "Japanese")
            XCTAssertEqual(context["writing_variant"], "ja-JP")
            return (200, Self.interactionText("こんにちは"))
        }
        let request = ProviderRequest(
            audio: audio, mode: .translate, targetLanguage: "Japanese",
            languageHint: "cmn-Hans-CN", writingVariant: "ja-JP"
        )
        let result = try await GoogleSpeechProvider(session: session).process(request, apiKey: "test-key")

        XCTAssertEqual(result, "こんにちは")
        XCTAssertEqual(StubURLProtocol.requestCount, 2)
    }

    func testGoogleCompletedWithoutTranscriptSkipsWriting() async {
        let request = ProviderRequest(audio: audio, mode: .translate, targetLanguage: "Japanese")
        for response in [
            #"{"status":"completed","steps":[]}"#,
            #"{"status":"completed","steps":[{"type":"model_output"}]}"#,
            #"{"status":"completed","steps":[{"type":"thought"}]}"#,
            Self.interactionText("   ")
        ] {
            let session = makeSession { wire in
                XCTAssertEqual(try Self.jsonBody(wire)["model"] as? String, "gemini-transcribe-1")
                return (200, response)
            }
            await assertError(.noTranscript) {
                try await GoogleSpeechProvider(session: session).process(request, apiKey: "test-key")
            }
            XCTAssertEqual(StubURLProtocol.requestCount, 1)
        }
    }

    func testGoogleCompletedTextPartWithoutTextHasNoTranscript() async {
        let request = ProviderRequest(audio: audio, mode: .dictate)
        let session = makeSession { _ in
            (200, #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text"}]}]}"#)
        }
        await assertError(.noTranscript) {
            try await GoogleSpeechProvider(session: session).process(request, apiKey: "test-key")
        }
    }

    func testGoogleBlankWritingResponseHasNoTranscript() async {
        let request = ProviderRequest(audio: audio, mode: .translate, targetLanguage: "Japanese")
        let session = makeSession { wire in
            let model = try Self.jsonBody(wire)["model"] as? String
            return (200, Self.interactionText(model == "gemini-transcribe-1" ? "原文" : ""))
        }
        await assertError(.noTranscript) {
            try await GoogleSpeechProvider(session: session).process(request, apiKey: "test-key")
        }
        XCTAssertEqual(StubURLProtocol.requestCount, 2)
    }

    func testGoogleRejectsMalformedIncompleteAndRefusedResponses() async {
        let request = ProviderRequest(audio: audio, mode: .dictate)
        for response in [
            #"{"status":"completed"}"#,
            #"{"status":"incomplete","steps":[]}"#,
            #"{"status":"completed","steps":[],"error":{"message":"blocked"}}"#,
            #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":42}]}]}"#,
            #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"refusal"}]}]}"#
        ] {
            let session = makeSession { _ in (200, response) }
            await assertError(.invalidResponse) {
                try await GoogleSpeechProvider(session: session).process(request, apiKey: "test-key")
            }
        }
    }

    func testOpenAITranslationUsesOneAudioCompletion() async throws {
        let session = makeSession { request in
            let payload = try Self.jsonBody(request)
            let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
            let userParts = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
            let prompt = try XCTUnwrap(userParts.first?["text"] as? String)

            XCTAssertEqual(request.url?.path, "/v1/chat/completions")
            XCTAssertEqual(payload["model"] as? String, "gpt-audio-1.5")
            XCTAssertTrue(prompt.hasPrefix("Translate the spoken content"))
            XCTAssertTrue(prompt.contains(#""target_language":"Japanese""#))
            XCTAssertEqual(userParts.last?["type"] as? String, "input_audio")
            return (200, """
            {"choices":[{"finish_reason":"stop","message":{"content":"こんにちは"}}]}
            """)
        }
        let request = ProviderRequest(audio: audio, mode: .translate, targetLanguage: "Japanese")
        let result = try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")

        XCTAssertEqual(result, "こんにちは")
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testOpenAIRejectsTruncatedOutput() async {
        let session = makeSession { _ in
            (200, """
            {"choices":[{"finish_reason":"length","message":{"content":"不完整的内容"}}]}
            """)
        }
        await assertError(.invalidResponse) {
            let request = ProviderRequest(audio: audio, mode: .dictate)
            return try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")
        }
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testOpenAIStoppedCompletionWithoutOutputHasNoTranscript() async throws {
        let request = ProviderRequest(audio: audio, mode: .dictate)
        for response in [
            try Self.completionText("  \n"),
            try Self.completionText(#"{"final_text":""}"#),
            #"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":null,"refusal":null}}]}"#,
            #"{"choices":[{"finish_reason":"stop","message":{"role":"assistant"}}]}"#
        ] {
            let session = makeSession { _ in (200, response) }
            await assertError(.noTranscript) {
                try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")
            }
        }
    }

    func testOpenAIBlankTranscriptionHasNoTranscript() async {
        let request = ProviderRequest(audio: audio, mode: .verbatim)
        let session = makeSession { _ in (200, #"{"text":"  \n"}"#) }
        await assertError(.noTranscript) {
            try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")
        }
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testOpenAIRefusalsAndMalformedEnvelopesAreErrors() async throws {
        let responses: [(DictationMode, String)] = [
            (.verbatim, "{}"),
            (.dictate, #"{"choices":[]}"#),
            (.dictate, #"{"choices":[{"finish_reason":"content_filter","message":{"content":null}}]}"#),
            (.dictate, #"{"choices":[{"finish_reason":"stop","message":{"content":null,"refusal":"Blocked"}}]}"#),
            (.dictate, try Self.completionText(#"{"final_text":null}"#)),
            (.dictate, try Self.completionText(#"{"final_text":"","unexpected":true}"#))
        ]
        for (mode, response) in responses {
            let session = makeSession { _ in (200, response) }
            await assertError(.invalidResponse) {
                let request = ProviderRequest(audio: audio, mode: mode)
                return try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")
            }
        }
    }

    func testOpenAIRejectsEchoedContextAndInternalSeparator() async {
        let request = ProviderRequest(audio: audio, mode: .dictate, languageHint: "zh", writingVariant: "CN")
        let echo = #"{"writing_variant": "CN", "input_language_hint": "zh"}"#
        for output in [echo, echo + "<|im_sep|>周三下午三点。"] {
            let session = makeSession { _ in (200, try Self.completionText(output)) }
            await assertError(.invalidResponse) {
                try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")
            }
            XCTAssertEqual(StubURLProtocol.requestCount, 1)
        }
    }

    func testOpenAIExtractsFinalTextFromAudioModelEnvelope() async throws {
        let output = #"{"final_text":"这是写回测试。"}"#
        for formatted in [output, "```json\n" + output + "\n```"] {
            let session = makeSession { _ in (200, try Self.completionText(formatted)) }
            let result = try await OpenAISpeechProvider(session: session)
                .process(ProviderRequest(audio: audio, mode: .dictate), apiKey: "test")
            XCTAssertEqual(result, "这是写回测试。")
        }
    }

    func testOpenAIKeepsDictatedJSON() async throws {
        let dictatedJSON = #"{"action":"create","count":3}"#
        let session = makeSession { _ in (200, try Self.completionText(dictatedJSON)) }
        let request = ProviderRequest(audio: audio, mode: .dictate, languageHint: "zh", writingVariant: "CN")
        let result = try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")
        XCTAssertEqual(result, dictatedJSON)
    }

    func testProviderErrorDoesNotExposeRemoteBody() async throws {
        let session = makeSession { _ in
            (429, """
            {"error":{"code":"insufficient_quota","message":"private debugging details"}}
            """)
        }
        do {
            let request = ProviderRequest(audio: audio, mode: .dictate)
            _ = try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")
            XCTFail("Expected a quota error")
        } catch let error as DictationError {
            XCTAssertEqual(error, .quotaExceeded)
            XCTAssertFalse(error.localizedDescription.contains("private debugging details"))
        }
    }

    private func makeSession(_ handler: @escaping StubURLProtocol.Handler) -> URLSession {
        StubURLProtocol.install(handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func assertError(
        _ expected: DictationError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> String
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as DictationError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    private static func interactionText(_ text: String) -> String {
        """
        {"status":"completed","steps":[{"type":"model_output","content":[
          {"type":"text","text":"\(text)"}
        ]}]}
        """
    }

    private static func completionText(_ text: String) throws -> String {
        let body = ["choices": [["finish_reason": "stop", "message": ["content": text]]]]
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    private static func jsonBody(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: body(request)) as? [String: Any])
    }

    private static func body(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }

        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if read == 0 { return data }
            data.append(contentsOf: buffer.prefix(read))
        }
    }
}

private final class StubURLProtocol: URLProtocol {
    typealias Handler = (URLRequest) throws -> (Int, String)
    private static let lock = NSLock()
    private static var handler: Handler?
    private static var requests = 0

    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    static func install(_ newHandler: Handler?) {
        lock.lock()
        defer { lock.unlock() }
        handler = newHandler
        requests = 0
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handler
        Self.requests += 1
        Self.lock.unlock()

        do {
            guard let handler, let url = request.url else { throw URLError(.badURL) }
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

extension ProviderTests {
    func testDictionaryGoogleUsesStructuredTextOnly() async throws {
        let session = makeSession { request in
            let body = try Self.jsonBody(request)
            XCTAssertEqual(request.url?.host, "generativelanguage.googleapis.com")
            XCTAssertEqual(request.value(forHTTPHeaderField:"x-goog-api-key"), "test-key")
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertEqual(body["model"] as? String, "custom-lite")
            XCTAssertEqual((body["response_format"] as? [String:Any])?["mime_type"] as? String, "application/json")
            let input = try XCTUnwrap(body["input"] as? String)
            XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: Data(input.utf8)),
                           ["original":"Nexo","edited":"NEXO"])
            return (200, Self.interactionText(#"{\"old\":\"Nexo\",\"new\":\"NEXO\"}"#))
        }
        let edit = try XCTUnwrap(CorrectionEdit(original:"Nexo",edited:"NEXO"))
        let term = try await GoogleSpeechProvider(session: session).identify(edit, model:"custom-lite", apiKey:"test-key")
        XCTAssertEqual(term, "NEXO")
        XCTAssertEqual(StubURLProtocol.requestCount, 1)
    }

    func testDictionaryOpenAIUsesCustomModelAndRejectsTruncation() async throws {
        let session = makeSession { request in
            let body = try Self.jsonBody(request)
            XCTAssertEqual(request.url?.host, "api.openai.com")
            XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"), "Bearer test-key")
            XCTAssertEqual(body["model"] as? String, "custom-text")
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertEqual((body["response_format"] as? [String:Any])?["type"] as? String, "json_schema")
            XCTAssertNil(body["reasoning_effort"])
            let messages = try XCTUnwrap(body["messages"] as? [[String:String]])
            XCTAssertEqual(messages.map { $0["role"] }, ["system","user"])
            let reply = try Self.completionText(#"{"old":"Cloud","new":"Claude"}"#)
            return (200, StubURLProtocol.requestCount == 1 ? reply : reply.replacingOccurrences(of:"stop",with:"length"))
        }
        let provider = OpenAISpeechProvider(session: session)
        let edit = try XCTUnwrap(CorrectionEdit(original:"Cloud",edited:"Claude"))
        let term = try await provider.identify(edit, model:"custom-text", apiKey:"test-key")
        XCTAssertEqual(term, "Claude")
        do {
            _ = try await provider.identify(edit, model:"custom-text", apiKey:"test-key")
            XCTFail("Truncated completion accepted")
        } catch let error as DictationError { XCTAssertEqual(error, .invalidResponse) }
    }
}
