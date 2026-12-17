import Foundation
@testable import HeyTypeCloud
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// URLProtocol stub: tests register a handler and inspect the requests the client sent.
final class StubProtocol: URLProtocol {
    struct Reply {
        var status: Int
        var json: Any?
        var headers: [String: String] = [:]
        var error: URLError.Code?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((URLRequest, Data?) -> Reply)?
    nonisolated(unsafe) private static var log: [(URLRequest, Data?)] = []

    static func install(_ handler: @escaping (URLRequest, Data?) -> Reply) {
        lock.withLock {
            self.handler = handler
            log = []
        }
    }

    static var requests: [(request: URLRequest, body: Data?)] { lock.withLock { log.map { ($0.0, $0.1) } } }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read)
        let reply: Reply? = Self.lock.withLock {
            Self.log.append((request, body))
            return Self.handler?(request, body)
        }
        guard let reply else { return client!.urlProtocol(self, didFailWithError: URLError(.badServerResponse)) }
        if let code = reply.error { return client!.urlProtocol(self, didFailWithError: URLError(code)) }
        var headers = reply.headers
        headers["Content-Type"] = "application/json"
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let json = reply.json { client!.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json)) }
        client!.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

func apiError(_ status: Int, _ code: String, details: [String: Any]? = nil) -> StubProtocol.Reply {
    var error: [String: Any] = ["message": "错误", "type": "x", "code": code, "param": NSNull()]
    if let details { error["details"] = details }
    return .init(status: status, json: ["error": error])
}

func tokens(_ access: String, _ refresh: String, user: Bool = true) -> [String: Any] {
    var body: [String: Any] = ["access_token": access, "access_expires_at": Date().addingTimeInterval(900).cloudMillis,
                               "refresh_token": refresh, "refresh_expires_at": Date().addingTimeInterval(86400).cloudMillis]
    if user {
        body["user"] = ["id": "u1", "email": "a@example.com", "display_name": "", "created_at": 0]
        body["device"] = ["id": "d1", "name": "Mac", "history_sync": false]
        body["is_new_user"] = true
        body["consents"] = ["privacy": NSNull(), "cloud_audio": NSNull(), "history_sync": NSNull()]
    }
    return body
}

func jsonBody(_ data: Data?) -> [String: Any] {
    guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    return obj
}

/// A signed-in client stack on the stub transport.
func stubStack(signedIn: Bool = true) -> (CloudClient, InMemorySessionTokenStore) {
    let store = InMemorySessionTokenStore(signedIn ? StoredSession(userID: "u1", email: "a@example.com", deviceID: "d1",
                                                                     refreshToken: "r0", refreshExpiresAt: Date().addingTimeInterval(86400).cloudMillis,
                                                                     consents: ["privacy": "v1"]) : nil)
    let transport = CloudTransport(baseURL: URL(string: "https://api.example.test")!, clientHeader: "mac/0.7.0 (41)",
                                   session: StubProtocol.session(), timeout: 5)
    let device = CloudDeviceInfo(id: "d1", platform: "mac", model: "Mac15,3", osVersion: "15.2", appVersion: "0.7.0 (41)", name: "Mac")
    let account = AccountSession(transport: transport, store: store, deviceInfo: { device })
    return (CloudClient(transport: transport, account: account), store)
}

func chatReply(text: String = "最终文字", calls: [String] = ["gemini-3.8-flash"], transcript: String? = nil) -> [String: Any] {
    [
        "id": "chatcmpl-1", "object": "chat.completion", "created": 1, "model": "heytype-dictate",
        "choices": [["index": 0, "finish_reason": "stop", "message": ["role": "assistant", "content": text]]],
        "usage": ["prompt_tokens": 1840, "completion_tokens": 36, "total_tokens": 1876],
        "heytype": [
            "provider": "google", "models": calls, "transcript": (transcript as Any?) ?? NSNull(),
            "calls": calls.map { ["provider": "google", "model": $0, "usage_reported": true,
                                  "usage": ["input_tokens": 920, "output_tokens": 18, "total_tokens": 938]] },
            "vocabulary": ["total": 2, "sent": 2, "note": NSNull()], "words": 4,
            "quota": ["tokens": ["used": 735876, "limit": 2000000, "input": 713840, "output": 22036],
                      "audio_seconds": ["used": 1200, "limit": 36000], "resets_at": 1766332800000],
            "unknown_future_field": ["ignored": true],
        ],
    ]
}
