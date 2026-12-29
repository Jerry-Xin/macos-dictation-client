import DictationContracts
import Foundation

/// An error response of the application API (`{"error": {...}}`).
public struct CloudAPIError: Error, Sendable, Equatable {
    public let status: Int
    public let code: String
    public let type: String?
    public let message: String?
    public let param: String?
    public let details: CloudErrorDetails?
    public let retryAfter: Int?

    public init(status: Int, code: String, type: String? = nil, message: String? = nil, param: String? = nil,
                details: CloudErrorDetails? = nil, retryAfter: Int? = nil) {
        self.status = status
        self.code = code
        self.type = type
        self.message = message
        self.param = param
        self.details = details
        self.retryAfter = retryAfter
    }

    /// A feature an administrator switched off (`403 forbidden` + `details.feature`).
    public var disabledFeature: CloudFeature? {
        guard status == 403, code == "forbidden", let feature = details?.feature else { return nil }
        return CloudFeature(rawValue: feature)
    }

    public var consentKind: ConsentKind? {
        guard code == "consent_required" else { return nil }
        return details?.kind.flatMap(ConsentKind.init(rawValue:)) ?? .privacy
    }
}

public enum CloudClientError: Error, Sendable, Equatable {
    case api(CloudAPIError)
    /// No session, or the refresh token was rejected.
    case signInRequired
    case network
    case timedOut
    case invalidResponse

    public var apiError: CloudAPIError? {
        if case .api(let error) = self { return error }
        return nil
    }

    public var code: String? { apiError?.code }
}

public enum CloudErrorMapping {
    /// Maps any HeyType Cloud failure to the error the dictation pipeline displays (Mac design 4.5).
    public static func dictationError(_ error: Error) -> Error {
        if error is CancellationError || error is NetworkBlockedError { return error }
        if let error = error as? DictationError { return error }
        guard let error = error as? CloudClientError else { return DictationError.invalidResponse }
        switch error {
        case .signInRequired: return DictationError.signInRequired
        case .network: return DictationError.networkUnavailable
        case .timedOut: return DictationError.requestTimedOut
        case .invalidResponse: return DictationError.invalidResponse
        case .api(let api): return dictationError(api)
        }
    }

    public static func dictationError(_ api: CloudAPIError) -> DictationError {
        switch (api.status, api.code) {
        case (_, "session_revoked"), (401, _): .signInRequired
        case (_, "quota_exceeded"): .cloudQuotaExceeded(resetsAt: api.details?.resetsAt.map(Date.init(cloudMillis:)))
        case (_, "daily_limit_reached"):
            .cloudUnavailable(period: api.details?.period.flatMap(CloudPausePeriod.init(rawValue:)) ?? .day,
                              resumesAt: api.details?.resetsAt.map(Date.init(cloudMillis:)))
        case (_, "account_disabled"): .accountDisabled
        case (_, "consent_required"): .consentRequired(kind: api.details?.kind ?? ConsentKind.privacy.rawValue)
        case (_, "upgrade_required"), (426, _): .upgradeRequired
        case (_, "no_speech"), (422, _): .noTranscript
        case (429, _): .rateLimited
        case (_, "provider_timeout"): .requestTimedOut
        case (502, _): .providerUnavailable(status: api.details?.status ?? 502)
        case (504, _): .requestTimedOut
        case (400, _), (403, _), (404, _), (409, _), (413, _): .invalidRequest
        default: .providerUnavailable(status: api.status)
        }
    }
}

/// Raw HTTP access to `heytype-api`. It never touches the admin service.
public struct CloudTransport: @unchecked Sendable {
    public let baseURL: URL
    /// `X-HeyType-Client`, e.g. `mac/0.7.0 (41)`.
    public let clientHeader: String
    public let session: URLSession
    public let timeout: TimeInterval
    /// Every request of the account, models, sync and clipboard passes this check.
    public let gate: NetworkGate

    public init(baseURL: URL, clientHeader: String, session: URLSession = .shared, timeout: TimeInterval = 30,
                gate: NetworkGate = .shared) {
        self.gate = gate
        self.baseURL = baseURL
        self.clientHeader = clientHeader
        self.session = session
        self.timeout = timeout
    }

    private static let strictQueryAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    public func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = base + path
        if !query.isEmpty {
            components.percentEncodedQuery = query.map { item in
                let name = item.name.addingPercentEncoding(withAllowedCharacters: Self.strictQueryAllowed) ?? item.name
                guard let value = item.value else { return name }
                let encoded = value.addingPercentEncoding(withAllowedCharacters: Self.strictQueryAllowed) ?? value
                return "\(name)=\(encoded)"
            }.joined(separator: "&")
        }
        return components.url!
    }

    public func send(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil, bearer: String? = nil,
        headers: [String: String] = [:], timeout: TimeInterval? = nil
    ) async throws -> Data {
        let request = request(method, path, query: query, body: body, bearer: bearer, headers: headers, timeout: timeout)
        let (data, response) = try await perform { try await session.data(for: request) }
        try Self.checkStatus(response, data)
        return data
    }

    /// Calls `onChunk` with pieces of a successful response as they arrive.
    public func stream(
        _ method: String, _ path: String, body: Data? = nil, bearer: String? = nil,
        headers: [String: String] = [:], timeout: TimeInterval? = nil, onChunk: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        let request = request(method, path, body: body, bearer: bearer, headers: headers, timeout: timeout)
        let (bytes, response) = try await perform { try await session.bytes(for: request) }
        defer { bytes.task.cancel() }
        let succeeded = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        // `perform` maps transport errors; errors thrown by `onChunk` pass through unchanged.
        var iterator = bytes.makeAsyncIterator()
        var buffer = Data()
        while true {
            let byte: UInt8?
            do { byte = try await iterator.next() } catch { throw Self.transportError(error) }
            guard let byte else { break }
            buffer.append(byte)
            if succeeded, byte == 10 {
                try gate.check()
                try onChunk(buffer)
                buffer.removeAll(keepingCapacity: true)
            } else if buffer.count > 1_048_576 {
                throw CloudClientError.invalidResponse
            }
        }
        try Self.checkStatus(response, buffer)
        if !buffer.isEmpty { try onChunk(buffer) }
    }

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Data?, bearer: String?,
                         headers: [String: String], timeout: TimeInterval?) -> URLRequest {
        var request = URLRequest(url: url(path, query: query), timeoutInterval: timeout ?? self.timeout)
        request.httpMethod = method
        request.setValue(clientHeader, forHTTPHeaderField: "X-HeyType-Client")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private func perform<T>(_ operation: () async throws -> T) async throws -> T {
        try gate.check()
        do { return try await operation() } catch { throw Self.transportError(error) }
    }

    private static func transportError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        guard let error = error as? URLError else { return CloudClientError.network }
        if error.code == .cancelled, Task.isCancelled { return CancellationError() }
        return error.code == .timedOut ? CloudClientError.timedOut : CloudClientError.network
    }

    private static func checkStatus(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw CloudClientError.invalidResponse }
        guard !(200..<300).contains(http.statusCode) else { return }
        let body = try? CloudJSON.decoder().decode(CloudErrorEnvelope.self, from: data).error
        let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
        throw CloudClientError.api(CloudAPIError(
            status: http.statusCode, code: body?.code ?? "http_\(http.statusCode)", type: body?.type,
            message: body?.message, param: body?.param, details: body?.details, retryAfter: retry))
    }
}

/// Authenticated application API. Adds the access token, refreshes it on `401` and retries once.
public final class CloudClient: Sendable {
    public let transport: CloudTransport
    public let account: AccountSession

    public init(transport: CloudTransport, account: AccountSession) {
        self.transport = transport
        self.account = account
    }

    // MARK: Core

    /// Sends an authenticated request. `token` lets a caller reuse the credential it already resolved.
    public func send(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil,
        headers: [String: String] = [:], timeout: TimeInterval? = nil, token: String? = nil
    ) async throws -> Data {
        try await authorized(token) { bearer in
            try await self.transport.send(method, path, query: query, body: body, bearer: bearer,
                                          headers: headers, timeout: timeout)
        }
    }

    /// The streaming variant of `send`. A `401` can only happen before the first chunk.
    public func stream(
        _ method: String, _ path: String, body: Data? = nil, headers: [String: String] = [:],
        timeout: TimeInterval? = nil, token: String? = nil, onChunk: @escaping @Sendable (Data) throws -> Void
    ) async throws {
        try await authorized(token) { bearer in
            try await self.transport.stream(method, path, body: body, bearer: bearer, headers: headers,
                                            timeout: timeout, onChunk: onChunk)
        }
    }

    private func authorized<T: Sendable>(_ token: String?, _ operation: (String) async throws -> T) async throws -> T {
        let first: String
        if let token { first = token } else { first = try await account.validAccessToken() }
        do {
            return try await checked { try await operation(first) }
        } catch CloudClientError.api(let error) where error.status == 401 && error.code != "session_revoked" {
            // An expired or invalid access token: refresh once and retry.
            let fresh = try await account.validAccessToken(after: first)
            do {
                return try await checked { try await operation(fresh) }
            } catch CloudClientError.api(let again) where again.status == 401 {
                await account.end(again.code == "session_revoked" ? .revoked : .expired)
                throw CloudClientError.signInRequired
            }
        }
    }

    /// Ends the local session for responses that revoke it, whatever the endpoint.
    private func checked<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch CloudClientError.api(let error) where error.code == "session_revoked" {
            await account.end(.revoked)
            throw CloudClientError.signInRequired
        } catch CloudClientError.api(let error) where error.code == "account_disabled" {
            await account.end(.disabled)
            throw CloudClientError.api(error)
        }
    }

    func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try CloudJSON.decoder().decode(type, from: data) } catch { throw CloudClientError.invalidResponse }
    }

    func json<T: Encodable>(_ value: T) throws -> Data { try CloudJSON.encoder().encode(value) }

    // MARK: Config, account and consents

    public func config() async throws -> CloudConfig {
        try decode(CloudConfig.self, try await send("GET", "/v1/config"))
    }

    public func me() async throws -> MeResponse {
        try decode(MeResponse.self, try await send("GET", "/v1/me"))
    }

    /// `GET /v1/legal/{kind}` does not require a session.
    public func legal(_ kind: ConsentKind) async throws -> LegalText {
        try decode(LegalText.self, try await transport.send("GET", "/v1/legal/\(kind.rawValue)"))
    }

    /// Records consent to `version`. A `409 conflict` means the text changed: fetch it again and re-ask.
    @discardableResult
    public func grantConsent(_ kind: ConsentKind, version: String) async throws -> ConsentReceipt {
        let data = try await send("POST", "/v1/consents", body: try json(ConsentRequest(kind: kind.rawValue, version: version)))
        await account.recordConsent(kind, version: version)
        return try decode(ConsentReceipt.self, data)
    }

    public func withdrawConsent(_ kind: ConsentKind) async throws {
        _ = try await send("DELETE", "/v1/consents/\(kind.rawValue)")
        await account.recordConsent(kind, version: nil)
        if kind == .historySync { await account.setHistorySync(false) }
    }

    public func usage(_ period: UsagePeriod, from: String? = nil, to: String? = nil) async throws -> UsageReport {
        var query = [URLQueryItem(name: "period", value: period.rawValue)]
        if let from { query.append(URLQueryItem(name: "from", value: from)) }
        if let to { query.append(URLQueryItem(name: "to", value: to)) }
        return try decode(UsageReport.self, try await send("GET", "/v1/me/usage", query: query))
    }

    /// Deletes the account (`{"confirm":"DELETE"}`) and ends the local session.
    public func deleteAccount() async throws {
        _ = try await send("DELETE", "/v1/me", body: try json(DeleteAccountRequest(confirm: "DELETE")))
        await account.end(.deleted)
    }

    // MARK: Devices

    public func devices() async throws -> [CloudDevice] {
        try decode(DeviceList.self, try await send("GET", "/v1/devices")).all
    }

    public func renameDevice(_ id: String, to name: String) async throws {
        _ = try await send("PATCH", "/v1/devices/\(id)", body: try json(DeviceRename(name: name)))
    }

    public func removeDevice(_ id: String, deleteHistory: Bool) async throws {
        _ = try await send("DELETE", "/v1/devices/\(id)",
                           query: [URLQueryItem(name: "delete_history", value: deleteHistory ? "true" : "false")])
    }

    /// Turning history sync off deletes this device's cloud history on the server.
    public func setHistorySync(_ enabled: Bool) async throws {
        _ = try await send("PUT", "/v1/devices/current/history-sync", body: try json(HistorySyncToggle(enabled: enabled)))
        await account.setHistorySync(enabled)
    }

    // MARK: Models

    public func chat(_ body: ChatRequest, idempotencyKey: String, token: String? = nil,
                     timeout: TimeInterval? = nil) async throws -> ChatResponse {
        let data = try await send("POST", "/v1/chat/completions", body: try json(body),
                                  headers: ["Idempotency-Key": idempotencyKey], timeout: timeout, token: token)
        return try decode(ChatResponse.self, data)
    }

    // MARK: Sync

    public func pull<Change: Decodable & Sendable>(
        _ kind: String, cursor: Int64, limit: Int = 500, as type: Change.Type
    ) async throws -> SyncPage<Change> {
        let query = [URLQueryItem(name: "cursor", value: String(cursor)), URLQueryItem(name: "limit", value: String(limit))]
        return try decode(SyncPage<Change>.self, try await send("GET", "/v1/sync/\(kind)", query: query))
    }

    public func push<Change: Encodable, Result: Decodable & Sendable>(
        _ kind: String, _ changes: [Change], result: Result.Type
    ) async throws -> SyncPushResponse<Result> {
        let data = try await send("POST", "/v1/sync/\(kind)", body: try json(SyncPushBody(changes: changes)))
        return try decode(SyncPushResponse<Result>.self, data)
    }
}
