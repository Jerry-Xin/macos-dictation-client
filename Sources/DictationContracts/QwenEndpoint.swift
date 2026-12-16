import Foundation

/// Store only a validated workspace URL. Both API paths are derived from this origin.
public struct QwenEndpoint: Equatable, Sendable {
    public static let template = "https://{workspaceId}.cn-beijing.maas.aliyuncs.com"
    public static let chatPath = "/compatible-mode/v1/chat/completions"
    public static let asrPath = "/api/v1/services/aigc/multimodal-generation/generation"
    public let baseURL: String
    public let isUS: Bool

    public init?(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URLComponents(string: text), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              let host = url.host?.lowercased(), url.percentEncodedHost?.lowercased() == host,
              host.range(of: #"\A(?:ws|llm)-[a-z0-9]+(?:-[a-z0-9]+)*\.(cn-beijing|ap-southeast-1|us-east-1)\.maas\.aliyuncs\.com\z"#,
                         options: .regularExpression) != nil, (host.split(separator: ".").first?.count ?? 64) <= 63
        else { return nil }
        let path = url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path
        guard ["", "/compatible-mode/v1", "/api/v1", Self.chatPath, Self.asrPath].contains(path) else { return nil }
        baseURL = "https://" + host
        isUS = host.contains(".us-east-1.")
    }
}
