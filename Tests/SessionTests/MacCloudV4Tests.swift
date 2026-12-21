import CryptoKit
import DictationContracts
import Foundation
import HeyTypeCloud
@testable import AppUI
@testable import LocalData
import SessionCore
import XCTest

private final class SendableBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { self.storage = value }
    var value: T {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class MacCloudStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responder: (@Sendable (URLRequest, Data?) throws -> (Int, Data))?

    static func install(_ handler: @escaping @Sendable (URLRequest, Data?) throws -> (Int, Data)) {
        lock.withLock { responder = handler }
    }

    static func uninstall() {
        lock.withLock { responder = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&chunk, maxLength: chunk.count)
                if n > 0 { data.append(chunk, count: n) } else { break }
            }
            body = data
        }
        do {
            let handler = Self.lock.withLock { Self.responder }
            guard let handler else { throw URLError(.cannotConnectToHost) }
            let (status, payload) = try handler(request, body)
            let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Automated black-box & integration tests for the Mac V4 cloud reconstruction (`MAC-BB-*`).
@MainActor final class MacCloudV4Tests: XCTestCase {
    private var tempRoot: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("heytype-mac-v4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defaultsSuite = "test.heytype.macv4.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
    }

    override func tearDownWithError() throws {
        MacCloudStubURLProtocol.uninstall()
        if let defaultsSuite { defaults?.removePersistentDomain(forName: defaultsSuite) }
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func softwareDevice() -> DeviceAgreement {
        let key = P256.KeyAgreement.PrivateKey()
        return DeviceAgreement { saved, peer in
            let priv = try saved.map { try P256.KeyAgreement.PrivateKey(rawRepresentation: $0) } ?? key
            return (priv.rawRepresentation, try priv.sharedSecretFromKeyAgreement(with: peer))
        }
    }

    private func stubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacCloudStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeClient(
        deviceID: UUID,
        store: SessionTokenStore = InMemorySessionTokenStore()
    ) -> CloudClient {
        let transport = CloudTransport(
            baseURL: URL(string: "http://heytype.stub.local")!,
            clientHeader: "mac/0.7.0 (41)",
            session: stubSession()
        )
        let info = StaticDeviceInfo(platform: "mac", model: "Mac15,3", osVersion: "15.2",
                                    appVersion: "0.7.0 (41)", defaultName: "Ken 的 MacBook Pro")
        let identity = DeviceIdentity(id: deviceID)
        let account = AccountSession(transport: transport, store: store, deviceInfo: { info.cloudDevice(identity) })
        return CloudClient(transport: transport, account: account)
    }

    private func speechWAV() -> Data {
        var pcm = Data(count: 16_000 * 2)
        for i in stride(from: 800, to: 14_000, by: 200) {
            for j in 0..<40 {
                let sample = Int16((40 - j) * 280 * (j.isMultiple(of: 2) ? 1 : -1))
                pcm[2 * (i + j)] = UInt8(truncatingIfNeeded: sample)
                pcm[2 * (i + j) + 1] = UInt8(truncatingIfNeeded: sample >> 8)
            }
        }
        return HistoryAudio.header(pcmBytes: pcm.count) + pcm
    }

    private func waitUntil(
        timeoutMs: Int = 3_000,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping @MainActor () async -> Bool
    ) async {
        let iterations = max(1, timeoutMs / 10)
        for _ in 0..<iterations {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    // MARK: - MAC-BB-COMPAT-005 & MAC-BB-COMPAT-006: Server URL, ATS & Bundle Version

    func testMAC_BB_COMPAT_005_ServerAddressPriorityAndHiddenPanelOverride() throws {
        // Nothing configured → compiled placeholder.
        XCTAssertEqual(MacCloudServer.resolve(defaults: defaults, info: [:]),
                       CloudServerAddress(url: MacCloudServer.production, source: .builtIn))

        // Build-time Info.plist value (from untracked local config) beats the placeholder.
        let bundled: [String: Any] = [CloudServerAddress.infoPlistKey: "203.0.113.5"]
        XCTAssertEqual(MacCloudServer.resolve(defaults: defaults, info: bundled),
                       CloudServerAddress(url: URL(string: "https://203.0.113.5")!, source: .bundled))

        // The hidden panel's saved address wins in every build configuration.
        MacCloudServer.save(URL(string: "http://127.0.0.1:8080")!, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: MacCloudServer.overrideKey), "http://127.0.0.1:8080")
        XCTAssertEqual(MacCloudServer.resolve(defaults: defaults, info: bundled),
                       CloudServerAddress(url: URL(string: "http://127.0.0.1:8080")!, source: .custom))

        // Restoring the default clears the override.
        MacCloudServer.save(nil, defaults: defaults)
        XCTAssertNil(defaults.string(forKey: MacCloudServer.overrideKey))
        XCTAssertEqual(MacCloudServer.resolve(defaults: defaults, info: bundled).source, .bundled)

        // Invalid schemes or malformed values fall back safely.
        for bad in ["ftp://127.0.0.1:8080", "javascript:alert(1)", "http://", "   "] {
            defaults.set(bad, forKey: MacCloudServer.overrideKey)
            XCTAssertEqual(MacCloudServer.resolve(defaults: defaults, info: [:]).url, MacCloudServer.production, bad)
        }

        // Source packaging/Info.plist (used verbatim for release builds) must NOT enable local HTTP networking
        // and must not carry a real server address (it is injected only at packaging time).
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plistURL = repoRoot.appendingPathComponent("packaging/Info.plist")
        let plist = try XCTUnwrap(NSDictionary(contentsOf: plistURL) as? [String: Any])
        XCTAssertNil(plist["NSAppTransportSecurity"], "Release Info.plist must never set NSAllowsLocalNetworking")
        XCTAssertNil(plist[CloudServerAddress.infoPlistKey], "Server address must be injected at packaging time only")
    }

    func testMAC_BB_COMPAT_006_BundleVersionAndClientHeaderSatisfyMinVersion() throws {
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plistURL = repoRoot.appendingPathComponent("packaging/Info.plist")
        let plist = try XCTUnwrap(NSDictionary(contentsOf: plistURL) as? [String: Any])
        XCTAssertEqual(plist["CFBundleShortVersionString"] as? String, "0.7.1")
        XCTAssertEqual(plist["CFBundleVersion"] as? String, "42")

        let appVersion = AppVersion(info: plist)
        XCTAssertEqual(appVersion.version, "0.7.1")
        XCTAssertEqual(appVersion.build, "42")
        XCTAssertEqual(appVersion.displayString, "HeyType 0.7.1 (42)")

        let macInfo = MacDeviceInfo()
        XCTAssertEqual(macInfo.platform, "mac")
        XCTAssertFalse(macInfo.model.isEmpty)
        XCTAssertFalse(macInfo.osVersion.isEmpty)
        XCTAssertFalse(macInfo.defaultName.isEmpty)

        let staticInfo = StaticDeviceInfo(platform: "mac", model: macInfo.model, osVersion: macInfo.osVersion,
                                          appVersion: "\(appVersion.version) (\(appVersion.build))",
                                          defaultName: macInfo.defaultName)
        XCTAssertEqual(staticInfo.clientHeader, "mac/0.7.1 (42)")
    }

    // MARK: - MAC-BB-AUTH-001, 002, 004: Sign-In Stages, Cooldown & Error Messages

    func testMAC_BB_AUTH_001_002_004_EmailSignInCooldownInviteRequiredAndErrors() async {
        let localDevice = UUID()
        let dictURL = tempRoot.appendingPathComponent("Dictionary/terms.json")
        let dict = DictionaryStore(url: dictURL, deviceID: localDevice)
        let model = PreferencesModel(settings: .init(), localDevice: localDevice, dictionary: dict)
        let history = HistoryController(model: model, store: LocalHistory(fileURL: tempRoot.appendingPathComponent("history.json"), device: softwareDevice()), localDevice: localDevice)
        let client = makeClient(deviceID: localDevice)
        let coordinator = CloudCoordinator(
            model: model, client: client, history: history, dictionary: dict,
            syncRoot: tempRoot.appendingPathComponent("Sync"), server: CloudServerAddress(url: URL(string: "http://127.0.0.1:8080")!, source: .custom),
            defaults: defaults, hasAnyKey: { false }
        )
        _ = coordinator

        // 1. Uninvited email -> 403 invite_required
        MacCloudStubURLProtocol.install { req, _ in
            XCTAssertEqual(req.url?.path, "/v1/auth/email/start")
            XCTAssertEqual(req.value(forHTTPHeaderField: "X-HeyType-Client"), "mac/0.7.0 (41)")
            return (403, Data(#"{"error":{"code":"invite_required","type":"permission_error","message":"Not invited"}}"#.utf8))
        }
        model.cloud.onStartSignIn("stranger@example.com")
        await waitUntil { !model.cloud.signInBusy && model.cloud.signInError != nil }
        XCTAssertEqual(model.cloud.signInStage, .email)
        XCTAssertEqual(model.cloud.signInError, "此邮箱尚未被邀请，请联系管理员。")

        // 2. Invited email -> 204, transitions to .code stage and enforces 60s resend cooldown
        MacCloudStubURLProtocol.install { req, _ in
            XCTAssertEqual(req.url?.path, "/v1/auth/email/start")
            return (204, Data())
        }
        model.cloud.onStartSignIn("  Alice@Example.com ")
        await waitUntil { model.cloud.signInStage == .code("Alice@Example.com") && !model.cloud.signInBusy }
        XCTAssertNil(model.cloud.signInError)
        let sentAt = try! XCTUnwrap(model.cloud.codeSentAt)
        XCTAssertEqual(model.cloud.resendRemainingSeconds(at: sentAt), 60)
        XCTAssertEqual(model.cloud.resendRemainingSeconds(at: sentAt.addingTimeInterval(35)), 25)
        XCTAssertEqual(model.cloud.resendRemainingSeconds(at: sentAt.addingTimeInterval(60)), 0)
        XCTAssertEqual(model.cloud.resendRemainingSeconds(at: sentAt.addingTimeInterval(95)), 0)

        // 3. Invalid code -> 401 invalid_code
        MacCloudStubURLProtocol.install { _, _ in
            (401, Data(#"{"error":{"code":"invalid_code","message":"Bad code"}}"#.utf8))
        }
        model.cloud.onVerify("Alice@Example.com", "000000")
        await waitUntil { !model.cloud.signInBusy && model.cloud.signInError != nil }
        XCTAssertEqual(model.cloud.signInError, "验证码错误或已过期。")

        // 4. Direct mapping checks for rate_limited, invalid_request, account_disabled, upgrade_required
        for (code, zh) in [
            ("invite_required", "此邮箱尚未被邀请，请联系管理员。"),
            ("rate_limited", "请求过于频繁，请稍后再试。"),
            ("invalid_request", "邮箱或验证码格式不正确。"),
            ("code_expired", "验证码错误或已过期。"),
            ("account_disabled", DictationError.accountDisabled.description(in: .chinese)),
            ("upgrade_required", DictationError.upgradeRequired.description(in: .chinese)),
        ] {
            let err = CloudClientError.api(CloudAPIError(status: 400, code: code))
            XCTAssertEqual(CloudCoordinator.signInMessage(err, .chinese), zh, code)
        }
    }

    // MARK: - MAC-BB-CON-001..007 & MAC-BB-DIC-003: Consents, Offline Block, 409 Conflict, Wizard & Withdrawal

    func testMAC_BB_CON_001_002_003_006_007_LegalConsentsDeclineOfflineConflictAndWithdrawal() async throws {
        let localDevice = UUID()
        let dict = DictionaryStore(url: tempRoot.appendingPathComponent("Dictionary/terms.json"), deviceID: localDevice)
        _ = dict.add("LocalBeforeLogin", source: .manual)
        let model = PreferencesModel(settings: .init(), localDevice: localDevice, dictionary: dict)
        let history = HistoryController(model: model, store: LocalHistory(fileURL: tempRoot.appendingPathComponent("history.json"), device: softwareDevice()), localDevice: localDevice)
        let tokenStore = InMemorySessionTokenStore()
        let client = makeClient(deviceID: localDevice, store: tokenStore)
        let coordinator = CloudCoordinator(
            model: model, client: client, history: history, dictionary: dict,
            syncRoot: tempRoot.appendingPathComponent("Sync"), server: CloudServerAddress(url: MacCloudServer.production, source: .builtIn),
            defaults: defaults, hasAnyKey: { false }
        )
        coordinator.start()
        defer { coordinator.stop() }
        try? await Task.sleep(for: .milliseconds(30))

        // Phase A: Sign in, legal endpoint fails first (offline block), retry loads v1, declining privacy signs out!
        let failLegal = SendableBox(true)
        let loggedOut = SendableBox(false)
        MacCloudStubURLProtocol.install { req, _ in
            switch (req.httpMethod, req.url?.path) {
            case ("POST", "/v1/auth/email/verify"):
                return (200, Data(#"{"access_token":"at-1","access_expires_at":4102444800000,"refresh_token":"rt-1","refresh_expires_at":4102444800000,"user":{"id":"u-1","email":"alice@example.com"},"device":{"id":"\#(localDevice.uuidString.lowercased())","history_sync":false},"is_new_user":true,"consents":{}}"#.utf8))
            case ("GET", "/v1/config"):
                return (200, Data(#"{"features":{"dictionary_sync":true,"history_sync":true},"consent_versions":{"privacy":"2026-12-17.1","cloud_audio":"2026-12-17.1","history_sync":"2026-12-17.1"}}"#.utf8))
            case ("GET", "/v1/legal/privacy"):
                if failLegal.value { throw URLError(.notConnectedToInternet) }
                return (200, Data(##"{"kind":"privacy","version":"2026-12-17.1","title":"隐私说明","content_markdown":"# 隐私说明\n- 不保存录音"}"##.utf8))
            case ("POST", "/v1/auth/logout"):
                loggedOut.value = true
                return (204, Data())
            default:
                return (200, Data(#"{}"#.utf8))
            }
        }

        model.cloud.onVerify("alice@example.com", "123456")
        await waitUntil { model.cloud.consent?.kind == .privacy && model.cloud.consent?.failed == true }
        // No keys -> signedIn switched route to .cloud initially
        XCTAssertEqual(model.settings.serviceRoute, .cloud)
        XCTAssertNil(model.cloud.consent?.text, "Offline failure must not provide built-in consent text")

        // Retry fetches server Markdown
        failLegal.value = false
        model.cloud.onRetryConsentText()
        await waitUntil { model.cloud.consent?.text?.version == "2026-12-17.1" }

        // Declining initial privacy consent signs out immediately and reverts route to .byok!
        model.cloud.onAnswerConsent(false)
        await waitUntil { !model.cloud.signedIn }
        XCTAssertTrue(loggedOut.value)
        XCTAssertNil(try tokenStore.load())
        XCTAssertEqual(model.settings.serviceRoute, .byok)
        XCTAssertFalse(model.cloud.showMergeWizard)

        // Phase B: Sign in again; POST /v1/consents returns 409 conflict once -> reloads v2 -> accept -> Merge Wizard + cloud_audio consent!
        nonisolated(unsafe) var privacyVersion = "2026-12-17.1"
        nonisolated(unsafe) var conflictOnce = true
        nonisolated(unsafe) var withdrawnKinds: [String] = []
        MacCloudStubURLProtocol.install { req, body in
            switch (req.httpMethod, req.url?.path) {
            case ("POST", "/v1/auth/email/verify"):
                return (200, Data(#"{"access_token":"at-2","access_expires_at":4102444800000,"refresh_token":"rt-2","refresh_expires_at":4102444800000,"user":{"id":"u-1","email":"alice@example.com"},"device":{"id":"\#(localDevice.uuidString.lowercased())","history_sync":false},"consents":{}}"#.utf8))
            case ("GET", "/v1/config"):
                return (200, Data(#"{"profile":{"id":"standard","title":"标准"},"usage":{"tokens":{"used":734000,"limit":2000000,"input":712000,"output":22000},"audio_seconds":{"used":1200,"limit":36000},"resets_at":1797552000000},"features":{"dictionary_sync":true,"history_sync":true},"consent_versions":{"privacy":"\#(privacyVersion)","cloud_audio":"2026-12-17.1","history_sync":"2026-12-17.1"}}"#.utf8))
            case ("GET", "/v1/legal/privacy"):
                return (200, Data(#"{"kind":"privacy","version":"\#(privacyVersion)","title":"隐私说明","content_markdown":"版本 \#(privacyVersion)"}"#.utf8))
            case ("GET", "/v1/legal/cloud_audio"):
                return (200, Data(#"{"kind":"cloud_audio","version":"2026-12-17.1","title":"云端语音说明","content_markdown":"录音处理后不保存"}"#.utf8))
            case ("POST", "/v1/consents"):
                let json = (try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: String]
                if json?["kind"] == "privacy", conflictOnce {
                    conflictOnce = false
                    privacyVersion = "2026-12-17.2"
                    return (409, Data(#"{"error":{"code":"conflict","message":"Newer version published"}}"#.utf8))
                }
                return (200, Data(#"{"id":"c-1","granted_at":1765880000000}"#.utf8))
            case ("GET", "/v1/me"):
                return (200, Data(#"{"user":{"id":"u-1","email":"alice@example.com"},"device":{"id":"\#(localDevice.uuidString.lowercased())","history_sync":false}}"#.utf8))
            case ("GET", "/v1/devices"):
                return (200, Data(#"{"devices":[{"id":"\#(localDevice.uuidString.lowercased())","platform":"mac","name":"Ken 的 MacBook Pro","is_current":true}]}"#.utf8))
            case ("POST", "/v1/sync/dictionary"):
                return (200, Data(#"{"results":[{"status":"added","term_id":"t-1","term":{"term_id":"t-1","term":"LocalBeforeLogin","enabled":true,"deleted":false}}],"cursor":1}"#.utf8))
            case ("GET", "/v1/sync/dictionary"):
                return (200, Data(#"{"changes":[],"cursor":1,"has_more":false}"#.utf8))
            case ("DELETE", "/v1/consents/cloud_audio"):
                withdrawnKinds.append("cloud_audio")
                return (204, Data())
            case ("DELETE", "/v1/consents/privacy"):
                withdrawnKinds.append("privacy")
                return (204, Data())
            case ("POST", "/v1/auth/logout"):
                return (204, Data())
            default:
                return (200, Data(#"{}"#.utf8))
            }
        }

        model.cloud.onVerify("alice@example.com", "654321")
        await waitUntil { model.cloud.consent?.text?.version == "2026-12-17.1" }
        model.cloud.onAnswerConsent(true)
        // 409 conflict automatically reloads 2026-12-17.2!
        await waitUntil { model.cloud.consent?.text?.version == "2026-12-17.2" }
        model.cloud.onAnswerConsent(true)

        // First-login merge wizard appears AND cloud_audio consent prompts for .cloud route!
        await waitUntil { model.cloud.showMergeWizard }
        await waitUntil { model.cloud.consent?.kind == .cloudAudio && model.cloud.consent?.text != nil }
        model.cloud.onAnswerConsent(true)
        await waitUntil { model.cloud.consent == nil }

        // Finish merge wizard (dictionary ON, history OFF)
        model.cloud.onFinishWizard(true, false)
        XCTAssertFalse(model.cloud.showMergeWizard)

        // Withdrawing cloud_audio switches route back to .byok
        model.cloud.onWithdrawConsent(.cloudAudio)
        await waitUntil { withdrawnKinds.contains("cloud_audio") && model.settings.serviceRoute == .byok }

        // Withdrawing privacy signs out immediately
        model.cloud.onWithdrawConsent(.privacy)
        await waitUntil { !model.cloud.signedIn }
        XCTAssertTrue(withdrawnKinds.contains("privacy"))
    }

    // MARK: - MAC-BB-ROUTE-002..008 & MAC-BB-ERR-001..006: Routing, Usage, Quota, Feature Switches & Account Disabled

    func testMAC_BB_ROUTE_And_ERR_RoutingUsageFeatureSwitchesQuotaAndAccountDisabled() async throws {
        let localDevice = UUID()
        let dict = DictionaryStore(url: tempRoot.appendingPathComponent("Dictionary/terms.json"), deviceID: localDevice)
        _ = dict.add("HeyType", source: .manual)
        var initial = DictationSettings()
        initial.provider = .google
        let model = PreferencesModel(settings: initial, localDevice: localDevice, dictionary: dict)
        let history = HistoryController(model: model, store: LocalHistory(fileURL: tempRoot.appendingPathComponent("history.json"), device: softwareDevice()), localDevice: localDevice)
        nonisolated(unsafe) var savedKeys: Set<ProviderID> = [.google, .openAI]
        let client = makeClient(deviceID: localDevice)
        let coordinator = CloudCoordinator(
            model: model, client: client, history: history, dictionary: dict,
            syncRoot: tempRoot.appendingPathComponent("Sync"), server: CloudServerAddress(url: MacCloudServer.production, source: .builtIn),
            defaults: defaults, hasAnyKey: { !savedKeys.isEmpty }
        )
        defaults.set(true, forKey: "heytype.mergeWizardShown.u-route")
        coordinator.start()
        defer { coordinator.stop() }
        try? await Task.sleep(for: .milliseconds(30))

        let dictSyncFeature = SendableBox(true)
        MacCloudStubURLProtocol.install { req, _ in
            switch (req.httpMethod, req.url?.path) {
            case ("POST", "/v1/auth/email/verify"):
                return (200, Data(#"{"access_token":"at","access_expires_at":4102444800000,"refresh_token":"rt","refresh_expires_at":4102444800000,"user":{"id":"u-route","email":"ken@example.com"},"device":{"id":"\#(localDevice.uuidString.lowercased())","history_sync":false},"consents":{"privacy":"v1","cloud_audio":"v1"}}"#.utf8))
            case ("GET", "/v1/config"):
                return (200, Data(#"{"profile":{"id":"std","title":"标准"},"usage":{"tokens":{"used":734000,"limit":2000000,"input":712000,"output":22000},"audio_seconds":{"used":1200,"limit":36000},"resets_at":1797552000000},"features":{"dictionary_sync":\#(dictSyncFeature.value),"history_sync":false},"consent_versions":{"privacy":"v1","cloud_audio":"v1"}}"#.utf8))
            case ("GET", "/v1/me"):
                return (200, Data(#"{"user":{"id":"u-route","email":"ken@example.com"},"consents":{"privacy":"v1","cloud_audio":"v1"},"device":{"id":"\#(localDevice.uuidString.lowercased())","history_sync":false}}"#.utf8))
            case ("GET", "/v1/devices"):
                return (200, Data(#"{"devices":[{"id":"\#(localDevice.uuidString.lowercased())","platform":"mac","name":"MacBook","is_current":true},{"id":"\#(UUID().uuidString.lowercased())","platform":"ios","name":"iPhone"}]}"#.utf8))
            case ("GET", "/v1/me/usage"):
                return (200, Data(#"{"period":"day","timezone":"Asia/Shanghai","items":[{"period":"2026-12-17","requests":12,"input_tokens":18000,"output_tokens":950,"total_tokens":18950,"audio_seconds":140}]}"#.utf8))
            case ("POST", "/v1/sync/dictionary"):
                return (200, Data(#"{"results":[{"status":"added","term_id":"t-1","term":{"term_id":"t-1","term":"HeyType","enabled":true,"deleted":false}}],"cursor":1}"#.utf8))
            case ("GET", "/v1/sync/dictionary"):
                return (200, Data(#"{"changes":[],"cursor":1,"has_more":false}"#.utf8))
            default:
                return (200, Data(#"{}"#.utf8))
            }
        }

        // Sign in with existing BYOK keys -> stays on .byok and posts one-time notice (MAC-BB-ROUTE-002)
        model.cloud.onVerify("ken@example.com", "111111")
        await waitUntil { model.cloud.signedIn && model.cloud.usage != nil && model.cloud.devices.count == 2 }
        XCTAssertEqual(model.settings.serviceRoute, .byok)
        XCTAssertEqual(model.cloud.notice, RouteNotice.stillUsingOwnKey.text(.chinese))
        XCTAssertTrue(model.cloud.hasSeveralDevices)

        // Usage summary & input/output details (MAC-BB-ROUTE-008)
        let usageLine = try XCTUnwrap(model.cloud.usageLine(.chinese))
        XCTAssertTrue(usageLine.contains("标准"))
        XCTAssertTrue(usageLine.contains("36.70%"))
        let details = model.cloud.usageDetails(.chinese)
        XCTAssertEqual(details.count, 3)
        XCTAssertTrue(details[0].contains("712,000") && details[0].contains("22,000"))
        XCTAssertTrue(details[1].contains("1,200") && details[1].contains("36,000"))

        // P1 My Usage report (`GET /v1/me/usage?period=day`)
        model.cloud.onLoadUsage(.day)
        await waitUntil { !model.cloud.usageLoading && model.cloud.usageReport != nil }
        XCTAssertEqual(model.cloud.usageReport?.items.first?.inputTokens, 18_000)
        XCTAssertEqual(model.cloud.usageReport?.items.first?.outputTokens, 950)
        XCTAssertEqual(model.cloud.usageReport?.items.first?.totalTokens, 18_950)

        // Removing non-selected key (.openAI) keeps .byok; removing selected key (.google) switches to .cloud (MAC-BB-ROUTE-005)
        savedKeys.remove(.openAI)
        coordinator.keyRemoved(.openAI)
        XCTAssertEqual(model.settings.serviceRoute, .byok)

        savedKeys.remove(.google)
        coordinator.keyRemoved(.google)
        XCTAssertEqual(model.settings.serviceRoute, .cloud)
        XCTAssertEqual(model.cloud.notice, RouteNotice.switchedToCloud.text(.chinese))

        // Cloud vocabulary source reflects feature switch (MAC-BB-CHAT-002, MAC-BB-ERR-006)
        let sampleReq = ProviderRequest(audio: AudioRecording(wav: speechWAV(), duration: 1, hasSpeech: true),
                                        mode: .dictate, vocabulary: ["HeyType"])
        XCTAssertEqual(coordinator.speechProvider.chatRequest(for: sampleReq).heytype?.vocabulary, .cloud)
        XCTAssertFalse(model.cloud.featureAvailable(.historySync), "history_sync disabled in /v1/config")

        dictSyncFeature.value = false
        coordinator.refresh()
        await waitUntil { !model.cloud.featureAvailable(.dictionarySync) }
        XCTAssertEqual(coordinator.speechProvider.chatRequest(for: sampleReq).heytype?.vocabulary, .inline(["HeyType"]))

        // Quota error appends BYOK hint ONLY when local key exists, never auto-switches route (MAC-BB-ERR-001)
        coordinator.handleFailure(DictationError.cloudQuotaExceeded(resetsAt: nil))
        XCTAssertFalse(model.cloud.notice?.contains("改用自己的 Key") == true)
        savedKeys.insert(.google)
        coordinator.handleFailure(DictationError.cloudQuotaExceeded(resetsAt: nil))
        XCTAssertTrue(model.cloud.notice?.contains("可在 模型服务 中改用自己的 Key") == true)
        XCTAssertEqual(model.settings.serviceRoute, .cloud, "Must never auto-fallback to own key")

        // Site-wide pause day vs month & 426 upgrade required (MAC-BB-ERR-002, 004)
        XCTAssertTrue(DictationError.cloudUnavailable(period: .day, resumesAt: nil).description(in: .chinese).contains("今日"))
        XCTAssertTrue(DictationError.cloudUnavailable(period: .month, resumesAt: nil).description(in: .chinese).contains("本月"))
        coordinator.handleFailure(DictationError.upgradeRequired)
        XCTAssertTrue(model.cloud.upgradeRequired)

        // 403 account_disabled ends session, switches back to .byok, and notifies user (MAC-BB-ERR-003)
        MacCloudStubURLProtocol.install { _, _ in
            (403, Data(#"{"error":{"code":"account_disabled","message":"Disabled"}}"#.utf8))
        }
        _ = try? await client.me()
        await waitUntil { !model.cloud.signedIn }
        XCTAssertEqual(model.settings.serviceRoute, .byok)
        XCTAssertEqual(model.cloud.notice, DictationError.accountDisabled.description(in: .chinese))
    }

    // MARK: - MAC-BB-DIC-001, 002, 005, 007: DictionaryStore UI, Undo Hold Deferral, Filters & >5,000 Cap

    func testMAC_BB_DIC_001_002_005_007_DictionaryStoreProjectionUndoHoldFiltersAndOverCapacity() async throws {
        let localDevice = UUID()
        let otherDevice = UUID()
        let dict = DictionaryStore(url: tempRoot.appendingPathComponent("Dictionary/terms.json"), deviceID: localDevice)
        let model = PreferencesModel(settings: .init(), localDevice: localDevice, dictionary: dict)

        // 1. Manual save & CSV import (`source: .imported`, projected as `"manual"` in settings)
        try TermEditor.save("Kubernetes", in: model.dictionary)
        let csvPlan = DictionaryImport(["gRPC", "SwiftUI"], store: model.dictionary)
        XCTAssertTrue(csvPlan.apply(to: model.dictionary))
        model.syncDictionaryFromStore()

        XCTAssertEqual(model.settings.vocabulary, ["Kubernetes", "gRPC", "SwiftUI"])
        XCTAssertEqual(model.settings.termSources["gRPC"], "manual", "Imported terms project as manual for 0.6.x")
        XCTAssertTrue(model.dictionary.entry(term: "gRPC")?.hasSource(.imported) == true)

        // 2. Auto-learning hold deferral: held while undo HUD active, undone before push leaves zero server operations!
        let syncState = SyncStateStore(root: tempRoot.appendingPathComponent("Sync"), userID: "u-dic")
        let client = makeClient(deviceID: localDevice)
        MacCloudStubURLProtocol.install { req, _ in
            switch (req.httpMethod, req.url?.path) {
            case ("POST", "/v1/auth/email/verify"):
                return (200, Data(#"{"access_token":"at-dic","access_expires_at":4102444800000,"refresh_token":"rt-dic","refresh_expires_at":4102444800000,"user":{"id":"u-dic","email":"dic@example.com"}}"#.utf8))
            case ("POST", "/v1/sync/dictionary"):
                return (200, Data(#"{"results":[{"status":"added","term_id":"t-1","term":{"term_id":"t-1","term":"Kubernetes","enabled":true,"deleted":false}},{"status":"added","term_id":"t-2","term":{"term_id":"t-2","term":"gRPC","enabled":true,"deleted":false}},{"status":"added","term_id":"t-3","term":{"term_id":"t-3","term":"SwiftUI","enabled":true,"deleted":false}}],"cursor":1}"#.utf8))
            default:
                return (200, Data(#"{"changes":[],"cursor":1,"has_more":false}"#.utf8))
            }
        }
        _ = try await client.account.verify(email: "dic@example.com", code: "123456")
        let dictSync = DictionarySync(client: client, store: dict, state: syncState)
        _ = try await dictSync.run()

        nonisolated(unsafe) var pushedBatches = 0
        MacCloudStubURLProtocol.install { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/v1/sync/dictionary" {
                pushedBatches += 1
                return (200, Data(#"{"results":[],"cursor":1}"#.utf8))
            }
            return (200, Data(#"{"changes":[],"cursor":1,"has_more":false}"#.utf8))
        }

        let heldAddition = try XCTUnwrap(dict.add("Claude Code", source: .auto, hold: 8))
        model.syncDictionaryFromStore()
        XCTAssertTrue(model.settings.vocabulary.contains("Claude Code"))

        // Sync while undo banner is active: deferred, 0 push requests!
        let deferredReport = try await dictSync.run()
        XCTAssertEqual(deferredReport.deferred, 1)
        XCTAssertEqual(pushedBatches, 0)

        // User clicks Undo before 8s expires: removed locally, 0 push requests!
        dict.undo(heldAddition)
        model.syncDictionaryFromStore()
        XCTAssertFalse(model.settings.vocabulary.contains("Claude Code"))
        let afterUndoReport = try await dictSync.run()
        XCTAssertEqual(afterUndoReport.pushed, 0)
        XCTAssertEqual(pushedBatches, 0)

        // Learn again, then dismiss banner (releaseHold) -> pushes immediately!
        let keptAddition = try XCTUnwrap(dict.add("HeyType Cloud", source: .auto, hold: 8))
        dict.releaseHold(keptAddition.localID)
        MacCloudStubURLProtocol.install { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/v1/sync/dictionary" {
                pushedBatches += 1
                return (200, Data(#"{"results":[{"status":"added","term_id":"t-kept","term":{"term_id":"t-kept","term":"HeyType Cloud","enabled":true,"deleted":false}}],"cursor":2}"#.utf8))
            }
            return (200, Data(#"{"changes":[],"cursor":2,"has_more":false}"#.utf8))
        }
        let pushedReport = try await dictSync.run()
        XCTAssertEqual(pushedReport.pushed, 1)
        XCTAssertEqual(pushedBatches, 1)

        // 3. Source-kind, source-device & variant filtering (MAC-BB-DIC-005)
        let remoteEntry = DictionaryEntry(
            term: " Bailian ",
            createdAt: Date(),
            updatedAt: Date(),
            sources: [TermSource(deviceID: otherDevice, kind: .manual, firstAddedAt: Date(), lastAddedAt: Date())],
            variants: ["百炼"]
        )
        let sharedEntry = DictionaryEntry(
            term: "PostgreSQL",
            createdAt: Date(),
            updatedAt: Date(),
            sources: [
                TermSource(deviceID: localDevice, kind: .manual, firstAddedAt: Date(), lastAddedAt: Date()),
                TermSource(deviceID: otherDevice, kind: .imported, firstAddedAt: Date(), lastAddedAt: Date()),
            ],
            variants: ["Postgres"]
        )
        let sample = dict.entries + [remoteEntry, sharedEntry]
        XCTAssertEqual(DictionaryFiltering.filter(sample, source: .imported, localDevice: localDevice).map(\.term),
                       ["gRPC", "SwiftUI", "PostgreSQL"])
        XCTAssertEqual(DictionaryFiltering.filter(sample, source: .auto, localDevice: localDevice).map(\.term),
                       ["HeyType Cloud"])
        XCTAssertEqual(DictionaryFiltering.filter(sample, device: .device(otherDevice), localDevice: localDevice).map(\.term),
                       [" Bailian ", "PostgreSQL"])
        XCTAssertEqual(DictionaryFiltering.filter(sample, device: .shared, localDevice: localDevice).map(\.term),
                       ["PostgreSQL"])
        XCTAssertEqual(DictionaryFiltering.filter(sample, localDevice: localDevice, query: "百炼").map(\.term),
                       [" Bailian "])

        // 4. Over-5,000 capacity trimming keeps newest 5,000 enabled and disables older entries (MAC-BB-DIC-007)
        let bigDict = DictionaryStore(url: tempRoot.appendingPathComponent("BigDict/terms.json"), deviceID: localDevice)
        var legacyOver = DictationSettings()
        legacyOver.vocabulary = (0..<5_003).map { "Word\($0)" }
        bigDict.migrate(from: legacyOver)
        let bigModel = PreferencesModel(settings: legacyOver, localDevice: localDevice, dictionary: bigDict)
        let history = HistoryController(model: bigModel, store: LocalHistory(fileURL: tempRoot.appendingPathComponent("big-h.json"), device: softwareDevice()), localDevice: localDevice)
        let bigCoord = CloudCoordinator(
            model: bigModel, client: client, history: history, dictionary: bigDict,
            syncRoot: nil, server: CloudServerAddress(url: MacCloudServer.production, source: .builtIn), defaults: defaults, hasAnyKey: { false }
        )
        _ = bigCoord
        bigModel.cloud.onResolveOverCapacity(true)
        XCTAssertEqual(bigDict.entries.count, 5_003, "All entries remain stored")
        XCTAssertEqual(bigDict.enabledCount, 5_000, "Only newest 5,000 stay enabled")
        XCTAssertEqual(bigDict.entries[0].enabled, false)
        XCTAssertEqual(bigDict.entries[2].enabled, false)
        XCTAssertEqual(bigDict.entries[3].enabled, true)
        XCTAssertEqual(bigModel.settings.vocabulary.count, 5_000)
        XCTAssertEqual(bigModel.settings.vocabulary.first, "Word3")
    }

    // MARK: - MAC-BB-HIS-002..007 & MAC-BB-CHAT-006..007: History Permissions, Filter, Export, Retention & Cloud Retry

    func testMAC_BB_HIS_002_To_007_And_CHAT_006_007_HistoryReadOnlyFilterExportRetentionAndCloudRetry() async throws {
        let localDevice = UUID()
        let phoneDevice = UUID()
        let archiveStore = LocalHistory(fileURL: tempRoot.appendingPathComponent("history.json"), device: softwareDevice())
        let dict = DictionaryStore(url: tempRoot.appendingPathComponent("Dictionary/terms.json"), deviceID: localDevice)
        let model = PreferencesModel(settings: .init(), localDevice: localDevice, dictionary: dict)
        model.page = .history
        let controller = HistoryController(model: model, store: archiveStore, localDevice: localDevice)

        var deletedForSync: [UUID] = []
        controller.onUserDeletion = { deletedForSync.append($0) }

        // Seed 1 recent local entry (with audio), 1 old local entry (12 days ago), and 1 remote iPhone entry
        let now = Date()
        var localRecent = HistoryEntry(date: now, mode: .dictate, provider: .google, appName: "Notes",
                                       text: "请查一下 Cloud Code", audioDuration: 1.0, hasAudio: true)
        localRecent.append(HistoryAttempt(provider: .google, mode: .dictate, text: "请查一下 Cloud Code"))
        localRecent.submission = HistorySubmission(entryIDs: [localRecent.id], text: "请查一下 Claude Code", action: "enter")

        var localExpired = HistoryEntry(date: now.addingTimeInterval(-12 * 86_400), mode: .dictate, provider: .google,
                                        appName: "Notes", text: "十二天前", audioDuration: 1.0, hasAudio: true)
        localExpired.append(HistoryAttempt(provider: .google, mode: .dictate, text: "十二天前"))

        var remoteCopy = HistoryEntry(date: now.addingTimeInterval(-10), mode: .dictate, provider: .qwen,
                                      appName: "HeyType iOS", text: "来自手机的听写", audioDuration: 2.0, hasAudio: false)
        remoteCopy.deviceID = phoneDevice

        let wav = speechWAV()
        controller.enqueue(.begin(localExpired, wav))
        controller.enqueue(.begin(localRecent, wav))
        await controller.applySync(.remoteUpsert([remoteCopy]))

        // 1. Default filter is `.local`: shows only local records, hiding iPhone record (MAC-BB-HIS-002)
        XCTAssertEqual(Set(model.history.map(\.id)), [localRecent.id, localExpired.id])

        // Filter persistence & switching to `.all` and `.device(phoneDevice)`
        HistoryDeviceFilter.device(phoneDevice).save(defaults)
        XCTAssertEqual(HistoryDeviceFilter.saved(defaults), .device(phoneDevice))

        model.onBrowseHistory(HistoryQuery(filter: .all, text: "", device: .all))
        await waitUntil { model.history.count == 3 }

        model.onBrowseHistory(HistoryQuery(filter: .all, text: "", device: .device(phoneDevice)))
        await waitUntil { model.history.map(\.id) == [remoteCopy.id] }

        // 2. Remote record permissions & tooltips (MAC-BB-HIS-003)
        let perms = HistoryEntryPermissions(entry: remoteCopy, localDevice: localDevice,
                                            deviceName: "Ken 的 iPhone", language: .chinese)
        XCTAssertTrue(perms.isRemote)
        XCTAssertFalse(perms.canPlay)
        XCTAssertFalse(perms.canDownload)
        XCTAssertFalse(perms.canRetry)
        XCTAssertFalse(perms.canDelete)
        XCTAssertEqual(perms.audioHelp, "录音保存在 Ken 的 iPhone 上")
        XCTAssertEqual(perms.deleteHelp, "只能在 Ken 的 iPhone 上删除这条记录")

        // Programmatic delete & retry of remote copy must be rejected
        model.onDeleteHistory(remoteCopy.id)
        await withCheckedContinuation { c in controller.flush { c.resume() } }
        XCTAssertTrue(model.historyIndex.contains { $0.id == remoteCopy.id }, "Remote copy cannot be deleted locally")
        XCTAssertTrue(deletedForSync.isEmpty)

        // 3. Dataset export allows local records only, rejecting remote records (MAC-BB-HIS-004)
        let exportFolder = tempRoot.appendingPathComponent("ExportGood", isDirectory: true)
        try await model.exportData([localRecent.id], exportFolder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportFolder.path))

        let badExport = tempRoot.appendingPathComponent("ExportRemote", isDirectory: true)
        do {
            try await model.exportData([remoteCopy.id], badExport)
            XCTFail("Exporting remote record must fail")
        } catch {}

        // 4. Cloud history retry appends attempt with `route == .cloud` and server provider (MAC-BB-CHAT-007)
        model.onBrowseHistory(HistoryQuery(filter: .all, text: "", device: .local))
        await waitUntil { model.history.contains { $0.id == localRecent.id } }

        let cloudStubProvider = StubCloudSpeech(reply: "云端重试结果")
        let cloudSession = CloudSessionService(
            provider: cloudStubProvider,
            isSignedIn: { true },
            token: { "cloud-token" },
            providerForEntry: { _ in .qwen }
        )
        controller.retry(localRecent.id, mode: .dictate, resolver: { _ in
            SessionCredential(provider: cloudStubProvider, credential: "cloud-token", route: .cloud, historyProvider: .google)
        }, cloudService: cloudSession)
        await waitUntil { model.retrying.isEmpty && (model.history.first { $0.id == localRecent.id }?.attempts.count ?? 0) == 2 }
        let retried = try XCTUnwrap(model.history.first { $0.id == localRecent.id })
        XCTAssertEqual(retried.attempts.last?.route, .cloud)
        XCTAssertEqual(retried.attempts.last?.provider, .qwen)
        XCTAssertEqual(retried.attempts.last?.text, "云端重试结果")

        // 5. Cloud learning through CorrectionController records `heytype-learn` and holds undo (MAC-BB-CHAT-006)
        var cloudLearnSettings = model.settings
        cloudLearnSettings.serviceRoute = .cloud
        cloudLearnSettings.followsProvider = true
        model.settings = cloudLearnSettings
        let learner = CorrectionController(
            model: model,
            history: controller,
            learner: CorrectionLearner(providers: []),
            cloud: { .init(provider: StubCloudLearn(term: "Claude Code"), token: { "learn-token" }) },
            loadKey: { _ in XCTFail("Cloud learning must not read BYOK key"); return nil }
        )
        var addedAddition: DictionaryAddition?
        learner.onAdded = { additions, _ in addedAddition = additions.first }
        learner.submitted(original: "试用 Cloud Code", edited: "试用 Claude Code", ids: [localRecent.id], action: "send")
        await waitUntil { addedAddition != nil && model.learningIDs.isEmpty }
        XCTAssertEqual(addedAddition?.term, "Claude Code")
        XCTAssertNotNil(dict.entry(addedAddition!.localID)?.holdUntil)

        // 6. Retention expiry deletes 12-day-old record locally WITHOUT pushing cloud delete,
        //    whereas user deletion of `localRecent` DOES record cloud delete! (MAC-BB-HIS-005)
        model.settings.historyRetention = .days7
        controller.enqueue()
        await withCheckedContinuation { c in controller.flush { c.resume() } }
        XCTAssertFalse(model.historyIndex.contains { $0.id == localExpired.id }, "Expired record purged locally")
        XCTAssertTrue(deletedForSync.isEmpty, "Retention expiry must NOT push cloud delete")

        model.onDeleteHistory(localRecent.id)
        await withCheckedContinuation { c in controller.flush { c.resume() } }
        XCTAssertEqual(deletedForSync, [localRecent.id], "User delete MUST trigger cloud delete")
    }

    // MARK: - MAC-BB-AUTH-007, 008 & MAC-BB-SEC-001, 004: Account Switch Isolation, Delete Account & Redaction

    func testMAC_BB_SEC_001_004_And_AUTH_007_008_TwoAccountSwitchIsolationDeleteAccountAndLogRedaction() async throws {
        // 1. Account deletion secondary confirmation keyword check (MAC-BB-AUTH-008)
        XCTAssertTrue(AccountDeletionConfirmation.matches("删除", language: .chinese))
        XCTAssertTrue(AccountDeletionConfirmation.matches("  删除 \n", language: .chinese))
        XCTAssertFalse(AccountDeletionConfirmation.matches("delete", language: .chinese))
        XCTAssertFalse(AccountDeletionConfirmation.matches("", language: .chinese))
        XCTAssertTrue(AccountDeletionConfirmation.matches("DELETE", language: .english))
        XCTAssertFalse(AccountDeletionConfirmation.matches("delete", language: .english))

        // 2. Log redaction check (MAC-BB-SEC-004)
        XCTAssertEqual(CloudLogRedaction.maskEmail("alice.wonder@example.com"), "a***@example.com")
        XCTAssertEqual(CloudLogRedaction.maskEmail("x@y.co"), "x***@y.co")
        XCTAssertEqual(CloudLogRedaction.maskEmail("not-an-email"), "***")
        XCTAssertFalse(CloudLogRedaction.maskEmail("secret.person@corp.internal").contains("secret.person"))

        // 3. Two-account switch isolation: User A retains remote copies on sign-out, then User B signs in ->
        //    User A's remote history copies are purged before User B sees anything, and Sync/<user_id>/ is isolated!
        let localDevice = UUID()
        let userAPhone = UUID()
        let archiveStore = LocalHistory(fileURL: tempRoot.appendingPathComponent("iso-history.json"), device: softwareDevice())
        let dict = DictionaryStore(url: tempRoot.appendingPathComponent("Dictionary/terms.json"), deviceID: localDevice)
        let model = PreferencesModel(settings: .init(), localDevice: localDevice, dictionary: dict)
        model.page = .history
        let history = HistoryController(model: model, store: archiveStore, localDevice: localDevice)
        let syncRoot = tempRoot.appendingPathComponent("Sync", isDirectory: true)
        let client = makeClient(deviceID: localDevice)
        let coordinator = CloudCoordinator(
            model: model, client: client, history: history, dictionary: dict,
            syncRoot: syncRoot, server: CloudServerAddress(url: MacCloudServer.production, source: .builtIn), defaults: defaults, hasAnyKey: { true }
        )
        defaults.set(true, forKey: "heytype.mergeWizardShown.user-A")
        defaults.set(true, forKey: "heytype.mergeWizardShown.user-B")
        coordinator.start()
        defer { coordinator.stop() }
        try? await Task.sleep(for: .milliseconds(30))

        // Local entry stays on this Mac across accounts
        let localEntry = HistoryEntry(mode: .dictate, provider: .google, appName: "Notes",
                                      text: "本机原有记录", audioDuration: 1, hasAudio: true)
        history.enqueue(.begin(localEntry, speechWAV()))
        await withCheckedContinuation { c in history.flush { c.resume() } }

        let nowMillis = Date().cloudMillis
        let currentUser = SendableBox(("user-A", "usera@example.com"))
        let deleteAccountCalled = SendableBox(false)
        MacCloudStubURLProtocol.install { req, body in
            let user = currentUser.value
            switch (req.httpMethod, req.url?.path) {
            case ("POST", "/v1/auth/email/verify"):
                return (200, Data(#"{"access_token":"at-\#(user.0)","access_expires_at":4102444800000,"refresh_token":"rt-\#(user.0)","refresh_expires_at":4102444800000,"user":{"id":"\#(user.0)","email":"\#(user.1)"},"device":{"id":"\#(localDevice.uuidString.lowercased())","history_sync":true},"consents":{"privacy":"v1","history_sync":"v1"}}"#.utf8))
            case ("GET", "/v1/config"):
                return (200, Data(#"{"features":{"dictionary_sync":true,"history_sync":true},"consent_versions":{"privacy":"v1","history_sync":"v1"}}"#.utf8))
            case ("GET", "/v1/me"):
                return (200, Data(#"{"user":{"id":"\#(user.0)","email":"\#(user.1)"},"consents":{"privacy":"v1","history_sync":"v1"},"device":{"id":"\#(localDevice.uuidString.lowercased())","history_sync":true}}"#.utf8))
            case ("GET", "/v1/devices"):
                return (200, Data(#"{"devices":[{"id":"\#(localDevice.uuidString.lowercased())","platform":"mac","name":"Mac","is_current":true}]}"#.utf8))
            case ("POST", "/v1/sync/dictionary"):
                return (200, Data(#"{"results":[],"cursor":1}"#.utf8))
            case ("GET", "/v1/sync/dictionary"):
                return (200, Data(#"{"changes":[],"cursor":1,"has_more":false}"#.utf8))
            case ("POST", "/v1/sync/history"):
                return (200, Data(#"{"results":[{"status":"ok"}],"cursor":1}"#.utf8))
            case ("GET", "/v1/sync/history"):
                if user.0 == "user-A" {
                    return (200, Data(#"{"changes":[{"id":"\#(UUID().uuidString.lowercased())","device_id":"\#(userAPhone.uuidString.lowercased())","created_at":\#(nowMillis),"updated_at":\#(nowMillis),"mode":"dictate","status":"success","text":"User A 手机隐私记录"}],"cursor":5,"has_more":false}"#.utf8))
                }
                return (200, Data(#"{"changes":[],"cursor":1,"has_more":false}"#.utf8))
            case ("POST", "/v1/auth/logout"):
                return (204, Data())
            case ("DELETE", "/v1/me"):
                let payload = (try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: String]
                XCTAssertEqual(payload?["confirm"], "DELETE")
                deleteAccountCalled.value = true
                return (204, Data())
            default:
                return (200, Data(#"{}"#.utf8))
            }
        }

        // User A signs in and syncs remote copy from User A's iPhone
        model.cloud.onVerify("usera@example.com", "123456")
        await waitUntil {
            model.cloud.account?.userID == "user-A"
                && model.historyIndex.contains(where: { $0.deviceID == userAPhone })
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: syncRoot.appendingPathComponent("user-A/state.json").path))

        // User A signs out choosing "保留在本机" (`removeSyncedCopies: false`)
        model.cloud.onSignOut(false)
        await waitUntil { !model.cloud.signedIn }
        XCTAssertTrue(model.historyIndex.contains { $0.deviceID == userAPhone }, "Kept while signed out")

        // Now User B signs in on the same Mac -> User A's remote history copies MUST be purged!
        currentUser.value = ("user-B", "userb@example.com")
        model.cloud.onVerify("userb@example.com", "654321")
        await waitUntil {
            model.cloud.account?.userID == "user-B"
                && !model.historyIndex.contains(where: { $0.deviceID == userAPhone })
                && FileManager.default.fileExists(atPath: syncRoot.appendingPathComponent("user-B/state.json").path)
        }
        XCTAssertTrue(model.historyIndex.contains { $0.id == localEntry.id }, "This Mac's own record is preserved")
        XCTAssertTrue(FileManager.default.fileExists(atPath: syncRoot.appendingPathComponent("user-A/state.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: syncRoot.appendingPathComponent("user-B/state.json").path))

        // User B deletes their account -> DELETE /v1/me, signs out, erases user-B sync dir, keeps local record
        model.cloud.onDeleteAccount()
        await waitUntil {
            deleteAccountCalled.value
                && !model.cloud.signedIn
                && !FileManager.default.fileExists(atPath: syncRoot.appendingPathComponent("user-B").path)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: syncRoot.appendingPathComponent("user-B").path))
        XCTAssertTrue(model.historyIndex.contains { $0.id == localEntry.id })
    }

    func testCloudHistoryHidesUnderlyingProviderAndModelsWhileBYOKPreservesThem() {
        var cloudAttempt = HistoryAttempt(provider: .qwen, mode: .dictate, models: ["qwen3.8-omni-flash"], text: "你好")
        cloudAttempt.route = .cloud
        XCTAssertEqual(HistoryPresentation.serviceTitle(for: cloudAttempt, fallback: .qwen, language: .chinese), "HeyType 云端")
        XCTAssertEqual(HistoryPresentation.serviceTitle(for: cloudAttempt, fallback: .qwen, language: .english), "HeyType Cloud")
        XCTAssertTrue(HistoryPresentation.displayedModels(for: cloudAttempt).isEmpty)
        XCTAssertEqual(HistoryPresentation.attemptDescription(index: 0, attempt: cloudAttempt, language: .chinese), "首次 · HeyType 云端 · 智能听写")

        var cloudSub = HistorySubmission(entryIDs: [UUID()], text: "你好", action: "enter")
        cloudSub.correctionModel = CloudSpeechProvider.learnModel
        XCTAssertNil(HistoryPresentation.displayedCorrectionModel(cloudSub))

        let byokAttempt = HistoryAttempt(provider: .qwen, mode: .dictate, models: ["qwen3.8-omni-flash"], text: "你好")
        XCTAssertEqual(HistoryPresentation.serviceTitle(for: byokAttempt, fallback: .qwen, language: .chinese), "Qwen")
        XCTAssertEqual(HistoryPresentation.displayedModels(for: byokAttempt), ["qwen3.8-omni-flash"])
        XCTAssertEqual(HistoryPresentation.attemptDescription(index: 1, attempt: byokAttempt, language: .chinese), "重试 1 · Qwen · 智能听写 · qwen3.8-omni-flash")

        var byokSub = HistorySubmission(entryIDs: [UUID()], text: "你好", action: "enter")
        byokSub.correctionModel = "qwen3.8-flash"
        XCTAssertEqual(HistoryPresentation.displayedCorrectionModel(byokSub), "qwen3.8-flash")
    }
}

private struct StubCloudSpeech: SpeechProvider {
    var id: ProviderID { .google }
    let reply: String
    func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
        request.trace.record("qwen3.8-omni-flash")
        return reply
    }
}

private struct StubCloudLearn: CorrectionProvider {
    var id: ProviderID { .google }
    let term: String?
    func identify(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> String? {
        term
    }
}
