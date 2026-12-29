import DictationContracts
import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

public enum ClipboardChannel: Sendable, Equatable, Hashable {
    case account
    case pairing(String)

    public var rawValue: String {
        switch self {
        case .account: "account"
        case .pairing(let id): id.lowercased()
        }
    }

    public init(_ raw: String) {
        if raw == "account" {
            self = .account
        } else {
            self = .pairing(raw.lowercased())
        }
    }
}

public struct ClipboardUploadReceipt: Decodable, Sendable, Equatable {
    public let id: String
    public let seq: Int64
    public let expiresAt: Int64

    public init(id: String, seq: Int64, expiresAt: Int64) {
        self.id = id
        self.seq = seq
        self.expiresAt = expiresAt
    }
}

public struct ClipboardRelayItem: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let channel: String
    public let senderDeviceId: String
    public let kind: ClipboardItemKind
    public let nonceB64: String
    public let cipherB64: String?
    public let byteSize: Int?
    public let seq: Int64
    public let createdAt: Int64
    public let expiresAt: Int64
}

public struct ClipboardLatestResponse: Decodable, Sendable, Equatable {
    public let items: [ClipboardRelayItem]
    public let nextSeq: Int64
}

private struct ClipboardTextUploadBody: Encodable {
    let id: String
    let channel: String
    let kind = "text"
    let nonceB64: String
    let cipherB64: String
    let aadVersion = 1
}

/// HTTP client for `/v1/clipboard/relay` (`CONTRACT-P1P2.md` §2 & `server-wire.md` §2).
public struct ClipboardRelayClient: Sendable {
    public let client: CloudClient

    public init(client: CloudClient) {
        self.client = client
    }

    /// Encrypts and uploads a UTF-8 text clipboard item to `channel`.
    public func uploadText(
        id: UUID = UUID(),
        channel: ClipboardChannel,
        userID: String,
        senderDeviceID: String,
        text: String,
        key: Data,
        nonce: Data? = nil,
        token: String? = nil
    ) async throws -> ClipboardUploadReceipt {
        let itemID = id.uuidString.lowercased()
        let aad = ClipboardCrypto.aad(
            userID: userID,
            senderDeviceID: senderDeviceID,
            itemID: itemID,
            kind: .text
        )
        let envelope = try ClipboardCrypto.encrypt(
            mime: "text/plain",
            body: Data(text.utf8),
            key: key,
            aad: aad,
            nonce: nonce
        )
        let requestBody = ClipboardTextUploadBody(
            id: itemID,
            channel: channel.rawValue,
            nonceB64: envelope.nonceBase64,
            cipherB64: envelope.cipherBase64
        )
        let data = try await client.send(
            "POST",
            "/v1/clipboard/relay",
            body: try client.json(requestBody),
            token: token
        )
        return try client.decode(ClipboardUploadReceipt.self, data)
    }

    /// Encrypts and uploads a PNG or JPEG image clipboard item (`application/octet-stream` body).
    public func uploadImage(
        id: UUID = UUID(),
        channel: ClipboardChannel,
        userID: String,
        senderDeviceID: String,
        mime: String,
        imageData: Data,
        key: Data,
        nonce: Data? = nil,
        token: String? = nil,
        timeout: TimeInterval = 90
    ) async throws -> ClipboardUploadReceipt {
        let itemID = id.uuidString.lowercased()
        let aad = ClipboardCrypto.aad(
            userID: userID,
            senderDeviceID: senderDeviceID,
            itemID: itemID,
            kind: .image
        )
        let envelope = try ClipboardCrypto.encrypt(
            mime: mime,
            body: imageData,
            key: key,
            aad: aad,
            nonce: nonce
        )
        let query = [
            URLQueryItem(name: "id", value: itemID),
            URLQueryItem(name: "channel", value: channel.rawValue),
            URLQueryItem(name: "nonce_b64", value: envelope.nonceBase64),
            URLQueryItem(name: "aad_version", value: "1"),
        ]
        let data = try await client.send(
            "POST",
            "/v1/clipboard/relay",
            query: query,
            body: envelope.cipher,
            headers: ["Content-Type": "application/octet-stream"],
            timeout: timeout,
            token: token
        )
        return try client.decode(ClipboardUploadReceipt.self, data)
    }

    /// Polls `/v1/clipboard/relay/latest`. Pass `afterSeq: nil` on initial connect to bootstrap `nextSeq` without replaying stale items.
    public func latest(
        channel: ClipboardChannel,
        afterSeq: Int64?,
        waitSec: Int = 0,
        token: String? = nil
    ) async throws -> ClipboardLatestResponse {
        var query = [URLQueryItem(name: "channel", value: channel.rawValue)]
        if let afterSeq {
            query.append(URLQueryItem(name: "after_seq", value: String(afterSeq)))
        }
        let clampedWait = min(20, max(0, waitSec))
        if clampedWait > 0 {
            query.append(URLQueryItem(name: "wait_sec", value: String(clampedWait)))
        }
        let timeout = max(client.transport.timeout, TimeInterval(clampedWait + 12))
        let data = try await client.send(
            "GET",
            "/v1/clipboard/relay/latest",
            query: query,
            timeout: timeout,
            token: token
        )
        return try client.decode(ClipboardLatestResponse.self, data)
    }

    /// Downloads encrypted binary image ciphertext from `/v1/clipboard/relay/{id}/blob`.
    public func downloadBlob(
        id: String,
        channel: ClipboardChannel? = nil,
        token: String? = nil,
        timeout: TimeInterval = 90
    ) async throws -> Data {
        let query = channel.map { [URLQueryItem(name: "channel", value: $0.rawValue)] } ?? []
        return try await client.send(
            "GET",
            "/v1/clipboard/relay/\(id.lowercased())/blob",
            query: query,
            headers: ["Accept": "application/octet-stream"],
            timeout: timeout,
            token: token
        )
    }

    /// Deletes a relay item (`204`).
    public func deleteItem(
        id: String,
        channel: ClipboardChannel? = nil,
        token: String? = nil
    ) async throws {
        let query = channel.map { [URLQueryItem(name: "channel", value: $0.rawValue)] } ?? []
        _ = try await client.send(
            "DELETE",
            "/v1/clipboard/relay/\(id.lowercased())",
            query: query,
            token: token
        )
    }

    /// Fetches (if image) and decrypts a `ClipboardRelayItem` using `key` and the signed-in `userID`.
    public func decryptItem(
        _ item: ClipboardRelayItem,
        userID: String,
        key: Data,
        channel: ClipboardChannel? = nil,
        token: String? = nil
    ) async throws -> ClipboardPayload {
        guard let nonce = Data(base64Encoded: item.nonceB64) else {
            throw ClipboardCryptoError.invalidNonceLength
        }
        let cipher: Data
        switch item.kind {
        case .text:
            guard let b64 = item.cipherB64, let decoded = Data(base64Encoded: b64) else {
                throw ClipboardCryptoError.decryptionFailed
            }
            cipher = decoded
        case .image:
            if let b64 = item.cipherB64, let inline = Data(base64Encoded: b64) {
                cipher = inline
            } else {
                cipher = try await downloadBlob(
                    id: item.id,
                    channel: channel ?? ClipboardChannel(item.channel),
                    token: token
                )
            }
        }
        let aad = ClipboardCrypto.aad(
            userID: userID,
            senderDeviceID: item.senderDeviceId,
            itemID: item.id,
            kind: item.kind
        )
        return try ClipboardCrypto.decrypt(
            cipher: cipher,
            nonce: nonce,
            key: key,
            aad: aad,
            expectedKind: item.kind
        )
    }
}
