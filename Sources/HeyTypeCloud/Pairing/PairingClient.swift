import DictationContracts
import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

public enum PairingStatus: String, Codable, Sendable, Equatable {
    case open
    case claimed
    case nonced
    case revealed
    case approved
    case rejected
    case expired
}

public struct PairingCodeResponse: Decodable, Sendable, Equatable {
    public let pairingId: String
    public let code: String
    public let status: PairingStatus?
    public let expiresAt: Int64
}

public struct PairingClaimResponse: Decodable, Sendable, Equatable {
    public let pairingId: String
    public let claimToken: String
    public let issuerPub: String
    public let status: PairingStatus?
    public let expiresAt: Int64
}

public struct PairingStatusResponse: Decodable, Sendable {
    public let pairingId: String?
    public let status: PairingStatus
    public let expiresAt: Int64
    public let deviceName: String?
    public let platform: String?
    public let issuerPub: String?
    public let issuerNonce: String?
    public let claimerCommit: String?
    public let claimerPub: String?
    public let claimerNonce: String?
    public let userId: String?
    public let deviceId: String?
    public let session: TokenResponse?
}

private struct PairingCodeRequest: Encodable {
    let issuerPub: String
}

private struct PairingClaimRequest: Encodable {
    let code: String
    let claimerCommit: String
    let deviceName: String
    let platform: String
}

private struct PairingNonceRequest: Encodable {
    let issuerNonce: String
}

private struct PairingRevealRequest: Encodable {
    let claimerPub: String
    let claimerNonce: String
}

/// API client for `/v1/pairing` covering both Issuer (signed-in phone) and Claimer (unauthenticated desktop)
/// roles (`CONTRACT-P1P2.md` §3 & `server-wire.md` §3).
public struct PairingClient: Sendable {
    public static let claimTokenHeader = "X-HeyType-Claim-Token"

    public let transport: CloudTransport
    /// Present for issuer calls (phone); `nil` is allowed for desktop claimer calls before sign-in.
    public let client: CloudClient?

    public init(client: CloudClient) {
        self.transport = client.transport
        self.client = client
    }

    public init(transport: CloudTransport) {
        self.transport = transport
        self.client = nil
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try CloudJSON.decoder().decode(type, from: data) } catch { throw CloudClientError.invalidResponse }
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        try CloudJSON.encoder().encode(value)
    }

    // MARK: - Issuer (Phone, authenticated)

    public func createCode(issuerPub: Data) async throws -> PairingCodeResponse {
        guard let client else { throw CloudClientError.signInRequired }
        guard issuerPub.count == PairingCrypto.fieldByteCount else { throw PairingCryptoError.invalidKeyLength }
        let data = try await client.send(
            "POST",
            "/v1/pairing/code",
            body: try encode(PairingCodeRequest(issuerPub: issuerPub.base64EncodedString()))
        )
        return try decode(PairingCodeResponse.self, data)
    }

    public func issuerStatus(pairingID: String) async throws -> PairingStatusResponse {
        guard let client else { throw CloudClientError.signInRequired }
        let data = try await client.send("GET", "/v1/pairing/\(pairingID.lowercased())")
        return try decode(PairingStatusResponse.self, data)
    }

    public func submitNonce(pairingID: String, issuerNonce: Data) async throws -> PairingStatusResponse {
        guard let client else { throw CloudClientError.signInRequired }
        guard issuerNonce.count == PairingCrypto.fieldByteCount else { throw PairingCryptoError.invalidNonceLength }
        let data = try await client.send(
            "POST",
            "/v1/pairing/\(pairingID.lowercased())/nonce",
            body: try encode(PairingNonceRequest(issuerNonce: issuerNonce.base64EncodedString()))
        )
        return try decode(PairingStatusResponse.self, data)
    }

    public func approve(pairingID: String) async throws -> PairingStatusResponse {
        guard let client else { throw CloudClientError.signInRequired }
        let data = try await client.send(
            "POST",
            "/v1/pairing/\(pairingID.lowercased())/approve",
            body: Data("{}".utf8)
        )
        return try decode(PairingStatusResponse.self, data)
    }

    public func reject(pairingID: String) async throws -> PairingStatusResponse {
        guard let client else { throw CloudClientError.signInRequired }
        let data = try await client.send(
            "POST",
            "/v1/pairing/\(pairingID.lowercased())/reject",
            body: Data("{}".utf8)
        )
        return try decode(PairingStatusResponse.self, data)
    }

    // MARK: - Claimer (Desktop, unauthenticated + X-HeyType-Claim-Token)

    public func claim(
        code: String,
        claimerCommit: Data,
        deviceName: String,
        platform: String
    ) async throws -> PairingClaimResponse {
        guard claimerCommit.count == PairingCrypto.fieldByteCount else { throw PairingCryptoError.invalidNonceLength }
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = PairingClaimRequest(
            code: cleanCode,
            claimerCommit: claimerCommit.base64EncodedString(),
            deviceName: String(deviceName.prefix(40)),
            platform: platform
        )
        let data = try await transport.send("POST", "/v1/pairing/claim", body: try encode(body))
        return try decode(PairingClaimResponse.self, data)
    }

    public func claimerStatus(pairingID: String, claimToken: String) async throws -> PairingStatusResponse {
        let data = try await transport.send(
            "GET",
            "/v1/pairing/\(pairingID.lowercased())",
            headers: [Self.claimTokenHeader: claimToken]
        )
        return try decode(PairingStatusResponse.self, data)
    }

    public func reveal(
        pairingID: String,
        claimToken: String,
        claimerPub: Data,
        claimerNonce: Data
    ) async throws -> PairingStatusResponse {
        guard claimerPub.count == PairingCrypto.fieldByteCount else { throw PairingCryptoError.invalidKeyLength }
        guard claimerNonce.count == PairingCrypto.fieldByteCount else { throw PairingCryptoError.invalidNonceLength }
        let body = PairingRevealRequest(
            claimerPub: claimerPub.base64EncodedString(),
            claimerNonce: claimerNonce.base64EncodedString()
        )
        let data = try await transport.send(
            "POST",
            "/v1/pairing/\(pairingID.lowercased())/reveal",
            body: try encode(body),
            headers: [Self.claimTokenHeader: claimToken]
        )
        return try decode(PairingStatusResponse.self, data)
    }
}

// MARK: - Stateful Commit-Reveal Flows & Isolated Temporary Session

/// Phone-side stateful issuer session that enforces one-shot nonce submission, locks the first observed
/// `claimer_commit`, and verifies the revealed key+nonce locally before returning the SAS & pairing key.
public actor PairingIssuerFlow {
    private let api: PairingClient
    private let keyPair: PairingKeyPair
    private let issuerNonce: Data
    public nonisolated let pairingID: String
    public nonisolated let code: String
    public nonisolated let expiresAt: Int64

    private var lockedCommit: Data?
    private var nonceSubmitted = false
    public private(set) var derived: PairingDerivedMaterial?
    public private(set) var peerDeviceName: String?
    public private(set) var peerPlatform: String?

    public static func start(
        api: PairingClient,
        keyPair: PairingKeyPair = PairingKeyPair(),
        issuerNonce: Data = PairingCrypto.generateNonce()
    ) async throws -> PairingIssuerFlow {
        let created = try await api.createCode(issuerPub: keyPair.publicKey)
        return PairingIssuerFlow(
            api: api,
            keyPair: keyPair,
            issuerNonce: issuerNonce,
            pairingID: created.pairingId.lowercased(),
            code: created.code,
            expiresAt: created.expiresAt
        )
    }

    init(api: PairingClient, keyPair: PairingKeyPair, issuerNonce: Data, pairingID: String, code: String, expiresAt: Int64) {
        self.api = api
        self.keyPair = keyPair
        self.issuerNonce = issuerNonce
        self.pairingID = pairingID
        self.code = code
        self.expiresAt = expiresAt
    }

    /// Advances one polling step: submits `issuerNonce` at most once when `claimed`, verifies commit when `revealed`.
    public func advance() async throws -> PairingStatusResponse {
        var status = try await api.issuerStatus(pairingID: pairingID)
        peerDeviceName = status.deviceName ?? peerDeviceName
        peerPlatform = status.platform ?? peerPlatform

        if status.status == .claimed || status.status == .nonced || status.status == .revealed {
            if let commitB64 = status.claimerCommit, let commit = Data(base64Encoded: commitB64),
               commit.count == PairingCrypto.fieldByteCount {
                if lockedCommit == nil {
                    lockedCommit = commit
                }
                // CONTRACT-P1P2.md §3.3: submit nonce at most once and ignore any later changed commit!
                if !nonceSubmitted, status.status == .claimed, commit == lockedCommit {
                    nonceSubmitted = true
                    status = try await api.submitNonce(pairingID: pairingID, issuerNonce: issuerNonce)
                }
            }
        }

        if status.status == .revealed, derived == nil {
            guard let expectedCommit = lockedCommit,
                  let pubB64 = status.claimerPub, let claimerPub = Data(base64Encoded: pubB64),
                  let nonceB64 = status.claimerNonce, let claimerNonce = Data(base64Encoded: nonceB64) else {
                throw PairingCryptoError.commitMismatch
            }
            guard try PairingCrypto.verifyCommit(expectedCommit, claimerPub: claimerPub, claimerNonce: claimerNonce) else {
                throw PairingCryptoError.commitMismatch
            }
            derived = try PairingCrypto.derive(
                privateKey: keyPair.privateKey,
                peerPublicKey: claimerPub,
                issuerPub: keyPair.publicKey,
                claimerPub: claimerPub,
                issuerNonce: issuerNonce,
                claimerNonce: claimerNonce
            )
        }
        return status
    }

    public func approve() async throws -> PairingStatusResponse {
        guard derived != nil else { throw PairingCryptoError.commitMismatch }
        return try await api.approve(pairingID: pairingID)
    }

    public func reject() async throws -> PairingStatusResponse {
        try await api.reject(pairingID: pairingID)
    }
}

/// Desktop-side stateful claimer session that commits first, reveals only after receiving `issuer_nonce`,
/// derives the SAS & pairing key, and captures the one-time `clipboard_only` temporary session upon approval.
public actor PairingClaimerFlow {
    private let api: PairingClient
    private let keyPair: PairingKeyPair
    private let claimerNonce: Data
    private let issuerPub: Data
    public nonisolated let pairingID: String
    public nonisolated let claimToken: String
    public nonisolated let expiresAt: Int64

    private var revealed = false
    public private(set) var derived: PairingDerivedMaterial?
    public private(set) var approvedSession: StoredTemporaryPairing?
    public private(set) var initialAccessToken: (token: String, expiresAt: Int64)?

    public static func claim(
        api: PairingClient,
        code: String,
        deviceName: String,
        platform: String,
        keyPair: PairingKeyPair = PairingKeyPair(),
        claimerNonce: Data = PairingCrypto.generateNonce()
    ) async throws -> PairingClaimerFlow {
        let commit = try PairingCrypto.claimerCommit(claimerPub: keyPair.publicKey, claimerNonce: claimerNonce)
        let claimed = try await api.claim(code: code, claimerCommit: commit, deviceName: deviceName, platform: platform)
        guard let issuerPub = Data(base64Encoded: claimed.issuerPub),
              issuerPub.count == PairingCrypto.fieldByteCount else {
            throw PairingCryptoError.invalidPublicKey
        }
        return PairingClaimerFlow(
            api: api,
            keyPair: keyPair,
            claimerNonce: claimerNonce,
            issuerPub: issuerPub,
            pairingID: claimed.pairingId.lowercased(),
            claimToken: claimed.claimToken,
            expiresAt: claimed.expiresAt
        )
    }

    init(
        api: PairingClient,
        keyPair: PairingKeyPair,
        claimerNonce: Data,
        issuerPub: Data,
        pairingID: String,
        claimToken: String,
        expiresAt: Int64
    ) {
        self.api = api
        self.keyPair = keyPair
        self.claimerNonce = claimerNonce
        self.issuerPub = issuerPub
        self.pairingID = pairingID
        self.claimToken = claimToken
        self.expiresAt = expiresAt
    }

    /// Advances one polling step: reveals key+nonce once `issuer_nonce` arrives, and captures the one-time token on `approved`.
    public func advance() async throws -> PairingStatusResponse {
        var status = try await api.claimerStatus(pairingID: pairingID, claimToken: claimToken)

        if (status.status == .nonced || status.status == .revealed || status.status == .approved), derived == nil {
            if let nonceB64 = status.issuerNonce, let issuerNonce = Data(base64Encoded: nonceB64),
               issuerNonce.count == PairingCrypto.fieldByteCount {
                derived = try PairingCrypto.derive(
                    privateKey: keyPair.privateKey,
                    peerPublicKey: issuerPub,
                    issuerPub: issuerPub,
                    claimerPub: keyPair.publicKey,
                    issuerNonce: issuerNonce,
                    claimerNonce: claimerNonce
                )
            }
        }

        if status.status == .nonced, !revealed {
            revealed = true
            status = try await api.reveal(
                pairingID: pairingID,
                claimToken: claimToken,
                claimerPub: keyPair.publicKey,
                claimerNonce: claimerNonce
            )
        }

        if status.status == .approved, approvedSession == nil,
           let derived,
           let tokens = status.session {
            let uid = status.userId ?? tokens.user?.id ?? ""
            let did = status.deviceId ?? tokens.device?.id ?? ""
            guard !uid.isEmpty, !did.isEmpty else {
                throw CloudClientError.invalidResponse
            }
            initialAccessToken = (tokens.accessToken, tokens.accessExpiresAt)
            approvedSession = StoredTemporaryPairing(
                pairingID: pairingID,
                userID: uid.lowercased(),
                deviceID: did.lowercased(),
                email: tokens.user?.email ?? "",
                deviceName: tokens.device?.name ?? "",
                pairingKeyBase64: derived.key.base64EncodedString(),
                refreshToken: tokens.refreshToken,
                refreshExpiresAt: tokens.refreshExpiresAt,
                expiresAt: status.expiresAt
            )
        }
        return status
    }
}

/// Persisted `clipboard_only` temporary pairing state, stored strictly separately from primary `StoredSession`.
public struct StoredTemporaryPairing: Codable, Sendable, Equatable {
    public var pairingID: String
    public var userID: String
    public var deviceID: String
    public var email: String
    public var deviceName: String
    public var pairingKeyBase64: String
    public var refreshToken: String
    public var refreshExpiresAt: Int64
    /// Absolute 24-hour expiration timestamp (Unix milliseconds).
    public var expiresAt: Int64

    public init(
        pairingID: String,
        userID: String,
        deviceID: String,
        email: String = "",
        deviceName: String = "",
        pairingKeyBase64: String,
        refreshToken: String,
        refreshExpiresAt: Int64,
        expiresAt: Int64
    ) {
        self.pairingID = pairingID.lowercased()
        self.userID = userID.lowercased()
        self.deviceID = deviceID.lowercased()
        self.email = email
        self.deviceName = deviceName
        self.pairingKeyBase64 = pairingKeyBase64
        self.refreshToken = refreshToken
        self.refreshExpiresAt = refreshExpiresAt
        self.expiresAt = expiresAt
    }

    public var pairingKey: Data? {
        guard let key = Data(base64Encoded: pairingKeyBase64),
              key.count == ClipboardCrypto.keyByteCount else { return nil }
        return key
    }

    public var channel: ClipboardChannel { .pairing(pairingID) }

    public func isExpired(at date: Date = Date()) -> Bool {
        date.cloudMillis >= expiresAt
    }
}

public protocol TemporaryPairingStore: Sendable {
    func load() throws -> StoredTemporaryPairing?
    func save(_ session: StoredTemporaryPairing) throws
    func clear() throws
}

public final class InMemoryTemporaryPairingStore: TemporaryPairingStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: StoredTemporaryPairing?

    public init(_ value: StoredTemporaryPairing? = nil) {
        self.value = value
    }

    public func load() throws -> StoredTemporaryPairing? { lock.withLock { value } }
    public func save(_ session: StoredTemporaryPairing) throws { lock.withLock { value = session } }
    public func clear() throws { lock.withLock { value = nil } }
}

/// Bridges `TemporaryPairingStore` to an isolated `AccountSession` + `CloudClient` so a temporary
/// `clipboard_only` session refreshes and clears its tokens & key cleanly without touching the primary account.
public final class IsolatedTemporaryCloudSession: Sendable {
    private final class TokenBridge: SessionTokenStore, @unchecked Sendable {
        private let lock = NSLock()
        private let backing: any TemporaryPairingStore
        private var current: StoredTemporaryPairing?

        init(backing: any TemporaryPairingStore) {
            self.backing = backing
            self.current = try? backing.load()
        }

        var pairing: StoredTemporaryPairing? {
            lock.withLock { current }
        }

        func activate(_ next: StoredTemporaryPairing) throws {
            try backing.save(next)
            lock.withLock { current = next }
        }

        func load() throws -> StoredSession? {
            try lock.withLock {
                if current == nil { current = try backing.load() }
                guard let c = current else { return nil }
                return StoredSession(
                    userID: c.userID,
                    email: c.email,
                    deviceID: c.deviceID,
                    refreshToken: c.refreshToken,
                    refreshExpiresAt: c.refreshExpiresAt
                )
            }
        }

        func save(_ session: StoredSession) throws {
            try lock.withLock {
                guard var c = current else { return }
                c.refreshToken = session.refreshToken
                // Refresh never extends beyond the 24h absolute expiry (`server-wire.md` §4).
                c.refreshExpiresAt = min(c.expiresAt, session.refreshExpiresAt)
                current = c
                try backing.save(c)
            }
        }

        func clear() throws {
            lock.withLock { current = nil }
            try backing.clear()
        }
    }

    private let bridge: TokenBridge
    public let account: AccountSession
    public let client: CloudClient
    public let clipboard: ClipboardRelayClient
    private let now: @Sendable () -> Date

    public init(
        transport: CloudTransport,
        store: any TemporaryPairingStore,
        deviceInfo: @escaping @Sendable () -> CloudDeviceInfo,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let bridge = TokenBridge(backing: store)
        self.bridge = bridge
        self.now = now
        let account = AccountSession(transport: transport, store: bridge, deviceInfo: deviceInfo, now: now)
        self.account = account
        let client = CloudClient(transport: transport, account: account)
        self.client = client
        self.clipboard = ClipboardRelayClient(client: client)
    }

    public var currentPairing: StoredTemporaryPairing? {
        guard let p = bridge.pairing else { return nil }
        if p.isExpired(at: now()) {
            Task { await self.account.end(.expired) }
            return nil
        }
        return p
    }

    public func activate(
        _ pairing: StoredTemporaryPairing,
        initialAccessToken: (token: String, expiresAt: Int64)? = nil
    ) async throws {
        try bridge.activate(pairing)
        await account.reloadFromStore(initialAccessToken: initialAccessToken)
    }

    /// Calls `POST /v1/auth/logout` (best effort) and destroys both the temporary tokens and pairing key immediately.
    public func disconnect() async {
        await account.signOut()
    }
}
