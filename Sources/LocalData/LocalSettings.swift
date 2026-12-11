import DictationContracts
import Foundation
import OSLog
import Security

@MainActor public final class LocalSettings {
    private let defaults: UserDefaults
    private let settingsKey = "dictation.settings.v1"
    private let keychainService = "com.jerryxin.voicedraft.providers"
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "keychain")

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> DictationSettings {
        guard let data = defaults.data(forKey: settingsKey),
              let value = try? JSONDecoder().decode(DictationSettings.self, from: data) else {
            return DictationSettings()
        }
        return value
    }

    public func save(_ settings: DictationSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: settingsKey)
        }
    }

    public func hasKey(_ provider: ProviderID) -> Bool {
        SecItemCopyMatching(query(provider) as CFDictionary, nil) == errSecSuccess
    }

    public func loadKey(_ provider: ProviderID) throws -> String? {
        var request = query(provider)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status, operation: "read", provider: provider)
        guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw CredentialError.invalid
        }
        return key
    }

    public func saveKey(_ key: String, for provider: ProviderID) throws {
        let cleaned = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.utf8.count <= 1_024,
              !cleaned.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw CredentialError.invalid
        }
        let match = query(provider)
        let attributes = [kSecValueData as String: Data(cleaned.utf8)]
        let status = SecItemUpdate(match as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var newItem = match
            newItem[kSecValueData as String] = Data(cleaned.utf8)
            try check(SecItemAdd(newItem as CFDictionary, nil), operation: "add", provider: provider)
        } else {
            try check(status, operation: "update", provider: provider)
        }
    }

    public func removeKey(_ provider: ProviderID) throws {
        let status = SecItemDelete(query(provider) as CFDictionary)
        if status != errSecItemNotFound { try check(status, operation: "remove", provider: provider) }
    }

    private func query(_ provider: ProviderID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: provider.rawValue,
        ]
    }

    private func check(_ status: OSStatus, operation: String, provider: ProviderID) throws {
        guard status == errSecSuccess else {
            logger.error("keychain operation failed operation=\(operation, privacy: .public) provider=\(provider.rawValue, privacy: .public) status=\(status, privacy: .public)")
            throw CredentialError.keychain(status)
        }
    }
}

private enum CredentialError: LocalizedError {
    case invalid, keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalid: "请输入完整的 API Key。"
        case .keychain(let status): "无法访问 macOS 钥匙串（\(status)）。"
        }
    }
}
