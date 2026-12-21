import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

/// Which model service handles requests on this device.
/// `byok` keeps using `DictationSettings.provider` and the user's own API key.
/// `offline` runs locally on the device using the chosen `OfflineEngine`.
public enum ServiceRoute: String, Codable, CaseIterable, Sendable {
    case byok, cloud, offline
}

/// Which local speech recognition engine powers offline dictation and automatic offline fallback.
/// - `apple`: System built-in `Speech` framework (0 MB extra download, minimal battery & background RAM).
/// - `zipformer`: Optional on-demand bilingual zh-en `sherpa-onnx` int8 Zipformer pack (strong code-switching & punctuation, higher CPU/battery consumption on mobile).
public enum OfflineEngine: String, Codable, CaseIterable, Sendable {
    case apple
    case zipformer
}

/// Download, verification, and disk installation state of the optional Zipformer offline model pack.
public enum ZipformerPackState: Equatable, Sendable {
    case notInstalled
    case downloading(downloadedBytes: Int64, totalBytes: Int64)
    case extracting
    case verifying
    case installed(bytesOnDisk: Int64)
    case failed(String)

    public var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    public var isBusy: Bool {
        switch self {
        case .downloading, .extracting, .verifying: return true
        default: return false
        }
    }

    public var progressFraction: Double? {
        guard case let .downloading(done, total) = self, total > 0 else { return nil }
        return min(1, max(0, Double(done) / Double(total)))
    }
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
