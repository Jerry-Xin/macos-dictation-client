import CryptoKit
import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

public enum ClipboardItemKind: String, Codable, Sendable, Equatable {
    case text
    case image
}

public enum ClipboardCryptoError: Error, Equatable, Sendable {
    case invalidKeyLength
    case invalidNonceLength
    case invalidMIME
    case invalidPlaintextFrame
    case payloadTooLarge
    case decryptionFailed
    case invalidRecoveryCode
}

public struct ClipboardEnvelope: Equatable, Sendable {
    public let nonce: Data
    public let cipher: Data

    public init(nonce: Data, cipher: Data) {
        self.nonce = nonce
        self.cipher = cipher
    }

    public var nonceBase64: String { nonce.base64EncodedString() }
    public var cipherBase64: String { cipher.base64EncodedString() }
}

public struct ClipboardPayload: Equatable, Sendable {
    public let mime: String
    public let body: Data

    public init(mime: String, body: Data) {
        self.mime = mime
        self.body = body
    }

    public var text: String? {
        guard mime == "text/plain" else { return nil }
        return String(data: body, encoding: .utf8)
    }
}

/// Cross-platform AES-256-GCM end-to-end encryption for Clipboard Relay (`CONTRACT-P1P2.md` §1).
/// Must match `coordination/vectors/crypto.json` byte-for-byte.
public enum ClipboardCrypto {
    public static let keyByteCount = 32
    public static let nonceByteCount = 12
    public static let tagByteCount = 16
    public static let maxTextCipherBytes = 32 * 1024 + 64
    public static let maxImageCipherBytes = 10 * 1024 * 1024 + 64
    public static let qrPrefix = "heytype-clip:v1:"

    private static let base32Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
    private static let base32Lookup: [UInt8: UInt8] = {
        var map: [UInt8: UInt8] = [:]
        for (index, byte) in base32Alphabet.enumerated() {
            map[byte] = UInt8(index)
        }
        return map
    }()

    public static func generateMasterKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    public static func generateNonce() -> Data {
        Data(AES.GCM.Nonce())
    }

    /// `v1|<user_id>|<sender_device_id>|<item_id>|<kind>` with lowercase hyphenated UUIDs.
    public static func aad(
        userID: String,
        senderDeviceID: String,
        itemID: String,
        kind: ClipboardItemKind
    ) -> Data {
        let string = "v1|\(userID.lowercased())|\(senderDeviceID.lowercased())|\(itemID.lowercased())|\(kind.rawValue)"
        return Data(string.utf8)
    }

    /// `[1-byte mime length][mime ASCII][body bytes]`
    public static func packPlaintext(mime: String, body: Data) throws -> Data {
        let mimeBytes = Array(mime.utf8)
        guard !mimeBytes.isEmpty,
              mimeBytes.count <= 255,
              mimeBytes.allSatisfy({ (32...126).contains($0) }) else {
            throw ClipboardCryptoError.invalidMIME
        }
        var frame = Data(capacity: 1 + mimeBytes.count + body.count)
        frame.append(UInt8(mimeBytes.count))
        frame.append(contentsOf: mimeBytes)
        frame.append(body)
        return frame
    }

    public static func unpackPlaintext(_ frame: Data) throws -> ClipboardPayload {
        guard let first = frame.first else {
            throw ClipboardCryptoError.invalidPlaintextFrame
        }
        let mimeLen = Int(first)
        guard mimeLen > 0, frame.count >= 1 + mimeLen else {
            throw ClipboardCryptoError.invalidPlaintextFrame
        }
        let mimeStart = frame.startIndex + 1
        let mimeEnd = mimeStart + mimeLen
        let mimeSlice = frame[mimeStart..<mimeEnd]
        guard mimeSlice.allSatisfy({ (32...126).contains($0) }),
              let mime = String(data: mimeSlice, encoding: .ascii) else {
            throw ClipboardCryptoError.invalidPlaintextFrame
        }
        return ClipboardPayload(mime: mime, body: Data(frame[mimeEnd...]))
    }

    public static func encrypt(
        mime: String,
        body: Data,
        key: Data,
        aad: Data,
        nonce: Data? = nil
    ) throws -> ClipboardEnvelope {
        guard key.count == keyByteCount else {
            throw ClipboardCryptoError.invalidKeyLength
        }
        let rawNonce = nonce ?? generateNonce()
        guard rawNonce.count == nonceByteCount,
              let gcmNonce = try? AES.GCM.Nonce(data: rawNonce) else {
            throw ClipboardCryptoError.invalidNonceLength
        }
        let kind: ClipboardItemKind = mime == "text/plain" ? .text : .image
        if kind == .image && mime != "image/png" && mime != "image/jpeg" {
            throw ClipboardCryptoError.invalidMIME
        }
        let plaintext = try packPlaintext(mime: mime, body: body)
        let sealed = try AES.GCM.seal(
            plaintext,
            using: SymmetricKey(data: key),
            nonce: gcmNonce,
            authenticating: aad
        )
        let cipher = sealed.ciphertext + sealed.tag
        let cap = kind == .text ? maxTextCipherBytes : maxImageCipherBytes
        guard cipher.count <= cap else {
            throw ClipboardCryptoError.payloadTooLarge
        }
        return ClipboardEnvelope(nonce: rawNonce, cipher: cipher)
    }

    public static func decrypt(
        cipher: Data,
        nonce: Data,
        key: Data,
        aad: Data,
        expectedKind: ClipboardItemKind? = nil
    ) throws -> ClipboardPayload {
        guard key.count == keyByteCount else {
            throw ClipboardCryptoError.invalidKeyLength
        }
        guard nonce.count == nonceByteCount,
              let gcmNonce = try? AES.GCM.Nonce(data: nonce) else {
            throw ClipboardCryptoError.invalidNonceLength
        }
        if let expectedKind {
            let cap = expectedKind == .text ? maxTextCipherBytes : maxImageCipherBytes
            guard cipher.count <= cap else {
                throw ClipboardCryptoError.payloadTooLarge
            }
        }
        guard cipher.count >= tagByteCount else {
            throw ClipboardCryptoError.decryptionFailed
        }
        let tagStart = cipher.endIndex - tagByteCount
        let ciphertext = cipher[cipher.startIndex..<tagStart]
        let tag = cipher[tagStart..<cipher.endIndex]
        guard let box = try? AES.GCM.SealedBox(nonce: gcmNonce, ciphertext: ciphertext, tag: tag),
              let plaintext = try? AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad) else {
            throw ClipboardCryptoError.decryptionFailed
        }
        let payload = try unpackPlaintext(plaintext)
        if let expectedKind {
            switch expectedKind {
            case .text:
                guard payload.mime == "text/plain", payload.text != nil else {
                    throw ClipboardCryptoError.invalidPlaintextFrame
                }
            case .image:
                guard payload.mime == "image/png" || payload.mime == "image/jpeg" else {
                    throw ClipboardCryptoError.invalidPlaintextFrame
                }
            }
        }
        return payload
    }

    // MARK: - Recovery Code & QR (RFC 4648 Base32 uppercase without padding)

    /// 55-char ungrouped uppercase Base32 of `master_key || SHA256(master_key)[0..<2]`.
    public static func rawRecoveryCode(forKey key: Data) throws -> String {
        guard key.count == keyByteCount else {
            throw ClipboardCryptoError.invalidKeyLength
        }
        let digest = SHA256.hash(data: key)
        var combined = Data(capacity: 34)
        combined.append(key)
        combined.append(contentsOf: digest.prefix(2))
        return base32Encode(combined)
    }

    /// Grouped in 5-character blocks separated by `-` (e.g. `AAAQE-AYEAU-...`).
    public static func recoveryCode(forKey key: Data) throws -> String {
        let raw = try rawRecoveryCode(forKey: key)
        let chars = Array(raw)
        return stride(from: 0, to: chars.count, by: 5)
            .map { String(chars[$0..<min($0 + 5, chars.count)]) }
            .joined(separator: "-")
    }

    /// `heytype-clip:v1:<55-char ungrouped recovery code>`
    public static func qrCode(forKey key: Data) throws -> String {
        qrPrefix + (try rawRecoveryCode(forKey: key))
    }

    /// Parses either a recovery code (ignoring case, spaces, and `-`) or a `heytype-clip:v1:...` QR payload,
    /// verifies the 2-byte SHA-256 checksum, and returns the 32-byte master key.
    public static func decodeRecoveryCode(_ input: String) throws -> Data {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix(qrPrefix) {
            text.removeFirst(qrPrefix.count)
        }
        var cleaned: [UInt8] = []
        cleaned.reserveCapacity(55)
        for scalar in text.unicodeScalars {
            if scalar == "-" || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                continue
            }
            guard scalar.value < 128 else {
                throw ClipboardCryptoError.invalidRecoveryCode
            }
            var ascii = UInt8(scalar.value)
            if ascii >= 97 && ascii <= 122 {
                ascii -= 32 // uppercase
            }
            cleaned.append(ascii)
        }
        guard cleaned.count == 55 else {
            throw ClipboardCryptoError.invalidRecoveryCode
        }
        let decoded = try base32Decode34Bytes(cleaned)
        let key = Data(decoded.prefix(keyByteCount))
        let checksum = Data(decoded.suffix(2))
        let expected = Data(SHA256.hash(data: key).prefix(2))
        guard checksum == expected else {
            throw ClipboardCryptoError.invalidRecoveryCode
        }
        return key
    }

    private static func base32Encode(_ data: Data) -> String {
        var out: [UInt8] = []
        out.reserveCapacity((data.count * 8 + 4) / 5)
        var buffer: UInt32 = 0
        var bitsLeft = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bitsLeft += 8
            while bitsLeft >= 5 {
                bitsLeft -= 5
                let index = Int((buffer >> bitsLeft) & 0x1F)
                out.append(base32Alphabet[index])
            }
        }
        if bitsLeft > 0 {
            let index = Int((buffer << (5 - bitsLeft)) & 0x1F)
            out.append(base32Alphabet[index])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func base32Decode34Bytes(_ chars: [UInt8]) throws -> Data {
        var out = Data(capacity: 34)
        var buffer: UInt32 = 0
        var bitsLeft = 0
        for c in chars {
            guard let quintet = base32Lookup[c] else {
                throw ClipboardCryptoError.invalidRecoveryCode
            }
            buffer = (buffer << 5) | UInt32(quintet)
            bitsLeft += 5
            if bitsLeft >= 8 {
                bitsLeft -= 8
                out.append(UInt8((buffer >> bitsLeft) & 0xFF))
            }
        }
        // 55 * 5 = 275 bits = 34 * 8 + 3 trailing padding bits, which must be zero.
        guard out.count == 34, bitsLeft == 3, (buffer & 0x07) == 0 else {
            throw ClipboardCryptoError.invalidRecoveryCode
        }
        return out
    }
}
