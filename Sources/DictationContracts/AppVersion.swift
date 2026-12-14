import Foundation

/// Read the running bundle so an older copy can always identify itself.
public struct AppVersion: Equatable, Sendable {
    public static let productName = "HeyType"
    public let version: String
    public let build: String

    public init(info: [String: Any]? = Bundle.main.infoDictionary) {
        func field(_ key: String) -> String {
            guard let value = (info?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return "—" }
            return value
        }
        version = field("CFBundleShortVersionString")
        build = field("CFBundleVersion")
    }

    public var displayString: String { "\(Self.productName) \(version) (\(build))" }
}
