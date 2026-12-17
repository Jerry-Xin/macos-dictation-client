import Foundation

/// The device ID is created on the first launch of a cloud-capable version, signed in or not.
public struct DeviceIdentity: Codable, Sendable, Equatable {
    public let id: UUID
    public let createdAt: Date

    public init(id: UUID = UUID(), createdAt: Date = Date()) {
        self.id = id
        // Stored as Unix milliseconds; keep the in-memory value identical to the stored one.
        self.createdAt = Date(cloudMillis: createdAt.cloudMillis)
    }

    /// API form: lowercase UUID with hyphens.
    public var apiID: String { id.uuidString.lowercased() }
}

/// Where the device ID lives: `device.json` on Mac, the Keychain on iOS.
public protocol DeviceIdentityStore: Sendable {
    func loadOrCreate() throws -> DeviceIdentity
}

/// Platform facts sent with sign-in (`device` in `/v1/auth/email/verify`).
public protocol DeviceInfoProvider: Sendable {
    /// `mac` or `ios`.
    var platform: String { get }
    var model: String { get }
    var osVersion: String { get }
    /// `0.7.0 (41)`.
    var appVersion: String { get }
    var defaultName: String { get }
}

public extension DeviceInfoProvider {
    /// `X-HeyType-Client: mac/0.7.0 (41)`.
    var clientHeader: String { "\(platform)/\(appVersion)" }

    func cloudDevice(_ identity: DeviceIdentity, name: String? = nil) -> CloudDeviceInfo {
        let chosen = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CloudDeviceInfo(id: identity.apiID, platform: platform, model: model, osVersion: osVersion,
                               appVersion: appVersion, name: String(((chosen?.isEmpty == false ? chosen : nil) ?? defaultName).prefix(40)))
    }
}

/// `{ "id": "UUID", "created_at": ... }` in a 0600 file, written atomically.
public struct FileDeviceIdentityStore: DeviceIdentityStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    private struct File: Codable {
        let id: UUID
        let created_at: Int64
    }

    public func loadOrCreate() throws -> DeviceIdentity {
        if let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data) {
            return DeviceIdentity(id: file.id, createdAt: Date(cloudMillis: file.created_at))
        }
        let identity = DeviceIdentity()
        let data = try JSONEncoder().encode(File(id: identity.id, created_at: identity.createdAt.cloudMillis))
        try PrivateFile.write(data, to: url)
        return identity
    }
}

public final class InMemoryDeviceIdentityStore: DeviceIdentityStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: DeviceIdentity?
    public init(_ value: DeviceIdentity? = nil) { self.value = value }
    public func loadOrCreate() throws -> DeviceIdentity {
        lock.withLock {
            if let value { return value }
            let created = DeviceIdentity()
            value = created
            return created
        }
    }
}

public struct StaticDeviceInfo: DeviceInfoProvider {
    public let platform: String
    public let model: String
    public let osVersion: String
    public let appVersion: String
    public let defaultName: String

    public init(platform: String, model: String, osVersion: String, appVersion: String, defaultName: String) {
        self.platform = platform
        self.model = model
        self.osVersion = osVersion
        self.appVersion = appVersion
        self.defaultName = defaultName
    }
}

/// Atomic, owner-only file writes for cloud state (device ID, dictionary, sync state).
public enum PrivateFile {
    public static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func read<T: Decodable>(_ type: T.Type, from url: URL, decoder: JSONDecoder = JSONDecoder()) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(type, from: data)
    }
}
