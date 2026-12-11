import Foundation

public enum HistoryRetention: String, CaseIterable, Codable, Sendable {
    case forever, days30, days7, day1, disabled
}

public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let mode: DictationMode
    public let provider: ProviderID
    public let appName: String?
    public let text: String
    public let audioDuration: TimeInterval

    public init(
        id: UUID = UUID(), date: Date = Date(), mode: DictationMode, provider: ProviderID,
        appName: String?, text: String, audioDuration: TimeInterval
    ) {
        self.id = id
        self.date = date
        self.mode = mode
        self.provider = provider
        self.appName = appName
        self.text = text
        self.audioDuration = audioDuration
    }
}
