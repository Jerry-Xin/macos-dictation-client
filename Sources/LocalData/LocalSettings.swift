import DictationContracts
import Foundation
import OSLog

@MainActor public final class LocalSettings {
    private let defaults: UserDefaults
    private let settingsKey = "dictation.settings.v1"
    private let vault: CredentialVault
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "credentials")

    public convenience init(defaults: UserDefaults = .standard) {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("com.jerryxin.voicedraft/Credentials", isDirectory: true)
        self.init(defaults: defaults, credentialsDirectory: directory)
    }

    init(defaults: UserDefaults, credentialsDirectory: URL?, device: DeviceAgreement = .hardware) {
        self.defaults = defaults
        self.vault = CredentialVault(directory: credentialsDirectory, device: device)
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
        vault.contains(provider)
    }

    public func loadKey(_ provider: ProviderID) throws -> String? {
        try credentialOperation("read", provider) { try vault.load(provider) }
    }

    public func saveKey(_ key: String, for provider: ProviderID) throws {
        try credentialOperation("save", provider) { try vault.save(key, for: provider) }
    }

    public func removeKey(_ provider: ProviderID) throws {
        try credentialOperation("remove", provider) { try vault.remove(provider) }
    }

    private func credentialOperation<T>(_ operation: String, _ provider: ProviderID, _ action: () throws -> T) throws -> T {
        do { return try action() }
        catch {
            let cause = (error as? CredentialError) ?? .storage
            logger.error("credential operation failed operation=\(operation, privacy: .public) provider=\(provider.rawValue, privacy: .public) reason=\(String(describing: cause), privacy: .public)")
            throw cause
        }
    }
}
