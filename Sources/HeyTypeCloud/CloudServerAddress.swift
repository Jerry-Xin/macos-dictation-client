import DictationContracts
import Foundation

/// Where the HeyType application API address came from.
public enum CloudServerSource: String, Equatable, Sendable {
    /// Typed by the user in the hidden server panel (stored in UserDefaults under `overrideKey`).
    case custom
    /// Injected into Info.plist (`infoPlistKey`) at packaging time from an untracked local config.
    case bundled
    /// The placeholder compiled into the source code.
    case builtIn
}

/// Resolves and validates the HeyType application API address (`heytype-api`).
///
/// Priority: user override → build-time Info.plist value → compiled placeholder.
/// Real addresses never live in the repository: they come from the user or from local packaging config.
public struct CloudServerAddress: Equatable, Sendable {
    public static let overrideKey = "heytype.serverURL"
    public static let infoPlistKey = "HeyTypeServerURL"

    public let url: URL
    public let source: CloudServerSource

    public init(url: URL, source: CloudServerSource) {
        self.url = url
        self.source = source
    }

    /// Turns user or config input into an API base URL, or nil when it is not a usable http(s) address.
    /// A bare host (`api.example.com`, `203.0.113.5`, `203.0.113.5:8443`) gets `https://`.
    public static func normalize(_ raw: String?) -> URL? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if !text.contains("://") {
            let bareHost = #"^[A-Za-z0-9.\-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~\-/]*)?$"#
            guard text.range(of: bareHost, options: .regularExpression) != nil else { return nil }
            text = "https://" + text
        }
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil else { return nil }
        if let port = components.port, !(1...65_535).contains(port) { return nil }
        components.scheme = scheme
        while components.path.hasSuffix("/") { components.path.removeLast() }
        return components.url
    }

    /// Picks the address to use. Invalid values at one level fall through to the next level.
    public static func resolve(override: String?, bundled: String?, builtIn: URL?) -> CloudServerAddress? {
        if let url = normalize(override) { return CloudServerAddress(url: url, source: .custom) }
        if let url = normalize(bundled) { return CloudServerAddress(url: url, source: .bundled) }
        if let builtIn { return CloudServerAddress(url: builtIn, source: .builtIn) }
        return nil
    }

    /// The build-time address from an Info.plist dictionary (empty when the build had no local config).
    public static func bundledValue(_ info: [String: Any]?) -> String? {
        guard let value = info?[infoPlistKey] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.hasPrefix("$(") ? nil : trimmed
    }
}

public enum CloudServerProbeError: Error, Equatable, Sendable {
    case unreachable(String)
    case badStatus(Int)
}

/// Checks that an address answers `GET /healthz` with HTTP 200 before the app switches to it.
public enum CloudServerProbe {
    public static func check(_ base: URL, session: URLSession = .shared, timeout: TimeInterval = 8,
                             gate: NetworkGate = .shared) async throws {
        try gate.check()
        var request = URLRequest(url: base.appendingPathComponent("healthz"), timeoutInterval: timeout)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let response: URLResponse
        do {
            (_, response) = try await session.data(for: request)
        } catch {
            throw CloudServerProbeError.unreachable(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw CloudServerProbeError.badStatus(status) }
    }
}
