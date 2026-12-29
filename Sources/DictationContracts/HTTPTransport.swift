import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).
// Message formats only. The app injects `URLSessionHTTPTransport` from HeyTypeCloud.

public struct HTTPCall: Sendable {
    public var url: URL
    public var headers: [String: String]
    public var body: Data
    public var timeout: TimeInterval
    public init(url: URL, headers: [String: String], body: Data, timeout: TimeInterval) {
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }
}

public struct HTTPReply: Sendable {
    public var status: Int
    public var body: Data
    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

/// Sends a POST request. Throws `DictationError.networkUnavailable`, `.requestTimedOut`,
/// `NetworkBlockedError` or `CancellationError`; every HTTP status is returned.
/// - Parameter onChunk: pieces of a successful response while it arrives. `body` is complete either way.
public typealias HTTPTransport = @Sendable (HTTPCall, _ onChunk: (@Sendable (Data) -> Void)?) async throws -> HTTPReply

/// One `event` / `data` block of a server-sent event stream.
public struct ServerSentEvent: Equatable, Sendable {
    public var event = "message"
    public var data = ""
}

/// Splits raw bytes into events. Bytes may be cut anywhere, also inside a UTF-8 character.
public struct ServerSentEventParser: Sendable {
    private var line = Data()
    private var current = ServerSentEvent()
    private var hasData = false

    public init() {}

    public mutating func append(_ bytes: Data) -> [ServerSentEvent] {
        var events: [ServerSentEvent] = []
        for byte in bytes {
            guard byte == 10 else { line.append(byte); continue }
            if line.last == 13 { line.removeLast() }
            if let event = consume(String(decoding: line, as: UTF8.self)) { events.append(event) }
            line.removeAll(keepingCapacity: true)
        }
        return events
    }

    private mutating func consume(_ text: String) -> ServerSentEvent? {
        guard !text.isEmpty else {
            defer { current = ServerSentEvent(); hasData = false }
            return hasData ? current : nil
        }
        guard let colon = text.firstIndex(of: ":"), colon != text.startIndex else { return nil }
        var value = text[text.index(after: colon)...]
        if value.first == " " { value.removeFirst() }
        switch text[..<colon] {
        case "event": current.event = String(value)
        case "data":
            current.data += (hasData ? "\n" : "") + value
            hasData = true
        default: break
        }
        return nil
    }
}

/// The chat completions format OpenAI and Qwen share.
public enum ChatCompletionsAPI {
    public static func messages(_ prompt: TextPrompt) -> [[String: Any]] {
        [["role": "system", "content": prompt.system], ["role": "user", "content": prompt.user]]
    }

    /// Sends `body` and returns the answer. With `onDelta` the answer is requested as a stream.
    public static func complete(_ body: [String: Any], url: URL, key: String, timeout: TimeInterval, transport: HTTPTransport,
                                onDelta: (@Sendable (String) -> Void)?, failure: (Int, Data) -> DictationError) async throws -> String {
        var body = body
        var headers = ["Authorization": "Bearer " + key, "Content-Type": "application/json"]
        let reader = Reader(onDelta: onDelta)
        if onDelta != nil {
            body["stream"] = true
            headers["Accept"] = "text/event-stream"
        }
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        var onChunk: (@Sendable (Data) -> Void)?
        if onDelta != nil { onChunk = { chunk in reader.append(chunk) } }
        let reply = try await transport(HTTPCall(url: url, headers: headers, body: data, timeout: timeout), onChunk)
        guard (200..<300).contains(reply.status) else { throw failure(reply.status, reply.body) }
        if onDelta != nil { return try reader.finish() }
        guard let object = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              let choice = (object["choices"] as? [[String: Any]])?.first, choice["finish_reason"] as? String == "stop",
              let message = choice["message"] as? [String: Any], message["refusal"] as? String == nil,
              let text = message["content"] as? String else { throw DictationError.invalidResponse }
        return text
    }

    private final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private let onDelta: (@Sendable (String) -> Void)?
        private var parser = ServerSentEventParser()
        private var text = ""
        private var stopped = false
        private var broken = false

        init(onDelta: (@Sendable (String) -> Void)?) { self.onDelta = onDelta }

        func append(_ data: Data) {
            lock.lock()
            let parts = parser.append(data).compactMap(read)
            lock.unlock()
            for part in parts { onDelta?(part) }
        }

        private func read(_ event: ServerSentEvent) -> String? {
            guard event.data != "[DONE]" else { return nil }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(event.data.utf8))) as? [String: Any],
                  object["error"] == nil else {
                broken = true
                return nil
            }
            // The last event of a stream may carry usage and no choice.
            guard let choice = (object["choices"] as? [[String: Any]])?.first else { return nil }
            let delta = choice["delta"] as? [String: Any]
            if delta?["refusal"] is String { broken = true }
            if let reason = choice["finish_reason"] as? String {
                if reason == "stop" { stopped = true } else { broken = true }
            }
            guard let part = delta?["content"] as? String, !part.isEmpty else { return nil }
            text += part
            return part
        }

        func finish() throws -> String {
            try lock.withLock {
                guard stopped, !broken else { throw DictationError.invalidResponse }
                return text
            }
        }
    }
}

public enum ProviderCredential {
    /// Keys go into a header, so only visible ASCII is allowed.
    public static func header(_ raw: String) throws -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw DictationError.invalidCredential }
        return key
    }
}
