import CryptoKit
import Foundation
import Security

@objc(VDKeychainProtocol) protocol KeychainProtocol {
    func perform(_ operation: String, account: String, value: Data?, reply: @escaping (Int32, Data?) -> Void)
}

// Compiled into both peers. Never take the expected identity from the caller.
enum KeychainBridge {
    #if SIGNING_PROBE
    static let appID = "com.jerryxin.voicedraft.signing-probe"
    #else
    static let appID = "com.jerryxin.voicedraft"
    #endif
    static let serviceID = appID + ".keychain"

    static func requirement(for identifier: String) -> String? {
        var thisCode: SecCode?
        var signature: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &thisCode) == errSecSuccess, let thisCode,
              SecCodeCopyStaticCode(thisCode, [], &signature) == errSecSuccess, let signature,
              SecCodeCopySigningInformation(signature, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let dict = information as? [String: Any],
              let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certs.first else { return nil }
        // Code requirement language uses SHA-1 as a certificate identifier.
        let fingerprint = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
            .map { String(format: "%02x", $0) }.joined()
        return "identifier \"\(identifier)\" and certificate leaf = H\"\(fingerprint)\""
    }

    #if !KEYCHAIN_SERVICE
    static func call(_ operation: String, account: String, value: Data? = nil) -> (OSStatus, Data?) {
        guard let requirement = requirement(for: serviceID) else { return (errSecAuthFailed, nil) }
        let connection = NSXPCConnection(serviceName: serviceID)
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: KeychainProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        var result: (OSStatus, Data?) = (errSecNotAvailable, nil)
        guard let proxy = connection.synchronousRemoteObjectProxyWithErrorHandler({ _ in })
            as? KeychainProtocol else { return result }
        proxy.perform(operation, account: account, value: value) { status, data in
            result = (status, data)
        }
        return result
    }
    #endif
}

enum ProviderKeychain {
    static func perform(_ operation: String, account: String, value: Data?) -> (OSStatus, Data?) {
        #if SIGNING_PROBE
        guard UUID(uuidString: account) != nil else { return (errSecParam, nil) }
        let service = KeychainBridge.appID + "." + account
        let name = "throwaway"
        #else
        guard account == "google" || account == "openai" else { return (errSecParam, nil) }
        let service = KeychainBridge.appID + ".providers"
        let name = account
        #endif
        var match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
        ]
        switch operation {
        case "exists": return (SecItemCopyMatching(match as CFDictionary, nil), nil)
        case "read":
            match[kSecReturnData as String] = true
            match[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(match as CFDictionary, &result)
            return (status, result as? Data)
        case "save":
            guard let value, !value.isEmpty, value.count <= 1_024 else { return (errSecParam, nil) }
            let update = [kSecValueData as String: value]
            let status = SecItemUpdate(match as CFDictionary, update as CFDictionary)
            if status != errSecItemNotFound { return (status, nil) }
            match[kSecValueData as String] = value
            return (SecItemAdd(match as CFDictionary, nil), nil)
        case "remove": return (SecItemDelete(match as CFDictionary), nil)
        default: return (errSecParam, nil)
        }
    }
}
