import DictationContracts
import Foundation
@testable import HeyTypeCloud
import XCTest

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

/// CIT-35 … CIT-39: live P0–P2 end-to-end integration tests against `heytype-api` + `heytype-admin` + `heytype-fake-upstreams`
/// (plus two-way live cross-language interop with `heytype-windows` Rust `heytype-core` via `HEYTYPE_CROSS_BRIDGE_*`).
final class ExperienceUpgradeIntegrationTests: XCTestCase {
    var admin: AdminClient!

    override func setUp() async throws {
        _ = try IT.requireServer()
        guard IT.env["HEYTYPE_IT_UPGRADE"] == "1" else {
            throw XCTSkip("HEYTYPE_IT_UPGRADE not set; run against heytype-fake-upstreams with P0–P2 features enabled")
        }
        admin = try await AdminClient.signIn()
    }

    private func signedInDevice(
        _ tag: String,
        platform: String = itPrimaryPlatform,
        consents: [ConsentKind] = [.privacy, .cloudAudio]
    ) async throws -> (TestDevice, String) {
        let email = IT.uniqueEmail(tag)
        try await admin.invite([email])
        let device = try TestDevice(platform: platform)
        try await device.signInAndConsent(email, consents)
        return (device, email)
    }

    /// CIT-35 Live `/v1/audio/realtime` WebSocket across Qwen / Google / OpenAI profiles, context/dialect/preset propagation,
    /// and post-disconnect batch fallback deduplication via `Idempotency-Key = entryID` without double billing.
    func testCIT35_RealtimeWebSocketMultiProviderAndIdempotentBatchFallback() async throws {
        let (device, _) = try await signedInDevice("realtime")
        let cfg = try await device.client.config()
        XCTAssertTrue(cfg.features.realtimeWs)
        XCTAssertTrue(cfg.features.stream)
        XCTAssertTrue(cfg.features.textTasks)
        XCTAssertTrue(cfg.features.clipboardRelay)
        XCTAssertTrue(cfg.features.snippetsSync)
        XCTAssertTrue(cfg.features.pairing)

        let outcomes = OutcomeLog()
        let rtProvider = CloudRealtimeProvider(
            client: device.client,
            isEnabled: { true },
            cloudVocabulary: { false },
            onOutcome: { outcomes.append($0) }
        )

        for profile in ["standard", "dev", "openai"] {
            let restore = try await admin.setRuntime("routing") { $0["active_profile"] = profile }
            _ = try await eventually(6, interval: 0.25) {
                (try? await device.client.config().profile?.id) == profile
            }

            let entryID = UUID()
            let context = DictationContext(
                precedingText: "前文哨兵标记9941 正在讨论 tokio，",
                recentUtterance: "上句哨兵标记7712",
                appCategory: .codeTerminal
            )
            let options = RequestOptions(
                context: context,
                dialectOutput: .preserve,
                textPreset: .organizePoints
            )
            let req = ProviderRequest(
                audio: testAudio(seconds: 0.5),
                mode: .dictate,
                vocabulary: ["HeyType", "tokio"],
                languageHint: "cmn-sichuan",
                entryID: entryID,
                options: options
            )

            let token = try await device.token()
            let session = try await rtProvider.open(RealtimeRequest(req, polish: true), credential: token)
            let collector = Task<[StreamingTranscript], Never> {
                var list: [StreamingTranscript] = []
                for await item in session.updates { list.append(item) }
                return list
            }

            let frame = Data(repeating: 0, count: 3_200)
            for _ in 0..<4 {
                try await session.send(frame)
            }
            let result = try await session.finish()
            let partials = await collector.value
            XCTAssertTrue(result.finalText.contains("今天下午三点开会"), "[\(profile)] final=\(result.finalText)")
            XCTAssertFalse(result.models.isEmpty, "[\(profile)] models must be reported")
            if profile != "openai" {
                XCTAssertFalse(partials.isEmpty, "[\(profile)] expected streaming partials")
            }

            // Simulate batch fallback using the same `entryID` as `Idempotency-Key` -> zero extra billing!
            let usageAfterWS = try await device.client.config().usage
            let tokensAfterWS = try XCTUnwrap(usageAfterWS?.tokens.used)
            let audioAfterWS = try XCTUnwrap(usageAfterWS?.audioSeconds.used)

            let fallbackOptions = RequestOptions(
                context: context,
                dialectOutput: .preserve,
                textPreset: .organizePoints,
                idempotencyKey: entryID.uuidString.lowercased()
            )
            let batchReq = ProviderRequest(
                audio: testAudio(seconds: 0.5),
                mode: .dictate,
                vocabulary: ["HeyType", "tokio"],
                languageHint: "cmn-sichuan",
                entryID: entryID,
                options: fallbackOptions
            )
            let batchText = try await device.speech().process(batchReq, apiKey: try await device.token())
            XCTAssertEqual(batchText, result.finalText, "[\(profile)] idempotent batch fallback returns cached final text")

            let usageAfterBatch = try await device.client.config().usage
            XCTAssertEqual(usageAfterBatch?.tokens.used, tokensAfterWS, "[\(profile)] tokens must not be double-billed")
            XCTAssertEqual(usageAfterBatch?.audioSeconds.used, audioAfterWS, "[\(profile)] audio seconds must not be double-billed")

            let now = try await admin.runtime("routing")
            _ = try await admin.call(
                "PUT",
                "/api/v1/runtime/routing",
                json: ["value": ["active_profile": "standard"], "note": "reset", "expected_version": now.version, "confirm": "routing"]
            )
            _ = restore
        }
        _ = try await eventually(6, interval: 0.25) {
            (try? await device.client.config().profile?.id) == "standard"
        }
    }

    /// CIT-36 Pure text tasks (`input_modality: "text"`, `stream: true` SSE) work WITHOUT `cloud_audio` consent,
    /// and `rewrite_schema: "instruction_v1"` returns verified Unicode-scalar `spelling_range`.
    func testCIT36_PureTextTasksSSEWithoutCloudAudioAndInstructionV1Spelling() async throws {
        let (device, _) = try await signedInDevice("texttasks", consents: [.privacy])
        let cfg = try await device.client.config()
        let textProvider = CloudTextTaskProvider(
            client: device.client,
            features: { cfg.features }
        )

        var settings = DictationSettings()
        settings.targetLanguage = "English"
        let token = try await device.token()

        // 1. Rewrite, Ask, and Translate over SSE without `cloud_audio` consent!
        let streamedBox = StreamLog()
        let rewriteTask = try TextTaskRequest(
            mode: .rewrite,
            text: "把这份会议记录整理一下",
            instruction: "改成简洁职场风格",
            preset: .politeWork,
            settings: settings,
            entryID: UUID()
        )
        let rewriteOut = try await textProvider.run(rewriteTask, credential: token) { streamedBox.append($0) }
        XCTAssertFalse(rewriteOut.isEmpty)
        XCTAssertGreaterThanOrEqual(streamedBox.items.count, 1, "SSE must emit incremental deltas")

        let askTask = try TextTaskRequest(
            mode: .ask,
            text: "什么是零知识证明？",
            selectedText: "密码学参考段落",
            settings: settings,
            entryID: UUID()
        )
        let askOut = try await textProvider.run(askTask, credential: token) { _ in }
        XCTAssertTrue(askOut.contains("回答："), "ask output: \(askOut)")

        let transTask = try TextTaskRequest(
            mode: .translate,
            text: "明天上午十点在三楼开会",
            settings: settings,
            targetLanguage: "English",
            entryID: UUID()
        )
        let transOut = try await textProvider.run(transTask, credential: token) { _ in }
        XCTAssertTrue(transOut.contains("Translated:"), "translate output: \(transOut)")

        // 2. Structured Voice Instruction v1 (`rewrite_schema: "instruction_v1"`) spelling range verification!
        var ext = HeyTypeExtension(entryId: UUID().uuidString.lowercased(), vocabulary: VocabularySource.none)
        ext.inputModality = "text"
        ext.rewriteSchema = CloudSpeechProvider.rewriteSchema
        let body = ChatRequest(
            model: "heytype-rewrite",
            messages: [ChatMessage(content: .parts([.text("同云密布"), .text("第一个字改成彤云的彤怎么写")]))],
            stream: false,
            heytype: ext
        )
        let resp = try await device.client.chat(body, idempotencyKey: UUID().uuidString.lowercased())
        XCTAssertEqual(resp.text, "彤云密布")
        XCTAssertEqual(resp.heytype?.rewriteKind, "spelling")
        XCTAssertEqual(resp.heytype?.spellingRange?.start, 0)
        XCTAssertEqual(resp.heytype?.spellingRange?.length, 1)

        let traceReq = ProviderRequest(audio: testAudio(), mode: .rewrite)
        traceReq.trace.recordCloudRewrite(resp.heytype, text: resp.text ?? "")
        XCTAssertEqual(traceReq.trace.spellingRange, 0..<1)
    }

    /// CIT-37 E2EE Clipboard Relay (text + binary PNG image with `+` in Base64 query + long-polling wakeup)
    /// and 6-digit X25519 commit-reveal temporary pairing + `clipboard_only` scope enforcement & device revocation.
    func testCIT37_E2EEClipboardLongPollAnd6DigitPairingIsolation() async throws {
        let email = IT.uniqueEmail("clippair")
        try await admin.invite([email])
        let phone = try TestDevice(platform: "ios", name: "主力 iPhone")
        try await phone.signInAndConsent(email)
        let mac = try TestDevice(platform: "mac", name: "主力 Mac")
        try await mac.signIn(email)

        let rawPhoneUserID = await phone.account.account?.userID
        let userID = try XCTUnwrap(rawPhoneUserID)
        let phoneClip = ClipboardRelayClient(client: phone.client)
        let macClip = ClipboardRelayClient(client: mac.client)

        let masterKey = ClipboardCrypto.generateMasterKey()
        let recovery = try ClipboardCrypto.recoveryCode(forKey: masterKey)
        let qr = try ClipboardCrypto.qrCode(forKey: masterKey)
        XCTAssertEqual(try ClipboardCrypto.decodeRecoveryCode(recovery), masterKey)
        XCTAssertEqual(try ClipboardCrypto.decodeRecoveryCode(qr), masterKey)

        // Bootstrap cursor without replaying historical items.
        let boot = try await macClip.latest(channel: .account, afterSeq: nil)
        XCTAssertTrue(boot.items.isEmpty)

        // Start long-poll on Mac (`waitSec: 6`), then upload from iPhone 250ms later.
        let pollTask = Task<ClipboardLatestResponse, Error> {
            try await macClip.latest(channel: .account, afterSeq: boot.nextSeq, waitSec: 6)
        }
        try await Task.sleep(nanoseconds: 250_000_000)

        let secretText = "剪贴板密文哨兵8823 👍🏻\n第二行不外泄"
        let textReceipt = try await phoneClip.uploadText(
            channel: .account,
            userID: userID,
            senderDeviceID: phone.identity.apiID,
            text: secretText,
            key: masterKey
        )
        let polledText = try await pollTask.value
        XCTAssertEqual(polledText.items.count, 1)
        let decryptedText = try await macClip.decryptItem(polledText.items[0], userID: userID, key: masterKey)
        XCTAssertEqual(decryptedText.text, secretText)
        XCTAssertEqual(polledText.items[0].id, textReceipt.id)

        // Binary PNG upload with a 12-byte nonce whose Base64 deliberately contains `+` (`+/++/++/++/++AQID` prefix)!
        let plusNonce = Data([0xFB, 0xEF, 0xBE, 0xFB, 0xEF, 0xBE, 0xFB, 0xEF, 0xBE, 0x01, 0x02, 0x03])
        XCTAssertTrue(plusNonce.base64EncodedString().contains("+"))
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xAA, 0xBB, 0xCC, 0xDD])
        let imgReceipt = try await phoneClip.uploadImage(
            channel: .account,
            userID: userID,
            senderDeviceID: phone.identity.apiID,
            mime: "image/png",
            imageData: pngBytes,
            key: masterKey,
            nonce: plusNonce
        )
        let polledImg = try await macClip.latest(channel: .account, afterSeq: polledText.nextSeq)
        let imgItem = try XCTUnwrap(polledImg.items.first { $0.id == imgReceipt.id })
        let decryptedImg = try await macClip.decryptItem(imgItem, userID: userID, key: masterKey)
        XCTAssertEqual(decryptedImg.mime, "image/png")
        XCTAssertEqual(decryptedImg.body, pngBytes)

        // 6-digit temporary pairing commit-reveal flow (`PairingIssuerFlow` <-> unauthenticated `PairingClaimerFlow`).
        let guestSession = URLSession(configuration: {
            let c = URLSessionConfiguration.ephemeral
            c.httpAdditionalHeaders = ["X-Forwarded-For": TestDevice.nextAddress()]
            return c
        }())
        let guestTransport = CloudTransport(
            baseURL: try IT.requireServer(),
            clientHeader: "mac/0.7.3 (44)",
            session: guestSession,
            timeout: 30
        )

        let issuer = try await PairingIssuerFlow.start(api: PairingClient(client: phone.client))
        XCTAssertEqual(issuer.code.count, 6)

        let claimer = try await PairingClaimerFlow.claim(
            api: PairingClient(transport: guestTransport),
            code: issuer.code,
            deviceName: "访客会议室 Mac",
            platform: "mac"
        )
        let s1 = try await issuer.advance()
        XCTAssertEqual(s1.status, .nonced)
        let s2 = try await claimer.advance()
        XCTAssertEqual(s2.status, .revealed)
        let s3 = try await issuer.advance()
        XCTAssertEqual(s3.status, .revealed)

        let rawIssuerDerived = await issuer.derived
        let rawClaimerDerived = await claimer.derived
        let issuerDerived = try XCTUnwrap(rawIssuerDerived)
        let claimerDerived = try XCTUnwrap(rawClaimerDerived)
        XCTAssertEqual(issuerDerived.formattedSAS, claimerDerived.formattedSAS)
        XCTAssertEqual(issuerDerived.key, claimerDerived.key)

        let approvedStatus = try await issuer.approve()
        XCTAssertEqual(approvedStatus.status, .approved)
        let claimApproved = try await claimer.advance()
        XCTAssertEqual(claimApproved.status, .approved)
        XCTAssertNotNil(claimApproved.session, "first poll delivers one-time session tokens")

        // Second poll must NOT re-deliver session tokens!
        let secondPoll = try await PairingClient(transport: guestTransport).claimerStatus(
            pairingID: claimer.pairingID,
            claimToken: claimer.claimToken
        )
        XCTAssertNil(secondPoll.session, "tokens are delivered at most once")

        let rawApprovedSession = await claimer.approvedSession
        let tempStored = try XCTUnwrap(rawApprovedSession)
        let initialAccess = await claimer.initialAccessToken
        let tempStore = InMemoryTemporaryPairingStore()
        let guestInfo = CloudDeviceInfo(
            id: tempStored.deviceID,
            platform: "mac",
            model: "Mac15,3",
            osVersion: "15.2",
            appVersion: "0.7.3 (44)",
            name: "访客会议室 Mac"
        )
        let guest = IsolatedTemporaryCloudSession(
            transport: guestTransport,
            store: tempStore,
            deviceInfo: { guestInfo }
        )
        try await guest.activate(tempStored, initialAccessToken: initialAccess)

        // Verify `GET /v1/me` redacted view & token refresh preserving 24h cap and `clipboard_only` scope!
        let meBefore = try await guest.client.me()
        XCTAssertEqual(meBefore.scope, "clipboard_only")
        XCTAssertEqual(meBefore.pairingId, issuer.pairingID)
        XCTAssertTrue((meBefore.user?.email ?? meBefore.email ?? "").contains("*"), "email must be masked")

        let oldAccess = try await guest.account.validAccessToken()
        let refreshedAccess = try await guest.account.validAccessToken(after: oldAccess)
        XCTAssertNotEqual(refreshedAccess, oldAccess)
        let afterRefresh = try XCTUnwrap(try tempStore.load())
        XCTAssertLessThanOrEqual(afterRefresh.refreshExpiresAt, tempStored.expiresAt)

        // Pairing channel works bidirectionally; `account` channel and non-whitelisted endpoints return 403!
        let pairCh = ClipboardChannel.pairing(issuer.pairingID)
        let guestBoot = try await guest.clipboard.latest(channel: pairCh, afterSeq: nil)
        _ = try await phoneClip.uploadText(
            channel: pairCh,
            userID: userID,
            senderDeviceID: phone.identity.apiID,
            text: "仅给临时电脑的片段",
            key: issuerDerived.key
        )
        let guestGot = try await guest.clipboard.latest(channel: pairCh, afterSeq: guestBoot.nextSeq)
        XCTAssertEqual(guestGot.items.count, 1)
        let guestPlain = try await guest.clipboard.decryptItem(guestGot.items[0], userID: userID, key: claimerDerived.key)
        XCTAssertEqual(guestPlain.text, "仅给临时电脑的片段")

        do {
            _ = try await guest.clipboard.latest(channel: .account, afterSeq: nil)
            XCTFail("clipboard_only must not read account channel")
        } catch let CloudClientError.api(err) {
            XCTAssertEqual(err.status, 403)
        }

        for check in [
            { _ = try await guest.client.config() },
            { try await guest.client.deleteAccount() },
            { _ = try await guest.client.pull("snippets", cursor: 0, as: RemoteSnippetEntry.self) },
        ] as [() async throws -> Void] {
            do {
                try await check()
                XCTFail("expected 403 scope_restricted")
            } catch let CloudClientError.api(err) {
                XCTAssertEqual(err.status, 403)
                XCTAssertEqual(err.code, "scope_restricted")
            }
        }

        // Phone sees `temporary == true` in device list and revokes it immediately.
        let devs = try await phone.client.devices()
        let tempDev = try XCTUnwrap(devs.first { $0.id.lowercased() == tempStored.deviceID.lowercased() })
        XCTAssertEqual(tempDev.temporary, true)
        try await phone.client.removeDevice(tempDev.id, deleteHistory: false)

        do {
            _ = try await guest.client.me()
            XCTFail("expected revoked temporary session")
        } catch CloudClientError.signInRequired {
            // `CloudClient` maps 401 `session_revoked` to `.signInRequired` and ends the local session.
        }
    }

    /// CIT-38 Snippets incremental push, pull, LWW update, and tombstone deletion across devices.
    func testCIT38_SnippetsLWWIncrementalSync() async throws {
        let email = IT.uniqueEmail("snippets")
        try await admin.invite([email])
        let a = try TestDevice(platform: "ios", name: "iPhone")
        try await a.signInAndConsent(email)
        let b = try TestDevice(platform: "mac", name: "Mac")
        try await b.signIn(email)

        let storeA = SnippetsStore(url: a.dir.appendingPathComponent("snippets.json"), deviceID: a.identity.id)
        let storeB = SnippetsStore(url: b.dir.appendingPathComponent("snippets.json"), deviceID: b.identity.id)
        let syncA = SnippetsSync(client: a.client, store: storeA, state: try await a.syncState())
        let syncB = SnippetsSync(client: b.client, store: storeB, state: try await b.syncState())

        let dz = try XCTUnwrap(storeA.add(triggerCode: "dz", content: "北京市海淀区 1 号", sortOrder: 0))
        let yx = try XCTUnwrap(storeA.add(triggerCode: "yx", content: "hello@heytype.example", sortOrder: 1))
        let r1 = try await syncA.run()
        XCTAssertEqual(r1.pushed, 2)

        let r2 = try await syncB.run()
        XCTAssertEqual(r2.pulled, 2)
        XCTAssertEqual(storeB.entry(dz.id)?.content, "北京市海淀区 1 号")
        XCTAssertEqual(storeB.entry(yx.id)?.content, "hello@heytype.example")

        // Edit `dz` and delete `yx` on Mac, then sync back to iPhone.
        _ = try XCTUnwrap(storeB.update(id: dz.id, triggerCode: "dz", content: "上海市静安区 99 号", sortOrder: 0))
        let delAt = try XCTUnwrap(storeB.remove(yx.id))
        syncB.recordDeletion(yx.id, at: delAt)
        _ = try await syncB.run()

        _ = try await syncA.run()
        XCTAssertEqual(storeA.entry(dz.id)?.content, "上海市静安区 99 号")
        XCTAssertNil(storeA.entry(yx.id))
    }

    /// CIT-39 Two-phase live cross-language bridge (`Swift iOS/Mac ⇄ Live Go Server ⇄ Rust Windows`).
    func testCIT39_CrossLanguageBridgeWithWindowsRust() async throws {
        guard let phase = IT.env["HEYTYPE_CROSS_BRIDGE_PHASE"],
              let bridgePath = IT.env["HEYTYPE_CROSS_BRIDGE_FILE"] else {
            throw XCTSkip("Cross-language bridge phase not active")
        }
        let bridgeURL = URL(fileURLWithPath: bridgePath)

        struct BridgeState: Codable {
            var email: String
            var userID: String
            var iosDeviceID: String
            var iosAccessToken: String
            var iosRefreshToken: String
            var iosRefreshExpiresAt: Int64
            var recoveryCode: String
            var iosTextItemID: String
            var iosImageItemID: String
            var snippetDzID: String
            var snippetYxID: String
            var pairingID: String
            var pairingCode: String
            var issuerPrivBase64: String
            var issuerPubBase64: String
            var issuerNonceBase64: String
            var winTextItemID: String?
            var winImageItemID: String?
            var winPairingTextItemID: String?
            var winSASDisplay: String?
            var winTempDeviceID: String?
            var claimerPubBase64: String?
            var claimerNonceBase64: String?
        }

        if phase == "swift_init" {
            let (phone, email) = try await signedInDevice("xlang", platform: "ios")
            let rawPhoneUserID = await phone.account.account?.userID
        let userID = try XCTUnwrap(rawPhoneUserID)
            let tokens = try XCTUnwrap(try phone.tokens.load())
            let accessToken = try await phone.token()

            // 1. E2EE Clipboard text + PNG image uploaded by Swift iOS.
            let masterKey = ClipboardCrypto.generateMasterKey()
            let recovery = try ClipboardCrypto.recoveryCode(forKey: masterKey)
            let clip = ClipboardRelayClient(client: phone.client)
            let textRec = try await clip.uploadText(
                channel: .account,
                userID: userID,
                senderDeviceID: phone.identity.apiID,
                text: "跨端文字 iOS->Windows 🚀\n第二行",
                key: masterKey
            )
            let plusNonce = Data([0xFB, 0xEF, 0xBE, 0xFB, 0xEF, 0xBE, 0xFB, 0xEF, 0xBE, 0x04, 0x05, 0x06])
            let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x11, 0x22, 0x33, 0x44])
            let imgRec = try await clip.uploadImage(
                channel: .account,
                userID: userID,
                senderDeviceID: phone.identity.apiID,
                mime: "image/png",
                imageData: png,
                key: masterKey,
                nonce: plusNonce
            )

            // 2. Snippets uploaded by Swift iOS.
            let store = SnippetsStore(url: phone.dir.appendingPathComponent("snippets.json"), deviceID: phone.identity.id)
            let sync = SnippetsSync(client: phone.client, store: store, state: try await phone.syncState())
            let dz = try XCTUnwrap(store.add(triggerCode: "dz", content: "北京市海淀区 1 号", sortOrder: 0))
            let yx = try XCTUnwrap(store.add(triggerCode: "yx", content: "team@heytype.example", sortOrder: 1))
            _ = try await sync.run()

            // 3. 6-digit Temporary Pairing code issued by Swift iOS.
            let issuerKP = PairingKeyPair()
            let issuerNonce = PairingCrypto.generateNonce()
            let created = try await PairingClient(client: phone.client).createCode(issuerPub: issuerKP.publicKey)

            let state = BridgeState(
                email: email,
                userID: userID,
                iosDeviceID: phone.identity.apiID,
                iosAccessToken: accessToken,
                iosRefreshToken: tokens.refreshToken,
                iosRefreshExpiresAt: tokens.refreshExpiresAt,
                recoveryCode: recovery,
                iosTextItemID: textRec.id,
                iosImageItemID: imgRec.id,
                snippetDzID: dz.id.uuidString.lowercased(),
                snippetYxID: yx.id.uuidString.lowercased(),
                pairingID: created.pairingId.lowercased(),
                pairingCode: created.code,
                issuerPrivBase64: issuerKP.privateKey.base64EncodedString(),
                issuerPubBase64: issuerKP.publicKeyBase64,
                issuerNonceBase64: issuerNonce.base64EncodedString()
            )
            let encoded = try JSONEncoder().encode(state)
            try encoded.write(to: bridgeURL)
        } else if phase == "swift_verify" {
            let state = try JSONDecoder().decode(BridgeState.self, from: Data(contentsOf: bridgeURL))
            let tokenStore = InMemorySessionTokenStore()
            try tokenStore.save(StoredSession(
                userID: state.userID,
                email: state.email,
                deviceID: state.iosDeviceID,
                refreshToken: state.iosRefreshToken,
                refreshExpiresAt: state.iosRefreshExpiresAt
            ))
            let info = CloudDeviceInfo(
                id: state.iosDeviceID,
                platform: "ios",
                model: "iPhone16,1",
                osVersion: "18.2",
                appVersion: "0.2.0 (40)",
                name: "测试 iPhone"
            )
            let transport = CloudTransport(baseURL: try IT.requireServer(), clientHeader: "ios/0.2.0 (40)", timeout: 30)
            let account = AccountSession(transport: transport, store: tokenStore, deviceInfo: { info })
            await account.reloadFromStore(initialAccessToken: (state.iosAccessToken, Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000))
            let client = CloudClient(transport: transport, account: account)

            // 1. Decrypt E2EE text & PNG uploaded by Rust Windows on `.account`!
            let masterKey = try ClipboardCrypto.decodeRecoveryCode(state.recoveryCode)
            let clip = ClipboardRelayClient(client: client)
            let latest = try await clip.latest(channel: .account, afterSeq: 0)
            let winTextID = try XCTUnwrap(state.winTextItemID)
            let winImgID = try XCTUnwrap(state.winImageItemID)
            let winTextItem = try XCTUnwrap(latest.items.first { $0.id == winTextID })
            let winImgItem = try XCTUnwrap(latest.items.first { $0.id == winImgID })

            let plainText = try await clip.decryptItem(winTextItem, userID: state.userID, key: masterKey)
            XCTAssertEqual(plainText.text, "跨端文字 Windows->iOS/Mac 🪟\nRust 加密")

            let plainImg = try await clip.decryptItem(winImgItem, userID: state.userID, key: masterKey)
            XCTAssertEqual(plainImg.mime, "image/png")
            XCTAssertEqual(plainImg.body, Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x77, 0x88, 0x99, 0xAA]))

            // 2. Pull Snippets updated & deleted by Rust Windows!
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xlang-verify-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = SnippetsStore(url: dir.appendingPathComponent("snippets.json"), deviceID: UUID(uuidString: state.iosDeviceID)!)
            let syncState = SyncStateStore(root: dir.appendingPathComponent("Sync"), userID: state.userID)
            let sync = SnippetsSync(client: client, store: store, state: syncState)
            _ = try await sync.run()
            XCTAssertEqual(store.entry(UUID(uuidString: state.snippetDzID)!)?.content, "上海市浦东新区 88 号 (Windows 更新)")
            XCTAssertNil(store.entry(UUID(uuidString: state.snippetYxID)!))

            // 3. Verify Swift PairingCrypto derives the EXACT same SAS & 32-byte HKDF key as Rust Windows and decrypts Windows's pairing-channel clipboard!
            let issuerPriv = try XCTUnwrap(Data(base64Encoded: state.issuerPrivBase64))
            let issuerPub = try XCTUnwrap(Data(base64Encoded: state.issuerPubBase64))
            let issuerNonce = try XCTUnwrap(Data(base64Encoded: state.issuerNonceBase64))
            let claimerPub = try XCTUnwrap(state.claimerPubBase64.flatMap { Data(base64Encoded: $0) })
            let claimerNonce = try XCTUnwrap(state.claimerNonceBase64.flatMap { Data(base64Encoded: $0) })

            let swiftDerived = try PairingCrypto.derive(
                privateKey: issuerPriv,
                peerPublicKey: claimerPub,
                issuerPub: issuerPub,
                claimerPub: claimerPub,
                issuerNonce: issuerNonce,
                claimerNonce: claimerNonce
            )
            XCTAssertEqual(swiftDerived.formattedSAS, state.winSASDisplay, "Swift and Rust SAS codes must match!")

            let pairLatest = try await clip.latest(channel: .pairing(state.pairingID), afterSeq: 0)
            let pairItemID = try XCTUnwrap(state.winPairingTextItemID)
            let pairItem = try XCTUnwrap(pairLatest.items.first { $0.id == pairItemID })
            let pairPlain = try await clip.decryptItem(pairItem, userID: state.userID, key: swiftDerived.key)
            XCTAssertEqual(pairPlain.text, "临时配对通道 Windows->iOS 🔒")

            // 4. Verify Windows temporary device appears in `GET /v1/devices` with `temporary == true` and revoke it!
            let tempDevID = try XCTUnwrap(state.winTempDeviceID)
            let devices = try await client.devices()
            let winTemp = try XCTUnwrap(devices.first { $0.id.lowercased() == tempDevID.lowercased() })
            XCTAssertEqual(winTemp.temporary, true)
            try await client.removeDevice(winTemp.id, deleteHistory: false)
        } else {
            XCTFail("Unknown HEYTYPE_CROSS_BRIDGE_PHASE: \(phase)")
        }
    }
}

private final class StreamLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.withLock { values.append(value) } }
    var items: [String] { lock.withLock { values } }
}
