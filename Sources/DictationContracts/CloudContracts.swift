import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

/// Which model service handles requests on this device.
/// `byok` keeps using `DictationSettings.provider` and the user's own API key.
/// `offline` runs locally on the device using Apple's built-in speech recognition.
public enum ServiceRoute: String, Codable, CaseIterable, Sendable {
    case byok, cloud, offline
}

/// The period a site-wide HeyType Cloud limit applies to (`details.period`).
public enum CloudPausePeriod: String, Codable, Sendable {
    case day, month
}

/// Date wording shared by cloud error messages.
public enum CloudDate {
    public static func text(_ date: Date, _ language: InterfaceLanguage) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language.usesChinese ? "zh_CN" : "en_US_POSIX")
        formatter.dateFormat = language.usesChinese ? "M月d日 HH:mm" : "MMM d, HH:mm"
        return formatter.string(from: date)
    }

    public static func pause(_ period: CloudPausePeriod, _ resumesAt: Date?, _ language: InterfaceLanguage) -> String {
        let scope = period == .month ? language.text("本月", "this month") : language.text("今日", "today")
        guard let resumesAt else {
            return language.text("HeyType 云端\(scope)暂停服务。", "HeyType Cloud is paused \(scope).")
        }
        return language.text("HeyType 云端\(scope)暂停服务，将于 \(text(resumesAt, language)) 恢复。",
                             "HeyType Cloud is paused \(scope). It resumes on \(text(resumesAt, language)).")
    }
}

public extension TermTimestamps {
    static func make(createdAt: Date?, updatedAt: Date) -> TermTimestamps {
        TermTimestamps(createdAt: createdAt, updatedAt: updatedAt)
    }
}
