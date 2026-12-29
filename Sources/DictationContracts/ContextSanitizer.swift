import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

/// What kind of app the text goes to. Only this category is sent, never a window title.
public enum HostAppCategory: String, CaseIterable, Codable, Sendable {
    case imChat = "im_chat"
    case docEmail = "doc_email"
    case codeTerminal = "code_terminal"
    case mathScience = "math_science"
    case browserSearch = "browser_search"
    case general

    private static let table: [(HostAppCategory, [String])] = [
        (.imChat, ["com.tencent.xinwechat", "com.tencent.xin", "com.tencent.weworkmac", "com.tencent.ww",
                   "com.tencent.qq", "com.tencent.mqq", "com.electron.lark", "com.bytedance.macos.feishu",
                   "com.bytedance.ee.lark", "com.larksuite.larkapp", "com.alibaba.dingtalkmac", "com.laiwang.dingtalk",
                   "ru.keepcoder.telegram", "org.telegram.desktop", "ph.telegra.telegraph", "com.tinyspeck.slackmacgap",
                   "com.tinyspeck.chatlyio", "com.hnc.discord", "com.apple.mobilesms", "com.apple.ichat",
                   "net.whatsapp.whatsapp", "com.microsoft.teams", "com.microsoft.teams2"]),
        (.codeTerminal, ["com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.todesktop.230313mzl4w4u92",
                         "com.apple.dt.xcode", "com.jetbrains.", "com.google.android.studio", "dev.zed.zed",
                         "com.sublimetext.", "dev.warp.warp-stable", "com.googlecode.iterm2", "com.apple.terminal",
                         "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "io.alacritty", "org.wezfurlong.wezterm",
                         "com.github.wez.wezterm", "com.exafunction.windsurf"]),
        (.mathScience, ["texshop", "texstudio", "com.overleaf.", "org.jupyter.", "com.wolfram.",
                        "com.mathworks.matlab", "org.rstudio.", "fyi.typora.latex"]),
        (.docEmail, ["notion.id", "md.obsidian", "com.microsoft.word", "com.apple.iwork.pages", "com.apple.pages",
                     "com.microsoft.outlook", "com.apple.mail", "com.apple.mobilemail", "com.apple.notes",
                     "com.apple.mobilenotes", "com.apple.textedit", "com.kingsoft.wpsoffice.mac", "abnerworks.typora",
                     "com.readdle.smartemail-mac", "com.lark.docs"]),
        (.browserSearch, ["com.apple.safari", "com.apple.mobilesafari", "com.google.chrome", "com.microsoft.edgemac",
                          "org.mozilla.firefox", "company.thebrowser.browser", "com.brave.browser"]),
    ]

    /// Entries ending in "." match a family of apps; others match the ID itself or its helpers.
    public static func classify(bundleID: String?) -> HostAppCategory {
        guard let id = bundleID?.lowercased(), !id.isEmpty else { return .general }
        for (category, entries) in table {
            for entry in entries {
                if entry.hasSuffix(".") ? id.hasPrefix(entry) : (id == entry || id.hasPrefix(entry + ".")) { return category }
                if !entry.contains("."), id.split(separator: ".").contains(Substring(entry)) { return category }
            }
        }
        return .general
    }
}

/// Redacted context sent along with a request. `empty` means the setting is off or nothing was readable.
public struct DictationContext: Equatable, Sendable {
    public static let empty = DictationContext()
    /// The end of the text before the cursor, at most 120 Unicode scalars.
    public let precedingText: String?
    /// The end of the previous result in the same app, at most 100 scalars. Only a spelling reference.
    public let recentUtterance: String?
    public let appCategory: HostAppCategory?

    /// Always sanitizes, so unredacted text cannot get into a request by mistake.
    public init(precedingText: String? = nil, recentUtterance: String? = nil, appCategory: HostAppCategory? = nil) {
        self.precedingText = precedingText.flatMap { ContextSanitizer.sanitize($0, limit: ContextSanitizer.precedingLimit) }
        self.recentUtterance = recentUtterance.flatMap { ContextSanitizer.sanitize($0, limit: ContextSanitizer.recentLimit) }
        self.appCategory = appCategory
    }

    public var isEmpty: Bool { self == .empty }
}

public enum ContextSanitizer {
    public static let precedingLimit = 120
    public static let recentLimit = 100

    private static let secrets: [NSRegularExpression] = [
        #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|\z)"#,
        #"(?i)bearer\s+\S+"#,
        #"(?i)\bsk-[a-z0-9_-]{12,}"#,
        #"AIza[\w-]{24,}"#,
        #"\bAKIA[0-9A-Z]{16}\b"#,
        #"\bgh[pousr]_[A-Za-z0-9_]{20,}"#,
        #"\bxox[abprs]-[A-Za-z0-9-]{10,}"#,
        #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*)?"#,
        // The label stays readable; its value, up to the next space or CJK punctuation, does not.
        #"(?i)(?<=password|passwd|api[_ -]key|apikey|secret|token|密码|口令|密钥)\s*(?:[:=：＝]|是|为)\s*[^\s，。；、！？]+"#,
        #"(?i)(?<=://)[^\s/@:]+:[^\s/@]+(?=@)"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    private static let longToken = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9+/_=-])[A-Za-z0-9+/_=-]{24,}(?![A-Za-z0-9+/_=-])"#)

    private static let numbers: [NSRegularExpression] = [
        // Card, identity and phone numbers, also when grouped with spaces or dashes.
        #"(?<![0-9])[0-9]{17}[0-9Xx](?![0-9A-Za-z])"#,
        #"(?<![0-9])[0-9]{4}(?:[ -]?[0-9]{4}){2,3}(?:[ -]?[0-9]{1,3})?(?![0-9])"#,
        #"(?<![0-9])(?:\+?86[ -]?)?1[3-9][0-9](?:[ -]?[0-9]{4}){2}(?![0-9])"#,
        #"(?<![0-9])[0-9]{11,}(?![0-9])"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// Redacts first and truncates afterwards, so a secret cut in half by the limit is still recognized.
    public static func sanitize(_ raw: String, limit: Int = precedingLimit) -> String? {
        // A bounded window keeps this fast on large documents.
        var text = lastScalars(raw, max(limit * 8, 1_024))
        text = String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !($0.properties.generalCategory == .control)
        }))
        for pattern in secrets { text = replace(pattern, in: text, with: "[REDACTED]") }
        text = redactTokens(text)
        for pattern in numbers { text = replace(pattern, in: text, with: "[NUM]") }
        text = lastScalars(text, limit)
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// Keeps the end of the text, counted in Unicode scalars, without splitting a visible character.
    public static func lastScalars(_ text: String, _ limit: Int) -> String {
        guard text.unicodeScalars.count > limit else { return text }
        var count = 0
        var start = text.endIndex
        while start > text.startIndex {
            let previous = text.index(before: start)
            count += text[previous].unicodeScalars.count
            if count > limit { break }
            start = previous
        }
        return String(text[start...])
    }

    private static func replace(_ pattern: NSRegularExpression, in text: String, with mark: String) -> String {
        pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                         withTemplate: NSRegularExpression.escapedTemplate(for: mark))
    }

    /// Random-looking strings: long, with digits and letters, and high character entropy. Paths and
    /// identifiers such as `user_profile_settings_controller` stay.
    private static func redactTokens(_ text: String) -> String {
        var result = text
        for match in longToken.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let token = result[range]
            guard token.contains(where: \.isNumber), token.contains(where: \.isLetter), entropy(token) >= 3.5 else { continue }
            result.replaceSubrange(range, with: "[REDACTED]")
        }
        return result
    }

    private static func entropy(_ token: Substring) -> Double {
        var counts: [Character: Int] = [:]
        for letter in token { counts[letter, default: 0] += 1 }
        let total = Double(token.count)
        return counts.values.reduce(0) { sum, n in
            let p = Double(n) / total
            return sum - p * log2(p)
        }
    }
}

/// The end of the last result per app (or, on App Store iOS builds, per document). Memory only.
public struct RecentUtteranceCache: Sendable {
    public static let lifetime: TimeInterval = 180
    private var items: [String: (text: String, at: Date)] = [:]

    public init() {}

    public mutating func store(_ text: String, for key: String?, at now: Date = Date()) {
        guard let key, !key.isEmpty else { return }
        items = items.filter { now.timeIntervalSince($0.value.at) <= Self.lifetime }
        items[key] = ContextSanitizer.sanitize(text, limit: ContextSanitizer.recentLimit).map { ($0, now) }
    }

    public func text(for key: String?, at now: Date = Date()) -> String? {
        guard let key, let item = items[key] else { return nil }
        let age = now.timeIntervalSince(item.at)
        return age >= 0 && age <= Self.lifetime ? item.text : nil
    }

    public mutating func removeAll() { items.removeAll() }
}

public enum ContextPolicy {
    /// Picks the context for one request.
    /// - Parameters:
    ///   - preceding: text before the cursor; `""` = the field was read and is empty, `nil` = unreadable.
    ///   - recent: the cached utterance of the same app, if still valid.
    public static func context(preceding: String?, recent: String?, category: HostAppCategory) -> DictationContext {
        if let preceding, !preceding.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return DictationContext(precedingText: preceding, appCategory: category)
        }
        // Monaco editors expose a one-line shim whose empty value says nothing about the document, and
        // WeChat exposes no field at all. The utterance is a term reference there, never the sentence
        // being continued. Other unreadable fields may contain text, so they get no guess.
        let usable = preceding != nil || category == .imChat || category == .codeTerminal
        return DictationContext(recentUtterance: usable ? recent : nil, appCategory: category)
    }
}
