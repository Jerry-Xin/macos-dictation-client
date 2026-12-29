import DictationContracts
import Foundation
@testable import HeyTypeCloud
import XCTest

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

final class CryptoAndP1P2Tests: XCTestCase {
    private static func hexToData(_ hex: String) -> Data {
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            let byte = UInt8(hex[index..<next], radix: 16)!
            data.append(byte)
            index = next
        }
        return data
    }

    private static func dataToHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - P1-1 & P2-4: Exact `coordination/vectors/crypto.json` Clipboard Vectors

    func testClipboardCryptoMatchesFrozenVectorsByteForByte() throws {
        let masterKey = Self.hexToData("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
        let expectedRecovery = "AAAQE-AYEAU-DAOCA-JBIFQ-YDIOB-4IBCE-QTCQK-RMFYY-DENBW-HA5DY-PWGDI"
        let expectedQR = "heytype-clip:v1:AAAQEAYEAUDAOCAJBIFQYDIOB4IBCEQTCQKRMFYYDENBWHA5DYPWGDI"

        XCTAssertEqual(try ClipboardCrypto.recoveryCode(forKey: masterKey), expectedRecovery)
        XCTAssertEqual(try ClipboardCrypto.qrCode(forKey: masterKey), expectedQR)
        XCTAssertEqual(try ClipboardCrypto.decodeRecoveryCode(expectedRecovery), masterKey)
        XCTAssertEqual(try ClipboardCrypto.decodeRecoveryCode(expectedQR), masterKey)
        XCTAssertEqual(
            try ClipboardCrypto.decodeRecoveryCode("  aaaqe ayeau-daoca jbifq ydiob 4ibce qtcqk rmfyy denbw ha5dy pwgdi \n"),
            masterKey
        )

        // Checksum tamper & invalid format rejection
        let tampered = "AAAQE-AYEAU-DAOCA-JBIFQ-YDIOB-4IBCE-QTCQK-RMFYY-DENBW-HA5DY-PWGDJ"
        XCTAssertThrowsError(try ClipboardCrypto.decodeRecoveryCode(tampered)) { error in
            XCTAssertEqual(error as? ClipboardCryptoError, .invalidRecoveryCode)
        }
        XCTAssertThrowsError(try ClipboardCrypto.decodeRecoveryCode("AAAQE-SHORT")) { error in
            XCTAssertEqual(error as? ClipboardCryptoError, .invalidRecoveryCode)
        }

        // Vector Item 0: text/plain
        let nonce = try XCTUnwrap(Data(base64Encoded: "QEFCQ0RFRkdISUpL"))
        let userID = "11111111-1111-4111-8111-111111111111"
        let deviceID = "22222222-2222-4222-8222-222222222222"
        let itemID = "33333333-3333-4333-8333-333333333333"

        let textAAD = ClipboardCrypto.aad(userID: userID, senderDeviceID: deviceID, itemID: itemID, kind: .text)
        XCTAssertEqual(
            String(decoding: textAAD, as: UTF8.self),
            "v1|11111111-1111-4111-8111-111111111111|22222222-2222-4222-8222-222222222222|33333333-3333-4333-8333-333333333333|text"
        )
        let textBody = Self.hexToData("e4bda0e5a5bd204865795479706520f09f918df09f8fbb0ae7acace4ba8ce8a18c")
        let textPlaintext = try ClipboardCrypto.packPlaintext(mime: "text/plain", body: textBody)
        XCTAssertEqual(
            Self.dataToHex(textPlaintext),
            "0a746578742f706c61696ee4bda0e5a5bd204865795479706520f09f918df09f8fbb0ae7acace4ba8ce8a18c"
        )
        let expectedTextCipherB64 = "6M3LW1IT92+srXnSJsT2/sTmGjnOYXZTEme+egaeHUQXs/lLchU77q0cquNJJ0eZ5Hu26xxePWuCtPgZ"
        let textEnv = try ClipboardCrypto.encrypt(
            mime: "text/plain",
            body: textBody,
            key: masterKey,
            aad: textAAD,
            nonce: nonce
        )
        XCTAssertEqual(textEnv.cipherBase64, expectedTextCipherB64)
        let openedText = try ClipboardCrypto.decrypt(
            cipher: textEnv.cipher,
            nonce: nonce,
            key: masterKey,
            aad: textAAD,
            expectedKind: .text
        )
        XCTAssertEqual(openedText.mime, "text/plain")
        XCTAssertEqual(openedText.body, textBody)
        XCTAssertEqual(openedText.text, "你好 HeyType 👍🏻\n第二行")

        // Vector Item 1: image/png
        let imageAAD = ClipboardCrypto.aad(userID: userID, senderDeviceID: deviceID, itemID: itemID, kind: .image)
        XCTAssertEqual(
            String(decoding: imageAAD, as: UTF8.self),
            "v1|11111111-1111-4111-8111-111111111111|22222222-2222-4222-8222-222222222222|33333333-3333-4333-8333-333333333333|image"
        )
        let imageBody = Self.hexToData("89504e470d0a1a0a")
        let imagePlaintext = try ClipboardCrypto.packPlaintext(mime: "image/png", body: imageBody)
        XCTAssertEqual(Self.dataToHex(imagePlaintext), "09696d6167652f706e6789504e470d0a1a0a")
        let expectedImageCipherB64 = "69DDQkFZqHOjo55m1SMeUWPMKhOGLuh96dqzPRqxfdYleQ=="
        let imageEnv = try ClipboardCrypto.encrypt(
            mime: "image/png",
            body: imageBody,
            key: masterKey,
            aad: imageAAD,
            nonce: nonce
        )
        XCTAssertEqual(imageEnv.cipherBase64, expectedImageCipherB64)
        let openedImage = try ClipboardCrypto.decrypt(
            cipher: imageEnv.cipher,
            nonce: nonce,
            key: masterKey,
            aad: imageAAD,
            expectedKind: .image
        )
        XCTAssertEqual(openedImage.mime, "image/png")
        XCTAssertEqual(openedImage.body, imageBody)

        // Tampered AAD or wrong key must fail with decryptionFailed
        XCTAssertThrowsError(
            try ClipboardCrypto.decrypt(cipher: textEnv.cipher, nonce: nonce, key: masterKey, aad: imageAAD, expectedKind: .text)
        ) { error in
            XCTAssertEqual(error as? ClipboardCryptoError, .decryptionFailed)
        }
        let wrongKey = ClipboardCrypto.generateMasterKey()
        XCTAssertThrowsError(
            try ClipboardCrypto.decrypt(cipher: textEnv.cipher, nonce: nonce, key: wrongKey, aad: textAAD, expectedKind: .text)
        ) { error in
            XCTAssertEqual(error as? ClipboardCryptoError, .decryptionFailed)
        }
    }

    // MARK: - P2-4: Exact `coordination/vectors/crypto.json` Pairing Vectors

    func testPairingCryptoMatchesFrozenVectorsByteForByteAndRejectsZeroSharedSecret() throws {
        let issuerPriv = Self.hexToData("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")
        let claimerPriv = Self.hexToData("8182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9fa0")
        let issuerNonce = try XCTUnwrap(Data(base64Encoded: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8="))
        let claimerNonce = try XCTUnwrap(Data(base64Encoded: "YGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn8="))

        let issuerKeys = try PairingKeyPair(privateKey: issuerPriv)
        let claimerKeys = try PairingKeyPair(privateKey: claimerPriv)
        XCTAssertEqual(issuerKeys.publicKeyBase64, "B6N8vBQgk8i3VdwbEOhstCY3StFqqFPtC9/AsrhtHHw=")
        XCTAssertEqual(claimerKeys.publicKeyBase64, "iDGGuAC0HVzwQpaV2ps8xPMo680YSm5IL6V4wQPwbHc=")

        let commit = try PairingCrypto.claimerCommit(claimerPub: claimerKeys.publicKey, claimerNonce: claimerNonce)
        XCTAssertEqual(commit.base64EncodedString(), "0xu5Out0kCDLcJr0s28vpROARXliAciz6YYbDoh+pdU=")
        XCTAssertTrue(try PairingCrypto.verifyCommit(commit, claimerPub: claimerKeys.publicKey, claimerNonce: claimerNonce))
        XCTAssertFalse(try PairingCrypto.verifyCommit(commit, claimerPub: issuerKeys.publicKey, claimerNonce: claimerNonce))

        let sharedIssuer = try PairingCrypto.sharedSecret(privateKey: issuerKeys.privateKey, peerPublicKey: claimerKeys.publicKey)
        let sharedClaimer = try PairingCrypto.sharedSecret(privateKey: claimerKeys.privateKey, peerPublicKey: issuerKeys.publicKey)
        XCTAssertEqual(sharedIssuer, sharedClaimer)
        XCTAssertEqual(Self.dataToHex(sharedIssuer), "c639664aff13ee2696db677b30b74d56103f38953ef4b5c50b87e2ac31b37367")

        let issuerDerived = try PairingCrypto.derive(
            privateKey: issuerKeys.privateKey,
            peerPublicKey: claimerKeys.publicKey,
            issuerPub: issuerKeys.publicKey,
            claimerPub: claimerKeys.publicKey,
            issuerNonce: issuerNonce,
            claimerNonce: claimerNonce
        )
        let claimerDerived = try PairingCrypto.derive(
            privateKey: claimerKeys.privateKey,
            peerPublicKey: issuerKeys.publicKey,
            issuerPub: issuerKeys.publicKey,
            claimerPub: claimerKeys.publicKey,
            issuerNonce: issuerNonce,
            claimerNonce: claimerNonce
        )
        XCTAssertEqual(issuerDerived, claimerDerived)
        XCTAssertEqual(issuerDerived.sas, "576084")
        XCTAssertEqual(issuerDerived.formattedSAS, "576 084")
        XCTAssertEqual(Self.dataToHex(issuerDerived.key), "57a1a162d697bf0d35f8d33bcc7f8125dc5513b73532e1867546110fb6f232b2")

        // All-zero peer public key (low-order point yielding all-zero shared secret) MUST be rejected.
        let allZeroPub = Data(repeating: 0, count: 32)
        XCTAssertThrowsError(try PairingCrypto.sharedSecret(privateKey: issuerKeys.privateKey, peerPublicKey: allZeroPub)) { error in
            XCTAssertEqual(error as? PairingCryptoError, .invalidPublicKey)
        }
    }

    // MARK: - ClipboardRelayClient Wire Tests

    func testClipboardRelayClientTextAndImageEndpointsWithBase64QueryEncoding() async throws {
        let (client, _) = stubStack()
        await client.account.setAccessTokenForTesting("tok", expiresAt: Date().addingTimeInterval(600).cloudMillis)
        let relay = ClipboardRelayClient(client: client)
        let key = Self.hexToData("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
        let uid = "11111111-1111-4111-8111-111111111111"
        let did = "22222222-2222-4222-8222-222222222222"
        let textID = UUID(uuidString: "33333333-3333-4333-8333-333333333335")!
        let imgID = UUID(uuidString: "33333333-3333-4333-8333-333333333336")!
        // Nonce whose Base64 contains `+`, `/`, and `=` if padded or special chars: 0xfb, 0xff, 0xfe...
        let specialNonce = Data([0xfb, 0xef, 0xff, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0xfb, 0xff])
        XCTAssertTrue(specialNonce.base64EncodedString().contains("+") || specialNonce.base64EncodedString().contains("/"))

        let storedImageCipher = Box(Data())
        let storedTextBody = Box([String: Any]())

        StubProtocol.install { req, body in
            let path = req.url!.path
            if req.httpMethod == "POST", path == "/v1/clipboard/relay" {
                if req.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream" {
                    let rawQuery = req.url?.query ?? ""
                    XCTAssertFalse(rawQuery.contains("+"), "Base64 + must be percent-encoded in URL query")
                    storedImageCipher.mutate { $0 = body ?? Data() }
                    return .init(status: 200, json: ["id": imgID.uuidString.lowercased(), "seq": 59, "expires_at": 1766880961000])
                }
                let parsed = jsonBody(body)
                storedTextBody.mutate { $0 = parsed }
                return .init(status: 200, json: ["id": textID.uuidString.lowercased(), "seq": 58, "expires_at": 1766881860000])
            }
            if req.httpMethod == "GET", path == "/v1/clipboard/relay/latest" {
                let query = req.url?.query ?? ""
                if !query.contains("after_seq=") {
                    return .init(status: 200, json: ["items": [], "next_seq": 57])
                }
                let textCipher = storedTextBody.value["cipher_b64"] as? String ?? ""
                let textNonce = storedTextBody.value["nonce_b64"] as? String ?? ""
                return .init(status: 200, json: [
                    "items": [
                        [
                            "id": textID.uuidString.lowercased(),
                            "channel": "account",
                            "sender_device_id": did,
                            "kind": "text",
                            "nonce_b64": textNonce,
                            "cipher_b64": textCipher,
                            "byte_size": 48,
                            "seq": 58,
                            "created_at": 1766880060000,
                            "expires_at": 1766881860000,
                        ],
                        [
                            "id": imgID.uuidString.lowercased(),
                            "channel": "account",
                            "sender_device_id": did,
                            "kind": "image",
                            "nonce_b64": specialNonce.base64EncodedString(),
                            "byte_size": storedImageCipher.value.count,
                            "seq": 59,
                            "created_at": 1766880061000,
                            "expires_at": 1766880961000,
                        ],
                    ],
                    "next_seq": 59,
                ])
            }
            if req.httpMethod == "DELETE" {
                return .init(status: 204, json: nil)
            }
            return apiError(404, "not_found")
        }

        let r1 = try await relay.uploadText(id: textID, channel: .account, userID: uid, senderDeviceID: did, text: "跨端闪贴测试", key: key)
        XCTAssertEqual(r1.seq, 58)
        let r2 = try await relay.uploadImage(
            id: imgID,
            channel: .account,
            userID: uid,
            senderDeviceID: did,
            mime: "image/png",
            imageData: Data([0x89, 0x50, 0x4E, 0x47]),
            key: key,
            nonce: specialNonce
        )
        XCTAssertEqual(r2.seq, 59)

        let bootstrap = try await relay.latest(channel: .account, afterSeq: nil)
        XCTAssertTrue(bootstrap.items.isEmpty)
        XCTAssertEqual(bootstrap.nextSeq, 57)

        let poll = try await relay.latest(channel: .account, afterSeq: 57, waitSec: 15)
        XCTAssertEqual(poll.items.count, 2)
        let decText = try await relay.decryptItem(poll.items[0], userID: uid, key: key)
        XCTAssertEqual(decText.text, "跨端闪贴测试")

        let decImg = try ClipboardCrypto.decrypt(
            cipher: storedImageCipher.value,
            nonce: specialNonce,
            key: key,
            aad: ClipboardCrypto.aad(userID: uid, senderDeviceID: did, itemID: imgID.uuidString, kind: .image),
            expectedKind: .image
        )
        XCTAssertEqual(decImg.mime, "image/png")
        XCTAssertEqual(decImg.body, Data([0x89, 0x50, 0x4E, 0x47]))

        try await relay.deleteItem(id: textID.uuidString, channel: .account)
    }

    // MARK: - Pairing End-to-End Commit-Reveal & Isolated Temporary Session

    func testPairingCommitRevealHandshakeAndIsolatedTemporarySessionLifecycle() async throws {
        let (phoneClient, phoneStore) = stubStack()
        await phoneClient.account.setAccessTokenForTesting("phone-token", expiresAt: Date().addingTimeInterval(600).cloudMillis)

        let desktopTransport = CloudTransport(
            baseURL: URL(string: "https://api.example.test")!,
            clientHeader: "mac/0.7.3 (44)",
            session: StubProtocol.session(),
            timeout: 5
        )
        let tempStore = InMemoryTemporaryPairingStore()
        let device = CloudDeviceInfo(id: "d-temp", platform: "mac", model: "Mac15,3", osVersion: "27.0", appVersion: "0.7.3 (44)", name: "临时电脑")
        let tempCloud = IsolatedTemporaryCloudSession(transport: desktopTransport, store: tempStore, deviceInfo: { device })

        struct ServerPairingState {
            var status = "open"
            var issuerPub = ""
            var issuerNonce: String?
            var claimerCommit: String?
            var claimerPub: String?
            var claimerNonce: String?
            var tokenDelivered = false
            var nonceCount = 0
        }
        let server = Box(ServerPairingState())
        let pairingID = "44444444-4444-4444-8444-444444444444"
        let expires24h = Date().addingTimeInterval(86_400).cloudMillis

        StubProtocol.install { req, body in
            let path = req.url!.path
            let json = jsonBody(body)
            switch (req.httpMethod ?? "", path) {
            case ("POST", "/v1/pairing/code"):
                let pub = json["issuer_pub"] as? String ?? ""
                server.mutate {
                    $0.issuerPub = pub
                    $0.status = "open"
                }
                return .init(status: 200, json: ["pairing_id": pairingID, "code": "042917", "status": "open", "expires_at": expires24h])
            case ("POST", "/v1/pairing/claim"):
                XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"), "desktop claim has no user login")
                let commit = json["claimer_commit"] as? String
                var issuerPub = ""
                server.mutate {
                    $0.claimerCommit = commit
                    $0.status = "claimed"
                    issuerPub = $0.issuerPub
                }
                return .init(status: 200, json: [
                    "pairing_id": pairingID,
                    "claim_token": "claim-tok-123",
                    "issuer_pub": issuerPub,
                    "status": "claimed",
                    "expires_at": expires24h,
                ])
            case ("GET", "/v1/pairing/\(pairingID)"):
                let isClaimer = req.value(forHTTPHeaderField: PairingClient.claimTokenHeader) == "claim-tok-123"
                let snap = server.value
                var resp: [String: Any] = [
                    "pairing_id": pairingID,
                    "status": snap.status,
                    "expires_at": expires24h,
                    "issuer_pub": snap.issuerPub,
                ]
                if let n = snap.issuerNonce { resp["issuer_nonce"] = n }
                if !isClaimer {
                    resp["device_name"] = "临时电脑"
                    resp["platform"] = "mac"
                    if let c = snap.claimerCommit { resp["claimer_commit"] = c }
                    if let p = snap.claimerPub { resp["claimer_pub"] = p }
                    if let cn = snap.claimerNonce { resp["claimer_nonce"] = cn }
                } else if snap.status == "approved", !snap.tokenDelivered {
                    server.mutate { $0.tokenDelivered = true }
                    resp["user_id"] = "11111111-1111-4111-8111-111111111111"
                    resp["device_id"] = "66666666-6666-4666-8666-666666666666"
                    resp["session"] = [
                        "access_token": "temp-access-1",
                        "access_expires_at": Date().addingTimeInterval(3600).cloudMillis,
                        "refresh_token": "temp-refresh-1",
                        "refresh_expires_at": expires24h,
                        "user": ["id": "11111111-1111-4111-8111-111111111111", "email": "a***@example.com", "display_name": ""],
                        "device": ["id": "66666666-6666-4666-8666-666666666666", "name": "临时电脑", "history_sync": false],
                        "is_new_user": false,
                        "consents": [String: String](),
                    ]
                }
                return .init(status: 200, json: resp)
            case ("POST", "/v1/pairing/\(pairingID)/nonce"):
                server.mutate {
                    $0.nonceCount += 1
                    $0.issuerNonce = json["issuer_nonce"] as? String
                    $0.status = "nonced"
                }
                return .init(status: 200, json: ["pairing_id": pairingID, "status": "nonced", "expires_at": expires24h])
            case ("POST", "/v1/pairing/\(pairingID)/reveal"):
                XCTAssertEqual(req.value(forHTTPHeaderField: PairingClient.claimTokenHeader), "claim-tok-123")
                server.mutate {
                    $0.claimerPub = json["claimer_pub"] as? String
                    $0.claimerNonce = json["claimer_nonce"] as? String
                    $0.status = "revealed"
                }
                return .init(status: 200, json: ["pairing_id": pairingID, "status": "revealed", "expires_at": expires24h])
            case ("POST", "/v1/pairing/\(pairingID)/approve"):
                server.mutate { $0.status = "approved" }
                return .init(status: 200, json: [
                    "pairing_id": pairingID,
                    "status": "approved",
                    "expires_at": expires24h,
                    "device_id": "66666666-6666-4666-8666-666666666666",
                ])
            case ("POST", "/v1/auth/logout"):
                return .init(status: 204, json: nil)
            default:
                return apiError(404, "not_found")
            }
        }

        // Step 1: Phone creates code
        let issuer = try await PairingIssuerFlow.start(api: PairingClient(client: phoneClient))
        XCTAssertEqual(issuer.code, "042917")

        // Step 2: Desktop claims code with commit
        let claimer = try await PairingClaimerFlow.claim(
            api: PairingClient(transport: desktopTransport),
            code: "042917",
            deviceName: "临时电脑",
            platform: "mac"
        )

        // Step 3: Phone polls -> sees claimed -> submits nonce ONCE
        let s3 = try await issuer.advance()
        XCTAssertEqual(s3.status, .nonced)
        _ = try await issuer.advance()
        XCTAssertEqual(server.value.nonceCount, 1, "Issuer must submit nonce at most once")

        // Step 4: Desktop polls -> sees nonced -> reveals pub + nonce & derives SAS/key
        let s4 = try await claimer.advance()
        XCTAssertEqual(s4.status, .revealed)
        let claimerDerived = await claimer.derived
        let unwrappedClaimer = try XCTUnwrap(claimerDerived)

        // Step 5: Phone polls -> sees revealed -> verifies commit locally & derives identical SAS/key
        let s5 = try await issuer.advance()
        XCTAssertEqual(s5.status, .revealed)
        let issuerDerived = await issuer.derived
        let unwrappedIssuer = try XCTUnwrap(issuerDerived)
        XCTAssertEqual(unwrappedIssuer, unwrappedClaimer)
        XCTAssertEqual(unwrappedIssuer.formattedSAS.count, 7)

        // Step 6: Phone approves; desktop polls once and captures temporary session
        let s6 = try await issuer.approve()
        XCTAssertEqual(s6.status, .approved)
        let approvedPoll = try await claimer.advance()
        XCTAssertEqual(approvedPoll.status, .approved)
        let tempPairing = await claimer.approvedSession
        let unwrappedPairing = try XCTUnwrap(tempPairing)
        let initialTok = await claimer.initialAccessToken
        XCTAssertEqual(unwrappedPairing.pairingKey, unwrappedClaimer.key)
        XCTAssertEqual(unwrappedPairing.channel, .pairing(pairingID))

        // Activate isolated temporary session: phone/primary account store is completely separate
        try await tempCloud.activate(unwrappedPairing, initialAccessToken: initialTok)
        XCTAssertNotNil(try tempStore.load())
        XCTAssertEqual(try phoneStore.load()?.userID, "u1", "Primary account store untouched")

        // Disconnect wipes temporary tokens and pairing key immediately
        await tempCloud.disconnect()
        XCTAssertNil(try tempStore.load())
        XCTAssertNil(tempCloud.currentPairing)
    }

    // MARK: - P2-5: Snippets Store, LWW Conflict Resolution & `/v1/sync/snippets`

    func testSnippetsValidationLWWConflictAndSyncEngineIntegration() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("snip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let devA = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let store = SnippetsStore(url: dir.appendingPathComponent("snippets.json"), deviceID: devA)
        let syncState = SyncStateStore(root: dir.appendingPathComponent("Sync", isDirectory: true), userID: "u1")

        // Validation rules
        XCTAssertNil(store.add(triggerCode: "DZ-1", content: "无效快捷码"))
        XCTAssertNil(store.add(triggerCode: "", content: "空快捷码"))
        XCTAssertNil(store.add(triggerCode: "dz", content: "   \n "))
        let added = try XCTUnwrap(store.add(triggerCode: "  DZ ", content: "示例市示例路 1 号", sortOrder: 0, at: Date(cloudMillis: 1_000)))
        XCTAssertEqual(added.triggerCode, "dz")
        XCTAssertEqual(store.matching(trigger: "d").map(\.id), [added.id])

        // LWW conflict: older server version ignored, newer or tie with higher device_id wins
        let staleRemote = RemoteSnippetEntry(
            id: added.id.uuidString.lowercased(),
            triggerCode: "dz",
            content: "旧地址",
            sortOrder: 0,
            deviceId: "11111111-1111-4111-8111-111111111111",
            createdAt: 900,
            updatedAt: 999
        )
        XCTAssertFalse(store.applyServer(staleRemote))
        XCTAssertEqual(store.entry(added.id)?.content, "示例市示例路 1 号")

        let tieWinnerRemote = RemoteSnippetEntry(
            id: added.id.uuidString.lowercased(),
            triggerCode: "dz",
            content: "同毫秒高设备号胜出",
            sortOrder: 0,
            deviceId: "99999999-9999-4999-8999-999999999999",
            createdAt: 1_000,
            updatedAt: 1_000
        )
        XCTAssertTrue(store.applyServer(tieWinnerRemote))
        XCTAssertEqual(store.entry(added.id)?.content, "同毫秒高设备号胜出")

        // SyncEngine push + pull + 410 cursor_expired recovery
        let (client, _) = stubStack()
        await client.account.setAccessTokenForTesting("tok", expiresAt: Date().addingTimeInterval(600).cloudMillis)
        let localNew = try XCTUnwrap(store.add(triggerCode: "yx", content: "contact@example.com", sortOrder: 1, at: Date(cloudMillis: 2_000)))
        let remoteID = "0b8f6c1e-7f0e-4c56-9a52-3a4d0f1f2b11"
        let expiredOnce = Box(true)
        syncState.update { $0.snippetsCursor = 5 }

        StubProtocol.install { req, body in
            switch (req.httpMethod ?? "", req.url!.path) {
            case ("GET", "/v1/config"):
                return .init(status: 200, json: [
                    "features": ["snippets_sync": true, "dictionary_sync": false, "history_sync": false],
                    "consent_versions": ["privacy": "v1"],
                ])
            case ("GET", "/v1/me"):
                return .init(status: 200, json: ["user": ["id": "u1", "email": "a@example.com"]])
            case ("POST", "/v1/sync/snippets"):
                let changes = (jsonBody(body)["changes"] as? [[String: Any]]) ?? []
                let results: [[String: Any]] = changes.map { op in
                    let entry = op["entry"] as? [String: Any] ?? [:]
                    let id = (entry["id"] as? String) ?? (op["id"] as? String) ?? ""
                    return [
                        "id": id,
                        "status": "applied",
                        "entry": [
                            "id": id,
                            "trigger_code": entry["trigger_code"] as? String ?? "yx",
                            "content": entry["content"] as? String ?? "",
                            "sort_order": entry["sort_order"] as? Int ?? 0,
                            "device_id": devA.uuidString.lowercased(),
                            "created_at": entry["created_at"] as? Int64 ?? 2_000,
                            "updated_at": entry["updated_at"] as? Int64 ?? 2_000,
                            "deleted": false,
                            "seq": 40,
                        ],
                    ]
                }
                return .init(status: 200, json: ["results": results, "cursor": 40])
            case ("GET", "/v1/sync/snippets"):
                let query = req.url?.query ?? ""
                if query.contains("cursor=5"), expiredOnce.value {
                    expiredOnce.mutate { $0 = false }
                    return apiError(410, "cursor_expired")
                }
                return .init(status: 200, json: [
                    "changes": [
                        [
                            "id": remoteID,
                            "trigger_code": "hy",
                            "content": "会议纪要模板",
                            "sort_order": 2,
                            "device_id": "99999999-9999-4999-8999-999999999999",
                            "created_at": 3_000,
                            "updated_at": 3_000,
                            "deleted": false,
                            "seq": 42,
                        ],
                        [
                            "id": localNew.id.uuidString.lowercased(),
                            "trigger_code": "yx",
                            "content": "contact@example.com",
                            "sort_order": 1,
                            "device_id": devA.uuidString.lowercased(),
                            "created_at": 2_000,
                            "updated_at": 2_000,
                            "deleted": false,
                            "seq": 43,
                        ],
                    ],
                    "cursor": 43,
                    "has_more": false,
                ])
            default:
                return apiError(404, "not_found")
            }
        }

        let snippetsSync = SnippetsSync(client: client, store: store, state: syncState)
        let engine = SyncEngine(
            client: client,
            dictionary: nil,
            history: nil,
            snippets: snippetsSync,
            wanted: { (false, false, true) }
        )
        let status = await engine.syncNow()
        XCTAssertNil(status.lastError)
        XCTAssertEqual(status.snippets?.pushed, 2)
        XCTAssertEqual(syncState.state.snippetsCursor, 43)
        XCTAssertEqual(store.matching(trigger: "hy", exact: true).first?.content, "会议纪要模板")
        XCTAssertEqual(store.matching(trigger: "yx", exact: true).first?.content, "contact@example.com")
    }

    func testSyncEngineScheduleDoesNotCancelInFlightRun() async throws {
        actor SlowHistoryStore: HistorySyncStore {
            var calls = 0
            var sawCancelled = false
            func localEntries() async throws -> [HistoryEntry] {
                calls += 1
                if calls == 1 {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    if Task.isCancelled { sawCancelled = true }
                }
                return []
            }
            func saveRemote(_ entries: [HistoryEntry]) async throws {}
            func deleteRemote(_ ids: [UUID]) async throws {}
            func removeAllRemote() async throws {}
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-cancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let syncState = SyncStateStore(root: dir.appendingPathComponent("Sync", isDirectory: true), userID: "u1")
        let (client, _) = stubStack()
        await client.account.setAccessTokenForTesting("tok", expiresAt: Date().addingTimeInterval(600).cloudMillis)

        StubProtocol.install { req, _ in
            switch (req.httpMethod ?? "", req.url?.path ?? "") {
            case ("GET", "/v1/config"):
                return .init(status: 200, json: [
                    "features": ["history_sync": true, "dictionary_sync": true, "snippets_sync": true],
                    "consent_versions": ["privacy": "v1"],
                ])
            case ("GET", "/v1/me"):
                return .init(status: 200, json: [
                    "user": ["id": "u1", "email": "a@example.com", "display_name": "", "created_at": 0],
                    "device": ["id": "d1", "name": "Mac", "history_sync": true],
                    "consents": ["privacy": "v1", "history_sync": "v1"],
                ])
            case ("GET", "/v1/sync/history"):
                return .init(status: 200, json: ["changes": [], "cursor": 1, "has_more": false])
            default:
                return apiError(404, "not_found")
            }
        }

        let slowStore = SlowHistoryStore()
        let historySync = HistorySync(client: client, store: slowStore, state: syncState, deviceID: UUID())
        let engine = SyncEngine(
            client: client,
            dictionary: nil,
            history: historySync,
            snippets: nil,
            wanted: { (false, true, false) }
        )

        // Start immediate sync (`after: 0`), then re-schedule while the first run is mid-flight.
        await engine.schedule(.manual, after: 0)
        try await Task.sleep(nanoseconds: 20_000_000)
        await engine.schedule(.foreground, after: 0)
        try await Task.sleep(nanoseconds: 150_000_000)

        let sawCancelled = await slowStore.sawCancelled
        let calls = await slowStore.calls
        XCTAssertFalse(sawCancelled, "Re-scheduling SyncEngine must not cancel an in-flight sync pass")
        XCTAssertGreaterThanOrEqual(calls, 2, "Second immediate trigger should run cleanly after the first completes")
    }

    func testPrepareArchiveRestorePullsOwnAndOtherDeviceHistoryWithoutRedundantReupload() async throws {
        actor MemoryRestoreStore: HistorySyncStore {
            var records: [UUID: HistoryEntry] = [:]
            let localDevice: UUID
            init(localDevice: UUID) { self.localDevice = localDevice }
            func localEntries() async throws -> [HistoryEntry] {
                records.values.filter { $0.deviceID == nil || $0.deviceID == localDevice }
            }
            func saveRemote(_ entries: [HistoryEntry]) async throws {
                for var entry in entries {
                    entry.hasAudio = false
                    records[entry.id] = entry
                }
            }
            func deleteRemote(_ ids: [UUID]) async throws {
                for id in ids { records[id] = nil }
            }
            func removeAllRemote() async throws {
                records = records.filter { $0.value.deviceID == nil || $0.value.deviceID == localDevice }
            }
            func allValues() -> [HistoryEntry] { Array(records.values) }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-restore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let syncState = SyncStateStore(root: dir.appendingPathComponent("Sync", isDirectory: true), userID: "u1")
        syncState.update { $0.historyCursor = 88 }

        let (client, _) = stubStack()
        await client.account.setAccessTokenForTesting("tok", expiresAt: Date().addingTimeInterval(600).cloudMillis)

        let thisDevice = UUID()
        let otherDevice = UUID()
        let ownID = UUID()
        let otherID = UUID()
        let pushCalls = Box(0)
        let pulledCursors = Box<[String]>([])

        StubProtocol.install { req, _ in
            switch (req.httpMethod ?? "", req.url?.path ?? "") {
            case ("POST", "/v1/sync/history"):
                pushCalls.mutate { $0 += 1 }
                return .init(status: 200, json: ["accepted": 0, "cursor": 90])
            case ("GET", "/v1/sync/history"):
                let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)
                let cur = comps?.queryItems?.first(where: { $0.name == "cursor" })?.value ?? "?"
                pulledCursors.mutate { $0.append(cur) }
                if cur == "0" {
                    return .init(status: 200, json: [
                        "changes": [
                            [
                                "id": ownID.uuidString.lowercased(),
                                "device_id": thisDevice.uuidString.lowercased(),
                                "created_at": 1_700_000_100_000,
                                "updated_at": 1_700_000_100_000,
                                "mode": "dictate",
                                "status": "success",
                                "route": "cloud",
                                "provider": "qwen",
                                "text": "本机曾同步到云端的历史文字",
                                "attempts": "[]",
                            ],
                            [
                                "id": otherID.uuidString.lowercased(),
                                "device_id": otherDevice.uuidString.lowercased(),
                                "created_at": 1_700_000_200_000,
                                "updated_at": 1_700_000_200_000,
                                "mode": "dictate",
                                "status": "success",
                                "route": "cloud",
                                "provider": "qwen",
                                "text": "手机端同步到云端的历史文字",
                                "attempts": "[]",
                            ],
                        ],
                        "cursor": 90,
                        "has_more": false,
                    ])
                }
                return .init(status: 200, json: ["changes": [], "cursor": 90, "has_more": false])
            default:
                return apiError(404, "not_found")
            }
        }

        let memStore = MemoryRestoreStore(localDevice: thisDevice)
        let historySync = HistorySync(client: client, store: memStore, state: syncState, deviceID: thisDevice)
        historySync.prepareArchiveRestore()
        XCTAssertTrue(syncState.state.restoreOwnHistoryOnNextPull)

        let firstReport = try await historySync.run()
        XCTAssertEqual(firstReport.pulled, 2, "Must pull both own-device and other-device records after archive rebuild")
        XCTAssertFalse(syncState.state.restoreOwnHistoryOnNextPull, "Flag must clear once cursor-0 restore finishes")
        XCTAssertEqual(syncState.state.historyCursor, 90)
        let restored = await memStore.allValues()
        XCTAssertEqual(Set(restored.map(\.id)), [ownID, otherID])

        // Next sync run must NOT redundantly re-upload the restored own-device record!
        let secondReport = try await historySync.run()
        XCTAssertEqual(secondReport.uploaded, 0)
        XCTAssertEqual(pushCalls.value, 0, "Restored own-device records must already have matching uploaded fingerprints")
        XCTAssertEqual(pulledCursors.value, ["0", "90"])
    }
}
