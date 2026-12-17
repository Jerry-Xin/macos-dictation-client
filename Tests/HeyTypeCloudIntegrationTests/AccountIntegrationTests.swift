import DictationContracts
import Foundation
@testable import HeyTypeCloud
import XCTest

/// CIT-01 … CIT-09, CIT-24: sign-in, sessions, consents, devices.
final class AccountIntegrationTests: XCTestCase {
    var admin: AdminClient!

    override func setUp() async throws {
        _ = try IT.requireServer()
        admin = try await AdminClient.signIn()
    }

    /// CIT-01 An address that is not on the invitation list gets `403 invite_required`.
    func testUninvitedEmailIsRejected() async throws {
        let device = try TestDevice()
        do {
            try await device.account.startEmailSignIn(IT.uniqueEmail("uninvited"))
            XCTFail("expected invite_required")
        } catch let CloudClientError.api(error) {
            XCTAssertEqual(error.status, 403)
            XCTAssertEqual(error.code, "invite_required")
        }
        let signedIn = await device.account.isSignedIn
        XCTAssertFalse(signedIn)
    }

    /// CIT-02 Email-code sign-in registers the device; privacy consent gates the API and uses the
    /// server's text and version.
    func testSignInRegistersDeviceAndGatesOnPrivacyConsent() async throws {
        let email = IT.uniqueEmail("signin")
        try await admin.invite([email])
        let device = try TestDevice(name: "Ken 的测试设备")
        let events = EventLog()
        await device.account.observe { events.append($0) }

        let result = try await device.signIn(email.uppercased())
        XCTAssertEqual(result.account.email, email, "email is normalised to lowercase")
        XCTAssertEqual(result.account.deviceID, device.identity.apiID)
        XCTAssertTrue(result.isNewUser)
        XCTAssertNil(result.account.consentVersion(.privacy))
        XCTAssertEqual(events.items.first, .signedIn(result.account, isNewUser: true))
        let stored = try XCTUnwrap(try device.tokens.load())
        XCTAssertFalse(stored.refreshToken.isEmpty, "refresh token persisted")

        do {
            _ = try await device.client.config()
            XCTFail("privacy consent must be required")
        } catch let CloudClientError.api(error) {
            XCTAssertEqual(error.code, "consent_required")
            XCTAssertEqual(error.consentKind, .privacy)
            XCTAssertEqual(CloudErrorMapping.dictationError(error), .consentRequired(kind: "privacy"))
        }
        let legal = try await device.client.legal(.privacy)
        XCTAssertFalse(legal.title.isEmpty)
        XCTAssertFalse(legal.contentMarkdown.isEmpty)
        try await device.client.grantConsent(.privacy, version: legal.version)

        let config = try await device.client.config()
        XCTAssertEqual(config.consentVersion(.privacy), legal.version)
        XCTAssertTrue(config.models?.contains("heytype-dictate") == true)
        XCTAssertEqual(config.usage?.tokens.used, 0)
        let saved = await device.account.account?.consentVersion(.privacy)
        XCTAssertEqual(saved, legal.version)

        let devices = try await device.client.devices()
        let current = try XCTUnwrap(devices.first { $0.isCurrent == true })
        XCTAssertEqual(current.id, device.identity.apiID)
        XCTAssertEqual(current.name, "Ken 的测试设备")
        XCTAssertEqual(current.platform, itPrimaryPlatform)
        XCTAssertEqual(current.historySync, false, "history sync is off by default")
    }

    /// CIT-03 A stale consent version is refused with `409 conflict` (the text changed).
    func testStaleConsentVersionConflicts() async throws {
        let email = IT.uniqueEmail("stale")
        try await admin.invite([email])
        let device = try TestDevice()
        try await device.signIn(email)
        do {
            try await device.client.grantConsent(.privacy, version: "2000-01-01.1")
            XCTFail("expected conflict")
        } catch let CloudClientError.api(error) {
            XCTAssertEqual(error.status, 409)
            XCTAssertEqual(error.code, "conflict")
        }
    }

    /// CIT-04 An invalid access token is refreshed once and the request retried; the refresh token rotates.
    func testInvalidAccessTokenIsRefreshedOnceAndRotated() async throws {
        let email = IT.uniqueEmail("refresh")
        try await admin.invite([email])
        let device = try TestDevice()
        try await device.signInAndConsent(email, [.privacy])
        let before = try XCTUnwrap(try device.tokens.load()).refreshToken

        await device.account.setAccessTokenForTesting("not-a-valid-token", expiresAt: Date().addingTimeInterval(600).cloudMillis)
        let data = try await device.client.send("GET", "/v1/me")
        XCTAssertFalse(data.isEmpty)
        let after = try XCTUnwrap(try device.tokens.load()).refreshToken
        XCTAssertNotEqual(before, after, "refresh token is rotated")
        let me = try await device.client.me()
        XCTAssertEqual(me.user?.email, email)
    }

    /// CIT-05 Reusing a rotated refresh token revokes the session family: both copies end up signed out.
    func testRefreshTokenReuseRevokesSession() async throws {
        let email = IT.uniqueEmail("reuse")
        try await admin.invite([email])
        let device = try TestDevice()
        try await device.signInAndConsent(email, [.privacy])
        let stale = try XCTUnwrap(try device.tokens.load())
        _ = try await device.account.validAccessToken(forceRefresh: true)   // rotates

        let thief = try TestDevice(tokens: InMemorySessionTokenStore(stale))
        let events = EventLog()
        await thief.account.observe { events.append($0) }
        do {
            _ = try await thief.account.validAccessToken()
            XCTFail("reused refresh token must be refused")
        } catch {
            XCTAssertEqual(error as? CloudClientError, .signInRequired)
        }
        XCTAssertEqual(events.items, [.signedOut(.revoked)])
        XCTAssertNil(try thief.tokens.load())

        // The legitimate device's session family is revoked as well.
        await device.account.dropAccessToken()
        do {
            _ = try await device.client.me()
            XCTFail("session family must be revoked")
        } catch {
            XCTAssertEqual(error as? CloudClientError, .signInRequired)
            XCTAssertEqual(CloudErrorMapping.dictationError(error) as? DictationError, .signInRequired)
        }
        let signedIn = await device.account.isSignedIn
        XCTAssertFalse(signedIn)
    }

    /// CIT-06 Sign-out revokes the server session; the old access token stops working.
    func testSignOutRevokesServerSession() async throws {
        let email = IT.uniqueEmail("signout")
        try await admin.invite([email])
        let device = try TestDevice()
        try await device.signInAndConsent(email, [.privacy])
        let token = try await device.token()
        let events = EventLog()
        await device.account.observe { events.append($0) }
        await device.account.signOut()
        XCTAssertEqual(events.items, [.signedOut(.user)])
        XCTAssertNil(try device.tokens.load())
        let r = try await rawRequest("GET", URL(string: IT.api!.absoluteString + "/v1/me")!,
                                     headers: ["Authorization": "Bearer \(token)", "X-HeyType-Client": device.info.clientHeader])
        XCTAssertEqual(r.status, 401)
    }

    /// CIT-07 Device management: rename, list both devices, remove the other device (its session ends),
    /// and the current device cannot remove itself.
    func testDeviceManagement() async throws {
        let email = IT.uniqueEmail("devices")
        try await admin.invite([email])
        let mine = try TestDevice()
        let other = try TestDevice(platform: itOtherPlatform)
        try await mine.signInAndConsent(email, [.privacy])
        try await other.signIn(email)
        let otherEvents = EventLog()
        await other.account.observe { otherEvents.append($0) }

        try await mine.client.renameDevice(mine.identity.apiID, to: "改名后的设备")
        let devices = try await mine.client.devices()
        XCTAssertEqual(Set(devices.map(\.id)), [mine.identity.apiID, other.identity.apiID])
        XCTAssertEqual(devices.first { $0.id == mine.identity.apiID }?.name, "改名后的设备")
        XCTAssertEqual(devices.first { $0.id == other.identity.apiID }?.platform, itOtherPlatform)

        do {
            try await mine.client.removeDevice(mine.identity.apiID, deleteHistory: false)
            XCTFail("the current device cannot be removed")
        } catch let CloudClientError.api(error) {
            XCTAssertTrue((400..<500).contains(error.status))
        }

        try await mine.client.removeDevice(other.identity.apiID, deleteHistory: true)
        await other.account.dropAccessToken()
        do {
            _ = try await other.client.me()
            XCTFail("removed device must be signed out")
        } catch {
            XCTAssertEqual(error as? CloudClientError, .signInRequired)
        }
        XCTAssertEqual(otherEvents.items, [.signedOut(.revoked)])
    }

    /// CIT-08 Account disabled by the administrator: every call ends the local session with
    /// `accountDisabled`; enabling the account allows signing in again.
    func testAccountDisabledEndsSession() async throws {
        let email = IT.uniqueEmail("disabled")
        try await admin.invite([email])
        let device = try TestDevice()
        try await device.signInAndConsent(email)
        let id = try await admin.userID(email)
        let events = EventLog()
        await device.account.observe { events.append($0) }

        try await admin.disable(id, email: email)
        // The API caches sessions for a few seconds; the change must arrive within 5 s.
        var seen: Error?
        let refused = try await eventually {
            do {
                _ = try await device.speech().process(ProviderRequest(audio: testAudio(), mode: .dictate, entryID: UUID()),
                                                      apiKey: try await device.token())
                return false
            } catch {
                seen = error
                return true
            }
        }
        XCTAssertTrue(refused, "disabled account must be refused")
        XCTAssertEqual(seen as? DictationError, .accountDisabled)
        XCTAssertEqual(events.items, [.signedOut(.disabled)])
        XCTAssertNil(try device.tokens.load())

        do {
            try await device.account.startEmailSignIn(email)
            XCTFail("disabled account cannot request a code")
        } catch let CloudClientError.api(error) {
            XCTAssertEqual(error.code, "account_disabled")
        }
        try await admin.enable(id)
        try await device.signIn(email)
        let signedIn = await device.account.isSignedIn
        XCTAssertTrue(signedIn)
    }

    /// CIT-09 Deleting the account ends the session.
    func testDeleteAccount() async throws {
        let email = IT.uniqueEmail("delete")
        try await admin.invite([email])
        let device = try TestDevice()
        try await device.signInAndConsent(email, [.privacy])
        let events = EventLog()
        await device.account.observe { events.append($0) }
        try await device.client.deleteAccount()
        XCTAssertEqual(events.items, [.signedOut(.deleted)])
        XCTAssertNil(try device.tokens.load())
    }

    /// CIT-24 Unreachable server maps to the existing network error; no sign-out happens.
    func testUnreachableServerIsNetworkError() async throws {
        let email = IT.uniqueEmail("offline")
        try await admin.invite([email])
        let device = try TestDevice()
        try await device.signInAndConsent(email)
        let token = try await device.token()
        let offlineTransport = CloudTransport(baseURL: URL(string: "http://127.0.0.1:9")!, clientHeader: device.info.clientHeader, timeout: 5)
        let offline = CloudClient(transport: offlineTransport, account: device.account)
        let provider = CloudSpeechProvider(client: offline, timeout: 5, networkRetries: 1)
        do {
            _ = try await provider.process(ProviderRequest(audio: testAudio(), mode: .dictate), apiKey: token)
            XCTFail("expected a network error")
        } catch {
            XCTAssertEqual(error as? DictationError, .networkUnavailable)
        }
        let signedIn = await device.account.isSignedIn
        XCTAssertTrue(signedIn)
    }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [AccountEvent] = []
    func append(_ event: AccountEvent) {
        if case .updated = event { return }
        lock.withLock { events.append(event) }
    }
    var items: [AccountEvent] { lock.withLock { events } }
}
