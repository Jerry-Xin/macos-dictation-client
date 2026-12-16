import DictationContracts
import Foundation
import OSLog

/// Qwen sends one JSON chunk per SSE data line. Only delta.content belongs to
/// the answer. A valid stop is required even when the last text looks complete.
struct OmniStream {
    private static let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "qwen")
    private var stopped = false
    private var text = ""
    private var size = 0
    private(set) var firstTokenMS: Int?
    private(set) var firstTextMS: Int?
    private(set) var chunks = 0

    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
                let refusal: String?
            }
            let delta: Delta?
            let finish_reason: String?
            let index: Int?
        }
        let choices: [Choice]
    }

    /// Returns true for the terminal SSE marker. The caller also accepts EOF
    /// after finish_reason=stop, with or without a final usage-only event.
    mutating func consume(_ line: String, elapsedMS: Int) throws -> Bool {
        if line.isEmpty || line.hasPrefix(":") || line.hasPrefix("id:") || line.hasPrefix("event:") ||
            line.hasPrefix("retry:") { return false }
        guard line.hasPrefix("data:") else { throw DictationError.invalidResponse }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" {
            guard stopped else { throw DictationError.invalidResponse }
            return true
        }
        guard let chunk = try? JSONDecoder().decode(Chunk.self, from: Data(payload.utf8)) else {
            throw DictationError.invalidResponse
        }
        guard let choice = chunk.choices.first else { return false }
        guard !stopped, chunk.choices.count == 1, (choice.index ?? 0) == 0, choice.delta?.refusal == nil else {
            throw DictationError.invalidResponse
        }
        if let reason = choice.finish_reason {
            guard reason == "stop" else { throw DictationError.invalidResponse }
            stopped = true
        }
        if let part = choice.delta?.content, !part.isEmpty {
            size += part.utf8.count
            guard size <= 512 * 1024 else { throw DictationError.invalidResponse }
            if firstTokenMS == nil { firstTokenMS = elapsedMS }
            text += part
            chunks += 1
            // Ignore the JSON wrapper when measuring the first actual dictation character.
            if firstTextMS == nil, text.prefix(512).range(
                of: #"\A\s*(?:\x60{3}json\s*)?\{\s*"final_text"\s*:\s*"\s*[^"\s]"#,
                options: .regularExpression
            ) != nil { firstTextMS = elapsedMS }
        }
        return false
    }

    func finish() throws -> Data {
        guard stopped else { throw DictationError.invalidResponse }
        return Data(text.utf8)
    }

    static func read(_ bytes: URLSession.AsyncBytes, started: TimeInterval) async throws -> Data {
        func elapsed() -> Int { Int((ProcessInfo.processInfo.systemUptime - started) * 1000) }
        let headersMS = elapsed()
        var firstByteMS: Int?
        var stream = Self()
        var line = Data()
        var received = 0
        // Time the first body byte before waiting for a complete line. Buffer raw
        // bytes to handle UTF-8 characters split between network packets.
        for try await byte in bytes {
            if firstByteMS == nil { firstByteMS = elapsed() }
            received += 1
            guard received <= 32 * 1024 * 1024, line.count <= 1024 * 1024 else {
                throw DictationError.invalidResponse
            }
            if byte != 10 && byte != 13 {
                line.append(byte)
                continue
            }
            guard !line.isEmpty else { continue }
            try Task.checkCancellation()
            guard let event = String(data: line, encoding: .utf8) else { throw DictationError.invalidResponse }
            line.removeAll(keepingCapacity: true)
            if try stream.consume(event, elapsedMS: elapsed()) { break }
        }
        try Task.checkCancellation()
        if !line.isEmpty {
            guard let event = String(data: line, encoding: .utf8) else { throw DictationError.invalidResponse }
            _ = try stream.consume(event, elapsedMS: elapsed())
        }
        let data = try stream.finish()
        let total = elapsed()
        logger.notice("omni stream headers_ms=\(headersMS, privacy: .public) ttfb_ms=\(firstByteMS ?? -1, privacy: .public) ttft_ms=\(stream.firstTokenMS ?? -1, privacy: .public) first_text_ms=\(stream.firstTextMS ?? -1, privacy: .public) total_ms=\(total, privacy: .public) chunks=\(stream.chunks, privacy: .public)")
        return data
    }
}
