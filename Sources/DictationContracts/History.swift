import Foundation

public enum HistoryRetention: String, CaseIterable, Codable, Sendable {
    case forever, days30, days7, day1, disabled

    public var seconds: TimeInterval {
        switch self {
        case .forever: return .infinity
        case .days30: return 30 * 86400
        case .days7: return 7 * 86400
        case .day1: return 86400
        case .disabled: return 0
        }
    }
}

public enum HistoryStatus: String, Codable, Sendable {
    case success, silent, empty, failed, processing, cancelled
}

public struct HistorySubmission: Codable, Equatable, Sendable {
    public let entryIDs: [UUID]
    public let text: String
    public let action: String
    public var original: String?
    public var learning: String?
    public var correctionModel: String?

    public init(entryIDs: [UUID], text: String, action: String) {
        self.entryIDs = entryIDs
        self.text = text
        self.action = action
    }
}

/// Metadata belongs to a particular request. Do not reconstruct it from today's preferences.
public struct HistoryAttempt: Codable, Equatable, Sendable, Identifiable {
    public var id = UUID()
    public var date = Date()
    public var provider: ProviderID
    public var mode: DictationMode
    public var language: String?
    public var target: String?
    public var models: [String]
    public var vocabularyTotal: Int?
    public var vocabularySent: Int?
    public var vocabularyNote: String?
    public var thinkingLevel: String?
    public var text: String
    public var transcript: String?
    public var error: String?
    public var status: HistoryStatus
    /// `nil` = the user's own key (records written before HeyType Cloud existed).
    public var route: ServiceRoute?

    public init(provider: ProviderID, mode: DictationMode, language: String? = nil,
                target: String? = nil, models: [String] = [], text: String = "",
                transcript: String? = nil, error: String? = nil, status: HistoryStatus = .success) {
        self.provider = provider
        self.mode = mode
        self.language = language
        self.target = mode == .translate ? target : nil
        self.models = models
        self.text = text
        self.transcript = transcript
        self.error = error
        self.status = status
    }
}

public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let mode: DictationMode
    public let provider: ProviderID
    public let appName: String?
    public var text: String
    public let audioDuration: TimeInterval
    public var status: HistoryStatus
    public var hasAudio: Bool
    public var flagged: Bool
    public var requiresSelection: Bool
    public var attempts: [HistoryAttempt]
    public var submission: HistorySubmission?
    public var delivery: String?
    /// The device that produced this record. `nil` = this device (records written before sync existed).
    public var deviceID: UUID?
    /// Last change of the record content, used by history sync. `nil` = unchanged since `date`.
    public var updatedAt: Date?
    public var original: HistoryAttempt? { attempts.first { $0.status == .success } ?? attempts.first }

    public init(
        id: UUID = UUID(), date: Date = Date(), mode: DictationMode, provider: ProviderID,
        appName: String?, text: String, audioDuration: TimeInterval, status: HistoryStatus = .success,
        hasAudio: Bool = false, requiresSelection: Bool = false
    ) {
        self.id = id
        self.date = date
        self.mode = mode
        self.provider = provider
        self.appName = appName
        self.text = text
        self.audioDuration = audioDuration
        self.status = status
        self.hasAudio = hasAudio
        self.requiresSelection = requiresSelection
        flagged = false
        attempts = []
    }

    /// Whether this record is a read-only copy synced from another device.
    public func isRemote(localDevice: UUID?) -> Bool {
        guard let deviceID, let localDevice else { return false }
        return deviceID != localDevice
    }

    public mutating func append(_ attempt: HistoryAttempt) {
        attempts.append(attempt)
        guard text.isEmpty else { return }
        status = attempt.status
        if attempt.status == .success { text = attempt.text }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        date = try c.decode(Date.self, forKey: .date)
        mode = try c.decode(DictationMode.self, forKey: .mode)
        provider = try c.decode(ProviderID.self, forKey: .provider)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        text = try c.decode(String.self, forKey: .text)
        audioDuration = try c.decode(TimeInterval.self, forKey: .audioDuration)
        status = try c.decodeIfPresent(HistoryStatus.self, forKey: .status) ?? .success
        hasAudio = try c.decodeIfPresent(Bool.self, forKey: .hasAudio) ?? false
        flagged = try c.decodeIfPresent(Bool.self, forKey: .flagged) ?? false
        requiresSelection = try c.decodeIfPresent(Bool.self, forKey: .requiresSelection) ?? false
        attempts = try c.decodeIfPresent([HistoryAttempt].self, forKey: .attempts) ?? []
        submission = try c.decodeIfPresent(HistorySubmission.self, forKey: .submission)
        delivery = try c.decodeIfPresent(String.self, forKey: .delivery)
        deviceID = try c.decodeIfPresent(UUID.self, forKey: .deviceID)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }
}

/// The archive keeps this projection encrypted independently of the transcript.
/// A fresh version identifies rows whose text or attempts need to be fetched again.
public struct HistorySummary: Codable, Identifiable, Equatable, Sendable {
    public static let pageSize = 200

    public let id: UUID
    public let version: UUID
    public let date: Date
    public let mode: DictationMode
    public let status: HistoryStatus
    public let characters: Int
    public let audioDuration: TimeInterval
    public let hasAudio: Bool
    public let group: [UUID]?
    /// Source device for list filtering; `nil` = this device.
    public let deviceID: UUID?

    public init(_ row: HistoryEntry) {
        id = row.id
        version = UUID()
        date = row.date
        mode = row.mode
        status = row.status
        characters = row.text.count
        audioDuration = row.audioDuration
        hasAudio = row.hasAudio
        group = row.submission?.entryIDs
        deviceID = row.deviceID
    }

    public static func newestFirst(_ a: Self, _ b: Self) -> Bool {
        a.date == b.date ? a.id.uuidString > b.id.uuidString : a.date > b.date
    }
}
