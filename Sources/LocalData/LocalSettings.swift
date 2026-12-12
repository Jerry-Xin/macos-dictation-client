import DictationContracts
import Foundation
import OSLog
import Security

@MainActor public final class LocalSettings {
    private let defaults: UserDefaults
    private let settingsKey = "dictation.settings.v1"
    private let usesService = Bundle.main.object(forInfoDictionaryKey: "VoiceDraftKeychainService") as? Bool == true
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
        // A metadata check does not ask the system for secret data.
        ProviderKeychain.perform("exists", account: provider.rawValue, value: nil).0 == errSecSuccess
    }

    public func loadKey(_ provider: ProviderID) throws -> String? {
        let (status, data) = credential("read", provider)
        if status == errSecItemNotFound { return nil }
        try check(status, operation: "read", provider: provider)
        guard let data, let key = String(data: data, encoding: .utf8) else {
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
        try check(credential("save", provider, Data(cleaned.utf8)).0, operation: "save", provider: provider)
    }

    public func removeKey(_ provider: ProviderID) throws {
        let status = credential("remove", provider).0
        if status != errSecItemNotFound { try check(status, operation: "remove", provider: provider) }
    }

    private func credential(_ operation: String, _ provider: ProviderID, _ value: Data? = nil) -> (OSStatus, Data?) {
        if usesService {
            return KeychainBridge.call(operation, account: provider.rawValue, value: value)
        }
        // Explicit ad hoc and unpackaged development builds only.
        return ProviderKeychain.perform(operation, account: provider.rawValue, value: value)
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
