import Foundation

public enum ReleaseCheck: Equatable {
    case noRelease, current, newer(String), unavailable

    public static func result(status: Int, data: Data, installed: String) -> Self {
        guard status == 200,
              let releases = try? JSONDecoder().decode([Release].self, from: data) else { return .unavailable }
        let versions = releases.filter { !$0.draft && !$0.prerelease }.compactMap { valid($0.tag_name) }
        guard let latest = versions.max(by: { $0.compare($1, options: .numeric) == .orderedAscending }) else {
            return releases.allSatisfy({ $0.draft || $0.prerelease }) ? .noRelease : .unavailable
        }
        guard let local = valid(installed) else { return .unavailable }
        return latest.compare(local, options: .numeric) == .orderedDescending ? .newer(latest) : .current
    }

    private struct Release: Decodable { let tag_name: String; let draft, prerelease: Bool }
    private static func valid(_ value: String) -> String? {
        let v = value.hasPrefix("v") ? String(value.dropFirst()) : value
        return v.range(of: #"^[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}$"#, options: .regularExpression) == nil ? nil : v
    }

    public func message(_ l: InterfaceLanguage) -> String {
        switch self {
        case .noRelease: return l.text("暂时没有公开发行版。", "No public releases yet.")
        case .current: return l.text("已是最新版本。", "You’re up to date.")
        case .newer(let version): return l.text("发现新版本 \(version)，请前往 GitHub 下载。", "Version \(version) is available on GitHub.")
        case .unavailable: return l.text("无法检查更新，请稍后重试。", "Could not check for updates. Try again later.")
        }
    }
}
