import Foundation

/// What survives a restart: the refresh token and an account summary. Never the access token.
public struct StoredSession: Codable, Sendable, Equatable {
    public var userID: String
    public var email: String
    public var deviceID: String
    public var refreshToken: String
    public var refreshExpiresAt: Int64
    /// Consent versions this account has accepted (`kind → version`).
    public var consents: [String: String]
    public var historySync: Bool

    public init(userID: String, email: String, deviceID: String, refreshToken: String, refreshExpiresAt: Int64,
                consents: [String: String] = [:], historySync: Bool = false) {
        self.userID = userID
        self.email = email
        self.deviceID = deviceID
        self.refreshToken = refreshToken
        self.refreshExpiresAt = refreshExpiresAt
        self.consents = consents
        self.historySync = historySync
    }
}

/// Platform storage for `StoredSession`: the encrypted credential vault on Mac, the Keychain on iOS.
public protocol SessionTokenStore: Sendable {
    func load() throws -> StoredSession?
    func save(_ session: StoredSession) throws
    func clear() throws
}

public final class InMemorySessionTokenStore: SessionTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: StoredSession?
    public init(_ value: StoredSession? = nil) { self.value = value }
    public func load() throws -> StoredSession? { lock.withLock { value } }
    public func save(_ session: StoredSession) throws { lock.withLock { value = session } }
    public func clear() throws { lock.withLock { value = nil } }
}

/// Public, token-free view of the signed-in account.
public struct AccountSummary: Sendable, Equatable {
    public let userID: String
    public let email: String
    public let deviceID: String
    public let consents: [String: String]
    public let historySync: Bool

    init(_ stored: StoredSession) {
        userID = stored.userID
        email = stored.email
        deviceID = stored.deviceID
        consents = stored.consents
        historySync = stored.historySync
    }

    public func consentVersion(_ kind: ConsentKind) -> String? { consents[kind.rawValue] }
}

public enum SignOutReason: String, Sendable {
    /// The user signed out.
    case user
    /// `session_revoked`: device removed, refresh token reused, or revoked by an administrator.
    case revoked
    /// `account_disabled`.
    case disabled
    /// The refresh token expired or was rejected.
    case expired
    /// The account was deleted.
    case deleted
}

public enum AccountEvent: Sendable, Equatable {
    case signedIn(AccountSummary, isNewUser: Bool)
    case updated(AccountSummary)
    case signedOut(SignOutReason)
}

public struct SignInResult: Sendable {
    public let account: AccountSummary
    public let isNewUser: Bool
}

/// Email-code sign-in, token refresh (with rotation), sign-out.
public actor AccountSession {
    private let transport: CloudTransport
    private let store: SessionTokenStore
    private let deviceInfo: @Sendable () -> CloudDeviceInfo
    private let now: @Sendable () -> Date
    private var stored: StoredSession?
    private var needsPersist = false
    private var accessToken: String?
    private var accessExpiresAt: Int64 = 0
    private var refreshing: Task<String, Error>?
    private var observers: [UUID: @Sendable (AccountEvent) -> Void] = [:]

    public init(transport: CloudTransport, store: SessionTokenStore,
                deviceInfo: @escaping @Sendable () -> CloudDeviceInfo,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.store = store
        self.deviceInfo = deviceInfo
        self.now = now
        stored = try? store.load()
    }

    public var account: AccountSummary? { stored.map(AccountSummary.init) }
    public var isSignedIn: Bool { stored != nil }

    @discardableResult
    public func observe(_ handler: @escaping @Sendable (AccountEvent) -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        return id
    }

    public func removeObserver(_ id: UUID) { observers[id] = nil }

    private func emit(_ event: AccountEvent) {
        for handler in observers.values { handler(event) }
    }

    // MARK: Sign-in

    /// Sends a code. `403 invite_required` means the address is not on the invitation list.
    public func startEmailSignIn(_ email: String) async throws {
        let body = try CloudJSON.encoder().encode(EmailStartRequest(email: Self.normalize(email)))
        _ = try await transport.send("POST", "/v1/auth/email/start", body: body)
    }

    public func verify(email: String, code: String) async throws -> SignInResult {
        let device = deviceInfo()
        let request = EmailVerifyRequest(email: Self.normalize(email),
                                         code: code.trimmingCharacters(in: .whitespacesAndNewlines), device: device)
        let data = try await transport.send("POST", "/v1/auth/email/verify", body: try CloudJSON.encoder().encode(request))
        guard let tokens = try? CloudJSON.decoder().decode(TokenResponse.self, from: data), let user = tokens.user else {
            throw CloudClientError.invalidResponse
        }
        var consents: [String: String] = [:]
        for (kind, version) in tokens.consents ?? [:] { if let version { consents[kind] = version } }
        let session = StoredSession(userID: user.id, email: user.email, deviceID: tokens.device?.id ?? device.id,
                                    refreshToken: tokens.refreshToken, refreshExpiresAt: tokens.refreshExpiresAt,
                                    consents: consents, historySync: tokens.device?.historySync ?? false)
        try store.save(session)
        stored = session
        needsPersist = false
        accessToken = tokens.accessToken
        accessExpiresAt = tokens.accessExpiresAt
        let summary = AccountSummary(session)
        emit(.signedIn(summary, isNewUser: tokens.isNewUser ?? false))
        return SignInResult(account: summary, isNewUser: tokens.isNewUser ?? false)
    }

    static func normalize(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: Tokens

    /// A usable access token, refreshing it when it expires within a minute.
    public func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        guard stored != nil else { throw CloudClientError.signInRequired }
        flushPendingSave()
        if !forceRefresh, let accessToken, accessExpiresAt - now().cloudMillis > 60_000 { return accessToken }
        return try await refresh()
    }

    /// Refreshes unless another caller already replaced `rejected`.
    public func validAccessToken(after rejected: String) async throws -> String {
        flushPendingSave()
        if let accessToken, accessToken != rejected, accessExpiresAt > now().cloudMillis { return accessToken }
        return try await refresh()
    }

    private func refresh() async throws -> String {
        if let refreshing { return try await refreshing.value }
        guard let session = stored else { throw CloudClientError.signInRequired }
        let task = Task { () throws -> String in
            let body = try CloudJSON.encoder().encode(RefreshRequest(refreshToken: session.refreshToken))
            let data = try await transport.send("POST", "/v1/auth/refresh", body: body)
            guard let tokens = try? CloudJSON.decoder().decode(TokenResponse.self, from: data) else {
                throw CloudClientError.invalidResponse
            }
            self.rotated(tokens, from: session.refreshToken)
            return tokens.accessToken
        }
        refreshing = task
        defer { refreshing = nil }
        do {
            return try await task.value
        } catch CloudClientError.api(let error) where error.code == "account_disabled" {
            end(.disabled)
            throw CloudClientError.api(error)
        } catch CloudClientError.api(let error) where error.status == 401 {
            end(error.code == "session_revoked" ? .revoked : .expired)
            throw CloudClientError.signInRequired
        }
    }

    /// Updates in-memory tokens immediately so a rotated refresh token is never lost if disk/Keychain
    /// storage is temporarily unavailable (e.g. while the screen is locked), then persists best-effort.
    private func rotated(_ tokens: TokenResponse, from old: String) {
        guard var session = stored, session.refreshToken == old else { return }
        session.refreshToken = tokens.refreshToken
        session.refreshExpiresAt = tokens.refreshExpiresAt
        stored = session
        accessToken = tokens.accessToken
        accessExpiresAt = tokens.accessExpiresAt
        saveBestEffort(session)
    }

    private func saveBestEffort(_ session: StoredSession) {
        do {
            try store.save(session)
            needsPersist = false
        } catch {
            needsPersist = true
        }
    }

    /// Retries persisting the current in-memory session when an earlier save failed (or when `force`
    /// is set to migrate an existing session entry to the latest storage protection policy).
    @discardableResult
    public func flushPendingSave(force: Bool = false) -> Bool {
        guard (needsPersist || force), let session = stored else { return false }
        saveBestEffort(session)
        return !needsPersist
    }

    /// Whether an in-memory session rotation/update is still waiting to be written to `store`.
    public var hasPendingSave: Bool { needsPersist }

    /// Test hook: replaces the in-memory access token (e.g. with one the server will reject).
    func setAccessTokenForTesting(_ token: String, expiresAt: Int64) {
        accessToken = token
        accessExpiresAt = expiresAt
    }

    /// Test hook and recovery path: forget the in-memory access token.
    public func dropAccessToken() {
        accessToken = nil
        accessExpiresAt = 0
    }

    /// Reloads session state from `store` (used after activating an approved temporary pairing session).
    public func reloadFromStore(initialAccessToken: (token: String, expiresAt: Int64)? = nil) {
        stored = try? store.load()
        needsPersist = false
        accessToken = initialAccessToken?.token
        accessExpiresAt = initialAccessToken?.expiresAt ?? 0
        if let stored {
            emit(.signedIn(AccountSummary(stored), isNewUser: false))
        }
    }

    // MARK: Sign-out

    /// Revokes the server session (best effort) and clears the local one.
    public func signOut() async {
        if let accessToken = try? await validAccessToken() {
            _ = try? await transport.send("POST", "/v1/auth/logout", bearer: accessToken)
        }
        end(.user)
    }

    /// Clears the local session after the server ended it, or after `signOut`.
    public func end(_ reason: SignOutReason) {
        guard stored != nil else { return }
        try? store.clear()
        stored = nil
        needsPersist = false
        accessToken = nil
        accessExpiresAt = 0
        emit(.signedOut(reason))
    }

    // MARK: Account state

    public func recordConsent(_ kind: ConsentKind, version: String?) {
        guard var session = stored else { return }
        session.consents[kind.rawValue] = version
        persist(session)
    }

    public func setHistorySync(_ enabled: Bool) {
        guard var session = stored, session.historySync != enabled else { return }
        session.historySync = enabled
        persist(session)
    }

    /// Applies `/v1/me` (consents, this device's history sync flag).
    public func apply(_ me: MeResponse) {
        guard var session = stored else { return }
        if let consents = me.consents {
            var accepted: [String: String] = [:]
            for (kind, state) in consents { if let version = state?.version { accepted[kind] = version } }
            session.consents = accepted
        }
        if let historySync = me.device?.historySync { session.historySync = historySync }
        persist(session)
    }

    private func persist(_ session: StoredSession) {
        let changed = session != stored
        guard changed || needsPersist else { return }
        stored = session
        saveBestEffort(session)
        if changed {
            emit(.updated(AccountSummary(session)))
        }
    }
}
