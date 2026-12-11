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
            let parts = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
            let audio = try XCTUnwrap(parts.last?["input_audio"] as? [String: String])

            XCTAssertEqual(request.url?.host, "api.openai.com")
            XCTAssertEqual(request.url?.path, "/v1/chat/completions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
            XCTAssertEqual(body["model"] as? String, "gpt-audio-1.5")
            XCTAssertEqual(body["modalities"] as? [String], ["text"])
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertEqual(audio["format"], "wav")
            XCTAssertEqual(audio["data"], "UklGRg==")
            XCTAssertTrue((messages.first?["content"] as? String)?.contains("explicit self-corrections") == true)

            return (200, """
            {"choices":[{"finish_reason":"stop","message":{"content":"周三下午三点。"}}]}
            """)
        }
        let request = ProviderRequest(audio: audio, mode: .dictate)
        let result = try await OpenAISpeechProvider(session: session).process(request, apiKey: "test-key")

        XCTAssertEqual(result, "周三下午三点。")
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

    static func install(_ newHandler: Handler?) {
        lock.lock()
        defer { lock.unlock() }
        handler = newHandler
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handler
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
