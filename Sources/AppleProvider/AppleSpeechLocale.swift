import DictationContracts
import Foundation

/// Resolves HeyType BCP-47 speech language hints and user system languages to Apple `Speech` locales.
public enum AppleSpeechLocale {
    public struct Match: Equatable, Sendable {
        public let identifier: String
        public let onDeviceReady: Bool

        public init(identifier: String, onDeviceReady: Bool) {
            self.identifier = identifier
            self.onDeviceReady = onDeviceReady
        }
    }

    /// Normalizes a locale tag (`zh_CN` / `zh-cn` -> `zh-cn`) for lookup against `supportedLocales`.
    public static func canonicalKey(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
    }

    /// Maps HeyType's speech language tag (e.g. `cmn-Hans-CN`, `yue-Hant-HK`) into ordered Apple Speech candidates.
    public static func mappedIdentifiers(for tag: String) -> [String] {
        let key = canonicalKey(tag)
        guard !key.isEmpty else { return [] }

        if key.hasPrefix("yue") || key == "zh-hant-hk" || key == "zh-hk" {
            return ["zh-HK", "yue-CN"]
        }
        if key.hasPrefix("cmn-hant") || key.hasPrefix("zh-hant") || key == "zh-tw" || key == "zh-mo" {
            return ["zh-TW", "zh-HK", "zh-CN"]
        }
        if key.hasPrefix("cmn") || key.hasPrefix("zh-hans") || key == "zh-cn" || key == "zh-sg" || key == "zh" {
            return ["zh-CN", "zh-TW"]
        }
        if key == "en" {
            return ["en-US", "en-GB"]
        }
        if key.hasPrefix("en-") {
            let normalized = preserveRegionCase(tag)
            return normalized.lowercased() == "en-us" ? ["en-US"] : [normalized, "en-US"]
        }

        // General BCP-47 language-script-region tag -> try exact first, then language-region, then prefix match.
        let parts = tag.replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
        var out = [preserveRegionCase(tag)]
        if parts.count >= 3, parts[1].count == 4 {
            let collapsed = "\(parts[0].lowercased())-\(parts[2].uppercased())"
            if !out.contains(where: { canonicalKey($0) == canonicalKey(collapsed) }) {
                out.append(collapsed)
            }
        }
        return out
    }

    /// Resolves the best Apple Speech locale.
    /// - When `languageHint` is explicitly set, stays faithful to that language (reporting `onDeviceReady: false`
    ///   if its offline model is not installed, rather than transcribing in an unrelated language).
    /// - When `languageHint` is `nil` (automatic), picks the first preferred system language whose offline model
    ///   is ready on-device, falling back to `zh-CN` and `en-US`.
    public static func resolve(
        languageHint: String?,
        preferredLanguages: [String] = Locale.preferredLanguages,
        supported: Set<String>,
        supportsOnDevice: (String) -> Bool
    ) -> Match? {
        guard !supported.isEmpty else { return nil }
        var byKey: [String: String] = [:]
        var byLanguagePrefix: [String: [String]] = [:]
        for id in supported.sorted() {
            let key = canonicalKey(id)
            byKey[key] = id
            if let prefix = key.split(separator: "-").first.map(String.init) {
                byLanguagePrefix[prefix, default: []].append(id)
            }
        }

        func expand(_ candidate: String) -> [String] {
            let key = canonicalKey(candidate)
            if let exact = byKey[key] { return [exact] }
            let prefix = key.split(separator: "-").first.map(String.init) ?? key
            return byLanguagePrefix[prefix] ?? []
        }

        if let hint = languageHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
            var matched: [String] = []
            for candidate in mappedIdentifiers(for: hint) {
                for resolved in expand(candidate) where !matched.contains(resolved) {
                    matched.append(resolved)
                }
            }
            if let ready = matched.first(where: supportsOnDevice) {
                return Match(identifier: ready, onDeviceReady: true)
            }
            if let first = matched.first {
                return Match(identifier: first, onDeviceReady: false)
            }
            return nil
        }

        var autoCandidates: [String] = []
        for preferred in preferredLanguages + ["zh-CN", "en-US"] {
            for candidate in mappedIdentifiers(for: preferred) {
                for resolved in expand(candidate) where !autoCandidates.contains(resolved) {
                    autoCandidates.append(resolved)
                }
            }
        }
        if let ready = autoCandidates.first(where: supportsOnDevice) {
            return Match(identifier: ready, onDeviceReady: true)
        }
        if let first = autoCandidates.first {
            return Match(identifier: first, onDeviceReady: false)
        }
        return nil
    }

    public static func displayName(for identifier: String, language: InterfaceLanguage = .chinese) -> String {
        let locale = Locale(identifier: language.usesChinese ? "zh-Hans" : "en")
        return locale.localizedString(forIdentifier: identifier) ?? identifier
    }

    private static func preserveRegionCase(_ raw: String) -> String {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .map(String.init)
        guard !parts.isEmpty else { return raw }
        return parts.enumerated().map { index, part in
            if index == 0 { return part.lowercased() }
            if part.count == 2 { return part.uppercased() }
            if part.count == 4 { return part.prefix(1).uppercased() + part.dropFirst().lowercased() }
            return part
        }.joined(separator: "-")
    }
}
