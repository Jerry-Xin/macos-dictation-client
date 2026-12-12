import CryptoKit
import DictationContracts
import Foundation
import LocalAuthentication
import Security

enum CredentialError: LocalizedError {
    case invalid, unavailable, damaged, storage

    var errorDescription: String? {
        switch self {
        case .invalid: "请输入完整的 API Key。"
        case .unavailable: "本机安全隔区不可用，请解锁 Mac 后重试。"
        case .damaged: "无法解密本机密钥，请重新输入并保存 API Key。"
        case .storage: "无法访问本机密钥文件，请检查目录权限和可用空间。"
        }
    }
}

// The private key never leaves the Secure Enclave. Its opaque representation
// is device-bound, but possession of the whole file on this Mac is sensitive.
struct DeviceAgreement {
    typealias Peer = P256.KeyAgreement.PublicKey
    typealias Result = (representation: Data, secret: SharedSecret)
    let agree: (Data?, Peer) throws -> Result

    static let hardware = DeviceAgreement { representation, peer in
        guard SecureEnclave.isAvailable else { throw CredentialError.unavailable }
        typealias PrivateKey = SecureEnclave.P256.KeyAgreement.PrivateKey
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        let key: PrivateKey
        if let representation {
            key = try PrivateKey(dataRepresentation: representation, authenticationContext: context)
        } else {
            guard let policy = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [], nil
            ) else { throw CredentialError.unavailable }
            key = try PrivateKey(accessControl: policy, authenticationContext: context)
        }
        return (key.dataRepresentation, try key.sharedSecretFromKeyAgreement(with: peer))
    }
}

struct CredentialVault {
    private struct Record: Codable {
        let version: Int
        let deviceKey: Data
        let peer: Data
        let sealed: Data
    }

    private let files: CredentialFiles
    private let device: DeviceAgreement

    init(directory: URL?, device: DeviceAgreement = .hardware) {
        self.files = CredentialFiles(directory: directory)
        self.device = device
    }

    func contains(_ provider: ProviderID) -> Bool {
        (try? files.contains(provider)) == true
    }

    func remove(_ provider: ProviderID) throws {
        try files.remove(provider)
    }

    private func context(for provider: ProviderID) -> Data {
        Data("com.jerryxin.voicedraft/credentials/v1/\(provider.rawValue)".utf8)
    }

    private func derive(_ agreement: DeviceAgreement.Result, peer: Data, context: Data) -> SymmetricKey {
        agreement.secret.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: peer, sharedInfo: context, outputByteCount: 32
        )
    }

    func save(_ key: String, for provider: ProviderID) throws {
        let cleaned = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.utf8.count <= 1024,
              !cleaned.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw CredentialError.invalid
        }
        let encoded: Data
        do {
            // Rotate both keys and let GCM choose a fresh nonce on every save.
            let peer = P256.KeyAgreement.PrivateKey().publicKey
            let agreement = try device.agree(nil, peer)
            let info = context(for: provider)
            let aes = derive(agreement, peer: peer.x963Representation, context: info)
            let box = try AES.GCM.seal(Data(cleaned.utf8), using: aes,
                                       authenticating: info + agreement.representation)
            guard let sealed = box.combined else { throw CredentialError.unavailable }
            encoded = try JSONEncoder().encode(Record(
                version: 1, deviceKey: agreement.representation, peer: peer.x963Representation, sealed: sealed
            ))
        } catch {
            throw CredentialError.unavailable
        }
        try files.replace(encoded, for: provider)
    }

    func load(_ provider: ProviderID) throws -> String? {
        guard let encoded = try files.read(provider) else { return nil }
        do {
            let record = try JSONDecoder().decode(Record.self, from: encoded)
            guard record.version == 1, !record.deviceKey.isEmpty else { throw CredentialError.damaged }
            let peer = try DeviceAgreement.Peer(x963Representation: record.peer)
            let agreement = try device.agree(record.deviceKey, peer)
            let info = context(for: provider)
            let aes = derive(agreement, peer: record.peer, context: info)
            let data = try AES.GCM.open(AES.GCM.SealedBox(combined: record.sealed),
                                       using: aes, authenticating: info + record.deviceKey)
            guard !data.isEmpty, data.count <= 1024, let key = String(data: data, encoding: .utf8)
            else { throw CredentialError.damaged }
            return key
        } catch CredentialError.unavailable {
            throw CredentialError.unavailable
        } catch {
            throw CredentialError.damaged
        }
    }
}
