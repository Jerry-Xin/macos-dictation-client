import DictationContracts
import Foundation
@testable import HeyTypeCloud
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Integration tests run the real client stack against a local `heytype-api` + `heytype-admin`
// (backend V4) whose providers point at the black-box mock provider. They are skipped unless
// HEYTYPE_IT_API is set. See docs/HeyType-Cloud-Integration.md.
//
//   HEYTYPE_IT_API         http://127.0.0.1:8080   application API (the only service clients use)
//   HEYTYPE_IT_ADMIN       http://127.0.0.1:8081   admin service (tests only: invites, switches)
//   HEYTYPE_IT_LOGS        directory with api.log / admin.log (mail.mode=log codes)
//   HEYTYPE_IT_ADMIN_EMAIL owner@example.com
//   HEYTYPE_IT_MOCK        http://127.0.0.1:18090  mock provider control (optional)

enum IT {
    static let env = ProcessInfo.processInfo.environment
    static var api: URL? { env["HEYTYPE_IT_API"].flatMap(URL.init(string:)) }
    static var admin: URL { URL(string: env["HEYTYPE_IT_ADMIN"] ?? "http://127.0.0.1:8081")! }
    static var logs: URL { URL(fileURLWithPath: env["HEYTYPE_IT_LOGS"] ?? "\(NSHomeDirectory())/heytype-local/logs") }
    static var adminEmail: String { env["HEYTYPE_IT_ADMIN_EMAIL"] ?? "owner@example.com" }
    static var mock: URL? { env["HEYTYPE_IT_MOCK"].flatMap(URL.init(string:)) }
    /// Seconds the API may take to pick up an admin change (change_poll 5 s + margin).
    static let propagation: TimeInterval = 9

    static func requireServer() throws -> URL {
        guard let api else { throw XCTSkip("HEYTYPE_IT_API not set; integration tests need a local heytype-api") }
        return api
    }

    static func uniqueEmail(_ tag: String) -> String {
        "\(itPrimaryPlatform)-\(tag)-\(UUID().uuidString.prefix(8).lowercased())@example.com"
    }
}

// MARK: - HTTP helpers

struct RawResponse {
    let status: Int
    let headers: [String: String]
    let data: Data
    var json: Any? { try? JSONSerialization.jsonObject(with: data) }
    var object: [String: Any] { json as? [String: Any] ?? [:] }
    var text: String { String(decoding: data, as: UTF8.self) }
}

func rawRequest(_ method: String, _ url: URL, json: Any? = nil, headers: [String: String] = [:]) async throws -> RawResponse {
    var request = URLRequest(url: url, timeoutInterval: 30)
    request.httpMethod = method
    if let json {
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
    let (data, response) = try await URLSession.shared.data(for: request)
    let http = response as! HTTPURLResponse
    var hs: [String: String] = [:]
    for (k, v) in http.allHeaderFields { hs[String(describing: k).lowercased()] = String(describing: v) }
    return RawResponse(status: http.statusCode, headers: hs, data: data)
}

/// Polls `condition` until it is true or `timeout` passes.
func eventually(_ timeout: TimeInterval = IT.propagation, interval: TimeInterval = 0.5,
                _ condition: () async throws -> Bool) async throws -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if (try? await condition()) == true { return true }
        try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
    } while Date() < deadline
    return try await condition()
}

// MARK: - Login codes (mail.mode = log)

enum LoginCodes {
    /// `to_hash` = first 12 hex chars of sha256(lowercased email).
    static func hash(_ email: String) -> String {
        String(SHA256.hex(Data(email.lowercased().trimmingCharacters(in: .whitespaces).utf8)).prefix(12))
    }

    static func codes(_ email: String, log: String) -> [String] {
        let url = IT.logs.appendingPathComponent(log)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let needle = "\"to_hash\":\"\(hash(email))\""
        return text.split(separator: "\n").filter { $0.contains("\"mail.simulated\"") && $0.contains(needle) }.compactMap { line in
            guard let data = String(line).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj["code"] as? String
        }
    }

    /// Runs `send`, then waits for the new code that appears in `log`.
    static func newCode(_ email: String, log: String, send: () async throws -> Void) async throws -> String {
        let before = codes(email, log: log).count
        try await send()
        var found: String?
        _ = try await eventually(5, interval: 0.1) {
            let all = codes(email, log: log)
            if all.count > before { found = all.last }
            return found != nil
        }
        guard let found else { throw XCTSkip("no login code for \(email) in \(log)") }
        return found
    }
}

// MARK: - Admin service (test-only)

final class AdminClient: @unchecked Sendable {
    private var cookie = ""
    private var csrf = ""
    private static let shared = SharedAdmin()

    /// One admin session per test process (admin login is limited to 5 per minute per IP).
    static func signIn() async throws -> AdminClient { try await shared.get() }

    fileprivate static func freshSignIn() async throws -> AdminClient {
        let admin = AdminClient()
        let email = IT.adminEmail
        let code = try await LoginCodes.newCode(email, log: "admin.log") {
            let r = try await rawRequest("POST", IT.admin.appendingPathComponent("auth/email/start"), json: ["email": email])
            XCTAssertEqual(r.status, 204, "admin login start: \(r.text)")
        }
        let r = try await rawRequest("POST", IT.admin.appendingPathComponent("auth/email/verify"),
                                     json: ["email": email, "code": code])
        XCTAssertEqual(r.status, 200, r.text)
        let setCookie = r.headers["set-cookie"] ?? ""
        admin.cookie = String(setCookie.split(separator: ";").first ?? "")
        admin.csrf = r.object["csrf_token"] as? String ?? ""
        return admin
    }

    func call(_ method: String, _ path: String, json: Any? = nil) async throws -> RawResponse {
        var headers = ["Cookie": cookie]
        if method != "GET" { headers["X-CSRF-Token"] = csrf }
        let url = URL(string: IT.admin.absoluteString + path)!
        return try await rawRequest(method, url, json: json, headers: headers)
    }

    func invite(_ emails: [String]) async throws {
        let r = try await call("POST", "/api/v1/invites", json: ["emails": emails, "note": "client integration", "send": false])
        XCTAssertTrue((200..<300).contains(r.status), "invite: \(r.text)")
    }

    func userID(_ email: String) async throws -> String {
        let q = email.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? email
        let r = try await call("GET", "/api/v1/users?query=\(q)")
        let items = r.object["items"] as? [[String: Any]] ?? []
        guard let id = items.first(where: { ($0["email"] as? String) == email })?["id"] as? String else {
            throw XCTSkip("user \(email) not found: \(r.text)")
        }
        return id
    }

    func runtime(_ key: String) async throws -> (value: [String: Any], version: Int) {
        let r = try await call("GET", "/api/v1/runtime/\(key)")
        return (r.object["value"] as? [String: Any] ?? [:], r.object["version"] as? Int ?? 0)
    }

    /// Changes one runtime section and returns a closure that restores the previous value.
    func setRuntime(_ key: String, _ mutate: (inout [String: Any]) -> Void) async throws -> () async throws -> Void {
        let current = try await runtime(key)
        var value = current.value
        mutate(&value)
        let r = try await call("PUT", "/api/v1/runtime/\(key)",
                               json: ["value": value, "note": "client integration", "expected_version": current.version, "confirm": key])
        XCTAssertTrue((200..<300).contains(r.status), "PUT runtime \(key): \(r.text)")
        let original = current.value
        return { [self] in
            let now = try await runtime(key)
            let r = try await call("PUT", "/api/v1/runtime/\(key)",
                                   json: ["value": original, "note": "client integration restore", "expected_version": now.version, "confirm": key])
            XCTAssertTrue((200..<300).contains(r.status), "restore runtime \(key): \(r.text)")
            // heytype-api reloads runtime settings every 5 s; let the restore arrive before the next test.
            try await Task.sleep(nanoseconds: 6_500_000_000)
        }
    }

    /// Saves a draft and publishes it; returns the new version.
    func publishLegal(_ kind: String, marker: String) async throws -> String {
        let md = "# 测试说明 \(marker)\n\n集成测试发布的新版本。"
        let d = try await call("PUT", "/api/v1/legal/\(kind)/draft", json: ["title": "说明 \(marker)", "content_markdown": md, "content": md])
        XCTAssertTrue((200..<300).contains(d.status), "draft: \(d.text)")
        let p = try await call("POST", "/api/v1/legal/\(kind)/publish", json: [String: Any]())
        XCTAssertTrue((200..<300).contains(p.status), "publish: \(p.text)")
        if let v = p.object["version"] as? String { return v }
        let app = try await rawRequest("GET", URL(string: IT.api!.absoluteString + "/v1/legal/\(kind)")!)
        return app.object["version"] as? String ?? ""
    }

    func disable(_ userID: String, email: String) async throws {
        let r = try await call("POST", "/api/v1/users/\(userID)/disable",
                               json: ["reason": "client integration", "confirm_email": email, "confirm": email])
        XCTAssertTrue((200..<300).contains(r.status), "disable: \(r.text)")
    }

    func enable(_ userID: String) async throws {
        let r = try await call("POST", "/api/v1/users/\(userID)/enable", json: [String: Any]())
        XCTAssertTrue((200..<300).contains(r.status), "enable: \(r.text)")
    }

    func setWeeklyTokens(_ userID: String, _ tokens: Int?) async throws {
        if let tokens {
            let r = try await call("PUT", "/api/v1/users/\(userID)/limits",
                                   json: ["weekly_tokens": tokens, "note": "client integration"])
            XCTAssertTrue((200..<300).contains(r.status), "limits: \(r.text)")
        } else {
            _ = try await call("DELETE", "/api/v1/users/\(userID)/limits")
        }
    }
}

private actor SharedAdmin {
    var admin: AdminClient?
    func get() async throws -> AdminClient {
        if let admin { return admin }
        let fresh = try await AdminClient.freshSignIn()
        admin = fresh
        return fresh
    }
}

// MARK: - Mock provider control

enum MockProvider {
    static func set(_ fields: [String: Any], provider: String = "all") async throws {
        guard let mock = IT.mock else { throw XCTSkip("HEYTYPE_IT_MOCK not set") }
        var body = fields
        body["provider"] = provider
        let r = try await rawRequest("POST", mock.appendingPathComponent("__mock/set"), json: body)
        XCTAssertEqual(r.status, 200, r.text)
    }

    static func reset() async throws {
        guard let mock = IT.mock else { return }
        _ = try await rawRequest("POST", mock.appendingPathComponent("__mock/reset"), json: [String: Any]())
    }

    static func requests() async throws -> [[String: Any]] {
        guard let mock = IT.mock else { throw XCTSkip("HEYTYPE_IT_MOCK not set") }
        let r = try await rawRequest("GET", mock.appendingPathComponent("__mock/requests"))
        return r.object["requests"] as? [[String: Any]] ?? []
    }
}

// MARK: - A simulated client device

final class TestDevice: @unchecked Sendable {
    let identity: DeviceIdentity
    let info: StaticDeviceInfo
    let dir: URL
    let tokens: InMemorySessionTokenStore
    let account: AccountSession
    let client: CloudClient
    let dictionary: DictionaryStore
    let history: MemoryHistoryStore
    let session: URLSession

    private static let counter = Counter()
    static func nextAddress() -> String {
        let n = counter.next()
        return "10.\(Int.random(in: 1...250)).\(n / 250 % 250).\(n % 250 + 1)"
    }

    /// The same account and device seen through another client version header.
    func client(clientHeader: String) -> CloudClient {
        CloudClient(transport: CloudTransport(baseURL: client.transport.baseURL, clientHeader: clientHeader,
                                              session: session, timeout: 30), account: account)
    }

    init(platform: String = itPrimaryPlatform, appVersion: String? = nil, name: String? = nil,
         tokens: InMemorySessionTokenStore = InMemorySessionTokenStore(), api: URL? = nil) throws {
        let base = try api ?? IT.requireServer()
        identity = DeviceIdentity()
        let version = appVersion ?? (platform == "ios" ? "0.2.0 (40)" : "0.7.0 (41)")
        info = StaticDeviceInfo(platform: platform, model: platform == "ios" ? "iPhone16,1" : "Mac15,3",
                                osVersion: platform == "ios" ? "18.2" : "15.2", appVersion: version,
                                defaultName: name ?? (platform == "ios" ? "测试 iPhone" : "测试 Mac"))
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("heytype-it-\(UUID().uuidString)")
        self.tokens = tokens
        // Each simulated device gets its own client address (the local heytype-api trusts loopback
        // as a proxy), so per-IP sign-in limits apply per device as they would in the field.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["X-Forwarded-For": Self.nextAddress()]
        session = URLSession(configuration: configuration)
        let transport = CloudTransport(baseURL: base, clientHeader: info.clientHeader, session: session, timeout: 30)
        let device = info.cloudDevice(identity)
        account = AccountSession(transport: transport, store: tokens, deviceInfo: { device })
        client = CloudClient(transport: transport, account: account)
        dictionary = DictionaryStore(url: dir.appendingPathComponent("Dictionary/terms.json"), deviceID: identity.id)
        history = MemoryHistoryStore()
    }

    deinit {
        if FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    @discardableResult
    func signIn(_ email: String) async throws -> SignInResult {
        let code = try await LoginCodes.newCode(email, log: "api.log") { try await account.startEmailSignIn(email) }
        return try await account.verify(email: email, code: code)
    }

    /// Signs in and accepts the given consents with the server's current texts.
    func signInAndConsent(_ email: String, _ kinds: [ConsentKind] = [.privacy, .cloudAudio]) async throws {
        try await signIn(email)
        for kind in kinds { try await consent(kind) }
    }

    func consent(_ kind: ConsentKind) async throws {
        let text = try await client.legal(kind)
        try await client.grantConsent(kind, version: text.version)
    }

    private var states: [String: SyncStateStore] = [:]
    private let statesLock = NSLock()

    /// One state store per account, as in the apps.
    func syncState() async throws -> SyncStateStore {
        guard let user = await account.account?.userID else { throw CloudClientError.signInRequired }
        return statesLock.withLock {
            if let existing = states[user] { return existing }
            let created = SyncStateStore(root: dir.appendingPathComponent("Sync"), userID: user)
            states[user] = created
            return created
        }
    }

    func dictionarySync() async throws -> DictionarySync {
        DictionarySync(client: client, store: dictionary, state: try await syncState())
    }

    func historySync() async throws -> HistorySync {
        HistorySync(client: client, store: history, state: try await syncState(), deviceID: identity.id)
    }

    func speech(cloudVocabulary: Bool = false, onOutcome: @escaping @Sendable (CloudChatOutcome) -> Void = { _ in }) -> CloudSpeechProvider {
        CloudSpeechProvider(client: client, timeout: 30, cloudVocabulary: { cloudVocabulary }, onOutcome: onOutcome)
    }

    func token() async throws -> String { try await account.validAccessToken() }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

/// In-memory platform history used by the sync tests.
actor MemoryHistoryStore: HistorySyncStore {
    var local: [HistoryEntry] = []
    var remote: [UUID: HistoryEntry] = [:]

    func addLocal(_ entry: HistoryEntry) { local.insert(entry, at: 0) }
    func removeLocal(_ id: UUID) { local.removeAll { $0.id == id } }
    func localEntries() async throws -> [HistoryEntry] { local }
    func saveRemote(_ entries: [HistoryEntry]) async throws { for e in entries { remote[e.id] = e } }
    func deleteRemote(_ ids: [UUID]) async throws { for id in ids { remote[id] = nil } }
    func removeAllRemote() async throws { remote = [:] }
    func remoteEntries() -> [HistoryEntry] { Array(remote.values) }
}

/// A 1-second 16 kHz mono WAV with a tone (the server only checks format and duration).
func testAudio(seconds: Double = 1) -> AudioRecording {
    let rate = 16_000, count = Int(Double(rate) * seconds)
    var pcm = Data(capacity: count * 2)
    for i in 0..<count {
        let sample = Int16(8000 * sin(2 * Double.pi * 220 * Double(i) / Double(rate)))
        withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
    }
    var wav = Data("RIFF".utf8)
    func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { wav.append(contentsOf: $0) } }
    func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { wav.append(contentsOf: $0) } }
    u32(36 + pcm.count); wav.append(contentsOf: Data("WAVEfmt ".utf8))
    u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
    wav.append(contentsOf: Data("data".utf8)); u32(pcm.count); wav.append(pcm)
    return AudioRecording(wav: wav, duration: seconds, hasSpeech: true)
}

func sampleEntry(_ text: String, device: UUID?, minutesAgo: Double = 1, route: ServiceRoute = .cloud) -> HistoryEntry {
    let date = Date().addingTimeInterval(-minutesAgo * 60)
    var entry = HistoryEntry(date: date, mode: .dictate, provider: .google, appName: "Notes", text: "",
                             audioDuration: 2.5, status: .processing, hasAudio: true)
    var attempt = HistoryAttempt(provider: .google, mode: .dictate, language: "zh-CN",
                                 models: ["gemini-3.8-flash"], text: text, status: .success)
    attempt.route = route
    attempt.date = date.addingTimeInterval(1.234)
    entry.append(attempt)
    entry.status = .success
    entry.deviceID = device
    return entry
}

// MARK: - SHA-256 (test-only; CryptoKit is unavailable on Linux CI)

enum SHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func hex(_ data: Data) -> String {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var bytes = [UInt8](data)
        let bitLength = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        for i in (0..<8).reversed() { bytes.append(UInt8((bitLength >> (UInt64(i) * 8)) & 0xff)) }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for chunk in stride(from: 0, to: bytes.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let j = chunk + i * 4
                w[i] = UInt32(bytes[j]) << 24 | UInt32(bytes[j + 1]) << 16 | UInt32(bytes[j + 2]) << 8 | UInt32(bytes[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        return h.map { String(format: "%08x", $0) }.joined()
    }
}
