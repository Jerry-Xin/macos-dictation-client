import CryptoKit
import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

public enum PairingCryptoError: Error, Equatable, Sendable {
    case invalidKeyLength
    case invalidNonceLength
    case invalidPublicKey
    case commitMismatch
}

public struct PairingKeyPair: Sendable, Equatable {
    public let privateKey: Data
    public let publicKey: Data

    public init() {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        self.privateKey = priv.rawRepresentation
        self.publicKey = priv.publicKey.rawRepresentation
    }

    public init(privateKey: Data) throws {
        guard privateKey.count == PairingCrypto.fieldByteCount,
              let priv = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey) else {
            throw PairingCryptoError.invalidKeyLength
        }
        self.privateKey = priv.rawRepresentation
        self.publicKey = priv.publicKey.rawRepresentation
    }

    public var publicKeyBase64: String { publicKey.base64EncodedString() }
}

public struct PairingDerivedMaterial: Sendable, Equatable {
    public let key: Data
    /// Raw 6-digit string (e.g. `"576084"`).
    public let sas: String
    /// Display string grouped `123 456` (e.g. `"576 084"`).
    public let formattedSAS: String

    public init(key: Data, sas: String, formattedSAS: String) {
        self.key = key
        self.sas = sas
        self.formattedSAS = formattedSAS
    }
}

/// X25519 commit-reveal key agreement + 6-digit SAS verification (`CONTRACT-P1P2.md` §3).
/// Must match `coordination/vectors/crypto.json` (`pairing`) byte-for-byte.
public enum PairingCrypto {
    public static let fieldByteCount = 32
    private static let commitDomain = Data("heytype-pair-commit-v1".utf8)
    private static let sasDomain = Data("heytype-pair-sas-v1".utf8)
    private static let hkdfInfo = Data("heytype-pair-key-v1".utf8)

    public static func generateNonce() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    /// `SHA256("heytype-pair-commit-v1" || claimer_pub || claimer_nonce)`
    public static func claimerCommit(claimerPub: Data, claimerNonce: Data) throws -> Data {
        guard claimerPub.count == fieldByteCount else { throw PairingCryptoError.invalidKeyLength }
        guard claimerNonce.count == fieldByteCount else { throw PairingCryptoError.invalidNonceLength }
        var buffer = Data(capacity: commitDomain.count + fieldByteCount * 2)
        buffer.append(commitDomain)
        buffer.append(claimerPub)
        buffer.append(claimerNonce)
        return Data(SHA256.hash(data: buffer))
    }

    public static func verifyCommit(_ expectedCommit: Data, claimerPub: Data, claimerNonce: Data) throws -> Bool {
        guard expectedCommit.count == fieldByteCount else { return false }
        let computed = try claimerCommit(claimerPub: claimerPub, claimerNonce: claimerNonce)
        var diff: UInt8 = 0
        for (a, b) in zip(expectedCommit, computed) {
            diff |= (a ^ b)
        }
        return diff == 0
    }

    /// `issuer_pub || claimer_pub || issuer_nonce || claimer_nonce` (128 bytes)
    public static func transcript(
        issuerPub: Data,
        claimerPub: Data,
        issuerNonce: Data,
        claimerNonce: Data
    ) throws -> Data {
        guard issuerPub.count == fieldByteCount, claimerPub.count == fieldByteCount else {
            throw PairingCryptoError.invalidKeyLength
        }
        guard issuerNonce.count == fieldByteCount, claimerNonce.count == fieldByteCount else {
            throw PairingCryptoError.invalidNonceLength
        }
        var tr = Data(capacity: fieldByteCount * 4)
        tr.append(issuerPub)
        tr.append(claimerPub)
        tr.append(issuerNonce)
        tr.append(claimerNonce)
        return tr
    }

    /// Raw 6-digit SAS code: `SHA256("heytype-pair-sas-v1" || transcript)` top 8 bytes big-endian uint64 `% 1_000_000`.
    public static func sasCode(transcript: Data) -> String {
        var input = Data(capacity: sasDomain.count + transcript.count)
        input.append(sasDomain)
        input.append(transcript)
        let bytes = Array(SHA256.hash(data: input))
        var top8: UInt64 = 0
        for i in 0..<8 {
            top8 = (top8 << 8) | UInt64(bytes[i])
        }
        return String(format: "%06llu", top8 % 1_000_000)
    }

    public static func formatSAS(_ sas: String) -> String {
        guard sas.count == 6 else { return sas }
        return "\(sas.prefix(3)) \(sas.suffix(3))"
    }

    /// Computes X25519 shared secret and rejects all-zero output (`CONTRACT-P1P2.md` §3.5).
    public static func sharedSecret(privateKey: Data, peerPublicKey: Data) throws -> Data {
        guard privateKey.count == fieldByteCount else {
            throw PairingCryptoError.invalidKeyLength
        }
        guard peerPublicKey.count == fieldByteCount,
              let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey),
              let priv = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey),
              let shared = try? priv.sharedSecretFromKeyAgreement(with: peer) else {
            throw PairingCryptoError.invalidPublicKey
        }
        let raw = shared.withUnsafeBytes { Data($0) }
        guard raw.count == fieldByteCount, raw.contains(where: { $0 != 0 }) else {
            throw PairingCryptoError.invalidPublicKey
        }
        return raw
    }

    /// Derives the 32-byte HKDF-SHA256 pairing key (`salt = SHA256(transcript)`, `info = "heytype-pair-key-v1"`) and 6-digit SAS.
    public static func derive(
        privateKey: Data,
        peerPublicKey: Data,
        issuerPub: Data,
        claimerPub: Data,
        issuerNonce: Data,
        claimerNonce: Data
    ) throws -> PairingDerivedMaterial {
        let shared = try sharedSecret(privateKey: privateKey, peerPublicKey: peerPublicKey)
        let tr = try transcript(
            issuerPub: issuerPub,
            claimerPub: claimerPub,
            issuerNonce: issuerNonce,
            claimerNonce: claimerNonce
        )
        let salt = Data(SHA256.hash(data: tr))
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: shared),
            salt: salt,
            info: hkdfInfo,
            outputByteCount: fieldByteCount
        )
        let key = derived.withUnsafeBytes { Data($0) }
        let sas = sasCode(transcript: tr)
        return PairingDerivedMaterial(key: key, sas: sas, formattedSAS: formatSAS(sas))
    }
}
