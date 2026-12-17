import DictationContracts
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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
        if error is CancellationError { return error }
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

    public init(baseURL: URL, clientHeader: String, session: URLSession = .shared, timeout: TimeInterval = 30) {
        self.baseURL = baseURL
        self.clientHeader = clientHeader
        self.session = session
        self.timeout = timeout
    }

    public func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        let base = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = base + path
        if !query.isEmpty { components.queryItems = query }
        return components.url!
    }

    public func send(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil, bearer: String? = nil,
        headers: [String: String] = [:], timeout: TimeInterval? = nil
    ) async throws -> Data {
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
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            if error.code == .cancelled, Task.isCancelled { throw CancellationError() }
            throw error.code == .timedOut ? CloudClientError.timedOut : CloudClientError.network
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CloudClientError.network
        }
        guard let http = response as? HTTPURLResponse else { throw CloudClientError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let body = try? CloudJSON.decoder().decode(CloudErrorEnvelope.self, from: data).error
            let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
            throw CloudClientError.api(CloudAPIError(
                status: http.statusCode, code: body?.code ?? "http_\(http.statusCode)", type: body?.type,
                message: body?.message, param: body?.param, details: body?.details, retryAfter: retry))
        }
        return data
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
        let first: String
        if let token { first = token } else { first = try await account.validAccessToken() }
        do {
            return try await checked {
                try await transport.send(method, path, query: query, body: body, bearer: first,
                                         headers: headers, timeout: timeout)
            }
        } catch CloudClientError.api(let error) where error.status == 401 && error.code != "session_revoked" {
            // An expired or invalid access token: refresh once and retry.
            let fresh = try await account.validAccessToken(after: first)
            do {
                return try await checked {
                    try await transport.send(method, path, query: query, body: body, bearer: fresh,
                                             headers: headers, timeout: timeout)
                }
            } catch CloudClientError.api(let again) where again.status == 401 {
                await account.end(again.code == "session_revoked" ? .revoked : .expired)
                throw CloudClientError.signInRequired
            }
        }
    }

    /// Ends the local session for responses that revoke it, whatever the endpoint.
    private func checked(_ operation: () async throws -> Data) async throws -> Data {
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
