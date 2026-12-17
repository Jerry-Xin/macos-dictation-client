import Darwin
import DictationContracts
import Foundation
import HeyTypeCloud

/// File locations of the HeyType account data on this Mac (Mac design 5–6).
public enum CloudPaths {
    /// Base `Application Support` directory. Debug builds honor `HEYTYPE_DATA_DIR` for isolated QA runs.
    public static var applicationSupportRoot: URL? {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["HEYTYPE_DATA_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    /// `~/Library/Application Support/com.jerryxin.voicedraft/`
    public static var support: URL? {
        applicationSupportRoot?.appendingPathComponent("com.jerryxin.voicedraft", isDirectory: true)
    }
    public static var deviceFile: URL? { support?.appendingPathComponent("device.json") }
    public static var dictionaryFile: URL? {
        support?.appendingPathComponent("Dictionary", isDirectory: true).appendingPathComponent("terms.json")
    }
    /// Per-account sync state lives under `Sync/<user_id>/`.
    public static var syncRoot: URL? { support?.appendingPathComponent("Sync", isDirectory: true) }
}

/// The refresh token and account summary, sealed in the credential vault as the `heytype-session`
/// entry (Secure Enclave key agreement + AES-GCM, like the API keys). Not the Keychain: ad-hoc
/// signing or a new certificate would make Keychain access prompt or fail.
public final class VaultSessionTokenStore: SessionTokenStore, @unchecked Sendable {
    private let vault: CredentialVault
    private let lock = NSLock()

    init(vault: CredentialVault) { self.vault = vault }

    public convenience init(credentialsDirectory: URL?) {
        self.init(vault: CredentialVault(directory: credentialsDirectory))
    }

    public func load() throws -> StoredSession? {
        try lock.withLock {
            guard let data = try vault.loadSecret(entry: CredentialVault.sessionEntry) else { return nil }
            return try JSONDecoder().decode(StoredSession.self, from: data)
        }
    }

    public func save(_ session: StoredSession) throws {
        try lock.withLock {
            try vault.saveSecret(JSONEncoder().encode(session), entry: CredentialVault.sessionEntry)
        }
    }

    public func clear() throws {
        try lock.withLock { try vault.remove(entry: CredentialVault.sessionEntry) }
    }
}

/// Facts about this Mac sent when signing in (Mac design 5.1).
public struct MacDeviceInfo: DeviceInfoProvider {
    public let platform = "mac"
    public let model: String
    public let osVersion: String
    public let appVersion: String
    public let defaultName: String

    public init(bundle: Bundle = .main) {
        model = Self.hardwareModel() ?? "Mac"
        let v = ProcessInfo.processInfo.operatingSystemVersion
        osVersion = "\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        appVersion = "\(short) (\(build))"
        defaultName = Host.current().localizedName ?? "Mac"
    }

    static func hardwareModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

public extension LocalSettings {
    /// The session store sharing this settings object's credential directory and device binding.
    func sessionStore() -> VaultSessionTokenStore { VaultSessionTokenStore(vault: vault) }
}

/// Resolves the HeyType application API address (`heytype-api`, never `heytype-admin`, Mac design 9.1).
/// Only debug builds honor `defaults write com.jerryxin.voicedraft heytype.serverURL ...`.
public enum MacCloudServer {
    public static let production = URL(string: "https://api.heytype.app")!
    public static let overrideKey = "heytype.serverURL"

    public static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    public static func resolve(
        defaults: UserDefaults = .standard,
        allowOverride: Bool = isDebugBuild,
        production: URL = MacCloudServer.production
    ) -> (url: URL, description: String) {
        guard allowOverride else { return (production, "") }
        var raw = defaults.string(forKey: overrideKey)
        if raw == nil, defaults === UserDefaults.standard, Bundle.main.bundleIdentifier != "com.jerryxin.voicedraft" {
            raw = UserDefaults(suiteName: "com.jerryxin.voicedraft")?.string(forKey: overrideKey)
        }
        if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
           let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
           url.host?.isEmpty == false {
            return (url, url.absoluteString)
        }
        return (production, "")
    }
}

/// Redacts sensitive account values so diagnostic logs never expose full emails, tokens or codes (Mac design 1.2).
public enum CloudLogRedaction {
    public static func maskEmail(_ email: String) -> String {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let at = trimmed.firstIndex(of: "@") else { return "***" }
        let local = trimmed[..<at]
        let domain = trimmed[trimmed.index(after: at)...]
        guard !domain.isEmpty else { return "***" }
        guard let first = local.first else { return "***@\(domain)" }
        return "\(first)***@\(domain)"
    }
}
