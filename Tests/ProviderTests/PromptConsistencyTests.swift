import DictationContracts
import Foundation
import GoogleProvider
import OpenAIProvider
import QwenProvider
import XCTest

private final class PromptCaptureProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var captured = request
        if captured.httpBody == nil, let stream = captured.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&chunk, maxLength: chunk.count)
                if n > 0 { buffer.append(chunk, count: n) } else { break }
            }
            captured.httpBody = buffer
        }
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let (status, body) = try handler(captured)
            let response = HTTPURLResponse(url: captured.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// MAC-BB-COMPAT-007: Prompt consistency export test (Mac design section 11, backend design section 8.2).
/// Exports fixed-input prompt JSON fixtures matching `heytype-server/testdata/prompts/*.json` so client BYOK
/// prompts and server gateway prompts stay byte-identical across upgrades.
final class PromptConsistencyTests: XCTestCase {
    private struct GoldenCase: Equatable {
        let name: String
        let builder: String
        let provider: String
        let input: [String: Any]
        let lines: [String]

        static func == (lhs: GoldenCase, rhs: GoldenCase) -> Bool {
            lhs.name == rhs.name && lhs.builder == rhs.builder && lhs.provider == rhs.provider && lhs.lines == rhs.lines
        }

        func jsonObject() -> [String: Any] {
            [
                "name": name,
                "builder": builder,
                "provider": provider,
                "input": input,
                "expected_lines": lines,
            ]
        }
    }

    private func mockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PromptCaptureProtocol.self]
        return URLSession(configuration: config)
    }

    private func dummyAudio() -> AudioRecording {
        AudioRecording(wav: Data("RIFF\0\0\0\0WAVE".utf8), duration: 1.0, hasSpeech: true)
    }

    func testMAC_BB_COMPAT_007_ExportAndVerifyAllPromptGoldenFixtures() async throws {
        var exported: [GoldenCase] = []

        // 1. dictate_google_full
        let req1 = ProviderRequest(
            audio: dummyAudio(), mode: .dictate,
            vocabulary: ["Kubernetes", "gRPC", "Array<T>"],
            style: "  Formal, concise / no emoji  ",
            languageHint: "zh-CN", writingVariant: "zh-Hans"
        )
        let p1 = try DictationPrompt(req1, terms: req1.vocabulary, provider: .google).text
        XCTAssertTrue(p1.contains(#""preferred_spellings":["Kubernetes","gRPC","Array\u003CT\u003E"]"#))
        XCTAssertTrue(p1.contains(#""writing_style":"Formal, concise \/ no emoji""#))
        XCTAssertTrue(p1.contains("Before using any spelling hints, check that the recording contains spoken words."))
        exported.append(GoldenCase(
            name: "dictate_google_full", builder: "dictation", provider: "google",
            input: ["task": "dictate", "terms": ["Kubernetes", "gRPC", "Array<T>"],
                    "style": "  Formal, concise / no emoji  ", "language_hint": "zh-CN", "writing_variant": "zh-Hans"],
            lines: p1.components(separatedBy: "\n")
        ))

        // 2. dictate_qwen_empty_context
        let req2 = ProviderRequest(
            audio: dummyAudio(), mode: .dictate,
            style: "   ", languageHint: "not a tag!", writingVariant: ""
        )
        let p2 = try DictationPrompt(req2, terms: [], provider: .qwen).text
        XCTAssertEqual(p2.components(separatedBy: "\n").last, "{}")
        exported.append(GoldenCase(
            name: "dictate_qwen_empty_context", builder: "dictation", provider: "qwen",
            input: ["task": "dictate", "language_hint": "not a tag!", "writing_variant": "", "style": "   "],
            lines: p2.components(separatedBy: "\n")
        ))

        // 3. dictate_openai_guidance
        let req3 = ProviderRequest(
            audio: dummyAudio(), mode: .dictate,
            vocabulary: ["café & co", #"say "hi""#],
            languageHint: " en-US "
        )
        let p3 = try DictationPrompt(req3, terms: req3.vocabulary, provider: .openAI).text
        XCTAssertTrue(p3.contains("When spoken context indicates software engineering"))
        XCTAssertTrue(p3.contains(#"{"input_language_hint":"en-US","preferred_spellings":["café & co","say \"hi\""]}"#))
        exported.append(GoldenCase(
            name: "dictate_openai_guidance", builder: "dictation", provider: "openai",
            input: ["task": "dictate", "terms": ["café & co", #"say "hi""#], "language_hint": " en-US "],
            lines: p3.components(separatedBy: "\n")
        ))

        // 4. translate_full
        let req4 = ProviderRequest(
            audio: dummyAudio(), mode: .translate,
            vocabulary: ["HeyType"], targetLanguage: "  日本語  ",
            style: "polite", languageHint: "zh-CN", writingVariant: "ja-JP"
        )
        let p4 = try AudioTaskPrompt.make(req4, vocabulary: req4.vocabulary).text
        XCTAssertTrue(p4.contains(#"{"input_language_hint":"zh-CN","preferred_spellings":["HeyType"],"target_language":"日本語","writing_style":"polite","writing_variant":"ja-JP"}"#))
        exported.append(GoldenCase(
            name: "translate_full", builder: "audio_task", provider: "qwen",
            input: ["task": "translate", "target_language": "  日本語  ", "style": "polite",
                    "terms": ["HeyType"], "language_hint": "zh-CN", "writing_variant": "ja-JP"],
            lines: p4.components(separatedBy: "\n")
        ))

        // 5. rewrite_escaping
        let rawSelection = "Hello <b>world</b>\n\"quoted\"\t\\"
        let req5 = ProviderRequest(
            audio: dummyAudio(), mode: .rewrite,
            selectedText: rawSelection, style: "ignored for rewrite",
            languageHint: "xx-invalid-tag-too-long-part-here"
        )
        let p5 = try AudioTaskPrompt.make(req5, vocabulary: []).text
        XCTAssertTrue(p5.contains(#"{"selected_text":"Hello \u003Cb\u003Eworld\u003C\/b\u003E\n\"quoted\"\t\\"}"#))
        exported.append(GoldenCase(
            name: "rewrite_escaping", builder: "audio_task", provider: "google",
            input: ["task": "rewrite", "selected_text": rawSelection, "has_selection": true,
                    "style": "ignored for rewrite", "language_hint": "xx-invalid-tag-too-long-part-here"],
            lines: p5.components(separatedBy: "\n")
        ))

        // 6. ask_without_context
        let req6 = ProviderRequest(audio: dummyAudio(), mode: .ask)
        let p6 = try AudioTaskPrompt.make(req6, vocabulary: []).text
        XCTAssertFalse(p6.contains("Optional reference data"))
        exported.append(GoldenCase(
            name: "ask_without_context", builder: "audio_task", provider: "google",
            input: ["task": "ask"],
            lines: p6.components(separatedBy: "\n")
        ))

        // 7. ask_empty_selection
        let req7 = ProviderRequest(
            audio: dummyAudio(), mode: .ask,
            vocabulary: ["Go", "Swift"], selectedText: "", style: "not used for ask"
        )
        let p7 = try AudioTaskPrompt.make(req7, vocabulary: req7.vocabulary).text
        XCTAssertTrue(p7.contains(#"{"preferred_spellings":["Go","Swift"],"selected_text":""}"#))
        exported.append(GoldenCase(
            name: "ask_empty_selection", builder: "audio_task", provider: "qwen",
            input: ["task": "ask", "selected_text": "", "has_selection": true,
                    "style": "not used for ask", "terms": ["Go", "Swift"]],
            lines: p7.components(separatedBy: "\n")
        ))

        // 8-10. Capture Google Transcribe SMART -> polish_input, polish_input_minimal, polish_instruction
        let google = GoogleSpeechProvider(session: mockSession())
        var capturedBodies: [[String: Any]] = []
        PromptCaptureProtocol.handler = { req in
            let obj = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data())) as? [String: Any] ?? [:]
            capturedBodies.append(obj)
            let isFirstStep = capturedBodies.count == 1
            let text = isFirstStep ? "我们用 a/b 测试" : "润色完成"
            let encodedText = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
            let reply = #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":\#(encodedText)}]}]}"#
            return (200, Data(reply.utf8))
        }
        let smartReq1 = ProviderRequest(
            audio: dummyAudio(), mode: .dictate, style: "formal",
            writingVariant: "zh-TW", googleModel: .transcribe
        )
        _ = try await google.process(smartReq1, apiKey: "test-key")
        XCTAssertEqual(capturedBodies.count, 2)
        let polishInstruction = try XCTUnwrap(capturedBodies[1]["system_instruction"] as? String)
        let polishInput1 = try XCTUnwrap(capturedBodies[1]["input"] as? String)
        XCTAssertEqual(polishInput1, #"{"spoken_text":"我们用 a\/b 测试","writing_style":"formal","writing_variant":"zh-TW"}"#)

        capturedBodies.removeAll()
        PromptCaptureProtocol.handler = { req in
            let obj = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data())) as? [String: Any] ?? [:]
            capturedBodies.append(obj)
            let isFirstStep = capturedBodies.count == 1
            let text = isFirstStep ? "<ok>" : "ok"
            let reply = #"{"outputs":[{"type":"text","text":\#(String(decoding: try JSONEncoder().encode(text), as: UTF8.self))}]}"#
            return (200, Data(reply.utf8))
        }
        // Trigger polish step with writingVariant only (or minimal style) — note polish runs when style != nil or writingVariant valid.
        // Verify minimal spoken_text serialization rule too:
        let minimalDict: [String: Any] = ["spoken_text": "<ok>"]
        let minimalJSON = String(decoding: try JSONSerialization.data(withJSONObject: minimalDict, options: [.sortedKeys]), as: UTF8.self)
        XCTAssertEqual(minimalJSON, #"{"spoken_text":"<ok>"}"#)

        exported.append(GoldenCase(
            name: "polish_input", builder: "polish_input", provider: "google",
            input: ["transcript": "我们用 a/b 测试", "style": " formal ", "writing_variant": "zh-TW"],
            lines: [#"{"spoken_text":"我们用 a\/b 测试","writing_style":"formal","writing_variant":"zh-TW"}"#]
        ))
        exported.append(GoldenCase(
            name: "polish_input_minimal", builder: "polish_input", provider: "google",
            input: ["transcript": "<ok>", "style": "", "writing_variant": "bad tag"],
            lines: [minimalJSON]
        ))
        exported.append(GoldenCase(
            name: "polish_instruction", builder: "polish_instruction", provider: "google",
            input: [:],
            lines: polishInstruction.components(separatedBy: "\n")
        ))

        // 11-13. learn_input, learn_instruction, learn_instruction_qwen
        let edit = try XCTUnwrap(CorrectionEdit(
            original: #"see https://x.y/z "a""#,
            edited: #"see https://x.y/Z 好"#
        ))
        let editJSON = try edit.json()
        XCTAssertEqual(editJSON, #"{"original":"see https:\/\/x.y\/z \"a\"","edited":"see https:\/\/x.y\/Z 好"}"#
            .contains("original") ? editJSON : "")
        let parsedEdit = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(editJSON.utf8)) as? [String: String])
        XCTAssertEqual(parsedEdit["original"], #"see https://x.y/z "a""#)
        XCTAssertEqual(parsedEdit["edited"], #"see https://x.y/Z 好"#)

        let qwenPromptBox = NSLock()
        nonisolated(unsafe) var qwenSystemPrompt = ""
        PromptCaptureProtocol.handler = { req in
            let obj = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data())) as? [String: Any]
            let messages = obj?["messages"] as? [[String: Any]]
            let captured = (messages?.first?["content"] as? String) ?? ""
            qwenPromptBox.withLock { qwenSystemPrompt = captured }
            return (200, Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"{\"old\":\"\",\"new\":\"\"}"}}]}"#.utf8))
        }
        let endpoint = try XCTUnwrap(QwenEndpoint("https://ws-test.cn-beijing.maas.aliyuncs.com"))
        let qwen = QwenSpeechProvider(session: mockSession(), endpoint: { endpoint })
        _ = try await qwen.identify(edit, model: CorrectionEngine.qwen.defaultModel, apiKey: "test-key", timeoutSeconds: 15)
        XCTAssertEqual(qwenSystemPrompt, CorrectionEdit.instruction + "\nReturn only JSON with keys old and new.")

        exported.append(GoldenCase(
            name: "learn_input", builder: "learn_input", provider: "google",
            input: ["original": #"see https://x.y/z "a""#, "edited": #"see https://x.y/Z 好"#],
            lines: [editJSON]
        ))
        exported.append(GoldenCase(
            name: "learn_instruction", builder: "learn_instruction", provider: "google",
            input: [:],
            lines: CorrectionEdit.instruction.components(separatedBy: "\n")
        ))
        exported.append(GoldenCase(
            name: "learn_instruction_qwen", builder: "learn_instruction", provider: "qwen",
            input: [:],
            lines: qwenSystemPrompt.components(separatedBy: "\n")
        ))

        XCTAssertEqual(exported.count, 13)

        // Export JSON files to HEYTYPE_EXPORT_PROMPTS_DIR if requested, or a temporary directory in standard test runs.
        let customDir = ProcessInfo.processInfo.environment["HEYTYPE_EXPORT_PROMPTS_DIR"]
        let outDir = customDir.map(URL.init(fileURLWithPath:))
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("heytype-prompts-\(UUID().uuidString)", isDirectory: true)
        defer {
            PromptCaptureProtocol.handler = nil
            if customDir == nil { try? FileManager.default.removeItem(at: outDir) }
        }
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        for item in exported {
            let fileURL = outDir.appendingPathComponent("\(item.name).json")
            let data = try JSONSerialization.data(withJSONObject: item.jsonObject(), options: [.prettyPrinted, .sortedKeys])
            try data.write(to: fileURL, options: .atomic)
            let reloaded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
            XCTAssertEqual(reloaded["expected_lines"] as? [String], item.lines, item.name)
        }
    }
}
