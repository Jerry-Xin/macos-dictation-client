import DictationContracts
import Foundation

// Request and response models of the HeyType application API (backend design doc, section 5).
// Field names are snake_case on the wire; times are Unix milliseconds unless noted.
// Unknown response fields are ignored so the server can add fields freely.
// Keep this directory byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

public enum CloudJSON {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}

public extension Date {
    /// Unix milliseconds, the API time format.
    var cloudMillis: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
    init(cloudMillis: Int64) { self.init(timeIntervalSince1970: TimeInterval(cloudMillis) / 1000) }
}

// MARK: - Errors

/// `{"error": {"message", "type", "code", "param", "details"}}`
public struct CloudErrorBody: Decodable, Sendable {
    public let message: String?
    public let type: String?
    public let code: String?
    public let param: String?
    public let details: CloudErrorDetails?
}

public struct CloudErrorDetails: Decodable, Sendable, Equatable {
    public var resetsAt: Int64?
    public var dimension: String?
    public var period: String?
    public var kind: String?
    public var version: String?
    public var feature: String?
    public var status: Int?

    public init(resetsAt: Int64? = nil, dimension: String? = nil, period: String? = nil, kind: String? = nil,
                version: String? = nil, feature: String? = nil, status: Int? = nil) {
        self.resetsAt = resetsAt
        self.dimension = dimension
        self.period = period
        self.kind = kind
        self.version = version
        self.feature = feature
        self.status = status
    }
}

struct CloudErrorEnvelope: Decodable { let error: CloudErrorBody }

// MARK: - Account

public struct CloudDeviceInfo: Codable, Sendable, Equatable {
    public var id: String
    public var platform: String
    public var model: String
    public var osVersion: String
    public var appVersion: String
    public var name: String

    public init(id: String, platform: String, model: String, osVersion: String, appVersion: String, name: String) {
        self.id = id
        self.platform = platform
        self.model = model
        self.osVersion = osVersion
        self.appVersion = appVersion
        self.name = name
    }
}

struct EmailStartRequest: Encodable { let email: String }

struct EmailVerifyRequest: Encodable {
    let email: String
    let code: String
    let device: CloudDeviceInfo
}

struct RefreshRequest: Encodable { let refreshToken: String }

public struct CloudUser: Codable, Sendable, Equatable {
    public let id: String
    public let email: String
    public let displayName: String?
    public let createdAt: Int64?
}

public struct CloudSessionDevice: Codable, Sendable, Equatable {
    public let id: String
    public let name: String?
    public let historySync: Bool?
}

/// Response of `/v1/auth/email/verify` and `/v1/auth/refresh`.
public struct TokenResponse: Decodable, Sendable {
    public let accessToken: String
    public let accessExpiresAt: Int64
    public let refreshToken: String
    public let refreshExpiresAt: Int64
    public let user: CloudUser?
    public let device: CloudSessionDevice?
    public let isNewUser: Bool?
    public let consents: [String: String?]?
}

public struct MeResponse: Decodable, Sendable {
    public let user: CloudUser?
    public let id: String?
    public let email: String?
    public let usage: CloudUsage?
    public let consents: [String: CloudConsentState?]?
    public let device: CloudSessionDevice?
    /// `"clipboard_only"` for temporary paired devices (`server-wire.md` §4).
    public let scope: String?
    public let expiresAt: Int64?
    public let pairingId: String?
}

/// `/v1/me` reports consent state either as a version string or as an object with `version`.
public struct CloudConsentState: Decodable, Sendable, Equatable {
    public let version: String?

    public init(version: String?) { self.version = version }

    public init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(String.self) {
            version = value
            return
        }
        struct Object: Decodable { let version: String? }
        version = try Object(from: decoder).version
    }
}

// MARK: - Consents and legal text

public enum ConsentKind: String, Codable, CaseIterable, Sendable {
    case privacy
    case cloudAudio = "cloud_audio"
    case historySync = "history_sync"
}

public struct LegalText: Decodable, Sendable, Equatable {
    public let kind: String
    public let version: String
    public let title: String
    public let contentMarkdown: String
    public let publishedAt: Int64?
}

struct ConsentRequest: Encodable {
    let kind: String
    let version: String
}

public struct ConsentReceipt: Decodable, Sendable {
    public let id: String?
    public let grantedAt: Int64?
}

// MARK: - Devices

public struct CloudDevice: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let platform: String?
    public let model: String?
    public let name: String
    public let createdAt: Int64?
    public let lastSeenAt: Int64?
    public let removedAt: Int64?
    public let historySync: Bool?
    public let isCurrent: Bool?
    public let temporary: Bool?
}

struct DeviceList: Decodable {
    let devices: [CloudDevice]?
    let data: [CloudDevice]?
    let items: [CloudDevice]?
    var all: [CloudDevice] { devices ?? data ?? items ?? [] }
}

struct DeviceRename: Encodable { let name: String }
struct HistorySyncToggle: Encodable { let enabled: Bool }
struct DeleteAccountRequest: Encodable { let confirm: String }

// MARK: - Config and usage

public struct CloudUsageCounter: Codable, Sendable, Equatable {
    public var used: Int64
    public var limit: Int64?
    public var input: Int64?
    public var output: Int64?

    public init(used: Int64, limit: Int64?, input: Int64? = nil, output: Int64? = nil) {
        self.used = used
        self.limit = limit
        self.input = input
        self.output = output
    }

    /// Fraction of the limit in use, `nil` without a limit.
    public var fraction: Double? {
        guard let limit, limit > 0 else { return nil }
        return Double(used) / Double(limit)
    }
}

/// Weekly actual usage of the account (`/v1/config` `usage`, chat `heytype.quota`).
public struct CloudUsage: Codable, Sendable, Equatable {
    public var tokens: CloudUsageCounter
    public var audioSeconds: CloudUsageCounter
    public var resetsAt: Int64?

    public init(tokens: CloudUsageCounter, audioSeconds: CloudUsageCounter, resetsAt: Int64?) {
        self.tokens = tokens
        self.audioSeconds = audioSeconds
        self.resetsAt = resetsAt
    }

    /// The higher of the token and audio usage percentages (0...999.99).
    public var percentValue: Double {
        let fraction = max(tokens.fraction ?? 0, audioSeconds.fraction ?? 0)
        return min(max(fraction, 0), 9.9999) * 100
    }

    /// Percentage formatted with two decimal places (e.g. `"0.05"`, `"36.79"`).
    public var percentText: String {
        let hundredths = Int((percentValue * 100).rounded())
        return "\(hundredths / 100).\(String(format: "%02d", hundredths % 100))"
    }

    /// The displayed integer percentage (0...999, rounded down).
    public var percent: Int {
        Int(percentValue.rounded(.down))
    }
}

public struct CloudProfile: Codable, Sendable, Equatable {
    public let id: String
    public let title: String
}

public struct CloudLimits: Codable, Sendable, Equatable {
    public let maxAudioSeconds: Int?
    public let dictionaryCapacity: Int?
    public let vocabularyLimit: Int?
    public let maxSelectedText: Int?

    public init(maxAudioSeconds: Int? = nil, dictionaryCapacity: Int? = nil,
                vocabularyLimit: Int? = nil, maxSelectedText: Int? = nil) {
        self.maxAudioSeconds = maxAudioSeconds
        self.dictionaryCapacity = dictionaryCapacity
        self.vocabularyLimit = vocabularyLimit
        self.maxSelectedText = maxSelectedText
    }
}

public struct CloudFeatures: Codable, Sendable, Equatable {
    public var historySync: Bool
    public var dictionarySync: Bool
    public var stats: Bool
    public var settingsSync: Bool
    public var stream: Bool
    // Each of these is off unless the server says otherwise; the client then keeps its batch behavior.
    public var realtimeWs: Bool
    public var textTasks: Bool
    public var clipboardRelay: Bool
    public var snippetsSync: Bool
    public var pairing: Bool

    public init(historySync: Bool = true, dictionarySync: Bool = true, stats: Bool = false,
                settingsSync: Bool = false, stream: Bool = false, realtimeWs: Bool = false, textTasks: Bool = false,
                clipboardRelay: Bool = false, snippetsSync: Bool = false, pairing: Bool = false) {
        self.realtimeWs = realtimeWs
        self.textTasks = textTasks
        self.clipboardRelay = clipboardRelay
        self.snippetsSync = snippetsSync
        self.pairing = pairing
        self.historySync = historySync
        self.dictionarySync = dictionarySync
        self.stats = stats
        self.settingsSync = settingsSync
        self.stream = stream
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        historySync = (try? c.decodeIfPresent(Bool.self, forKey: .historySync)) ?? false
        dictionarySync = (try? c.decodeIfPresent(Bool.self, forKey: .dictionarySync)) ?? false
        stats = (try? c.decodeIfPresent(Bool.self, forKey: .stats)) ?? false
        settingsSync = (try? c.decodeIfPresent(Bool.self, forKey: .settingsSync)) ?? false
        stream = (try? c.decodeIfPresent(Bool.self, forKey: .stream)) ?? false
        realtimeWs = (try? c.decodeIfPresent(Bool.self, forKey: .realtimeWs)) ?? false
        textTasks = (try? c.decodeIfPresent(Bool.self, forKey: .textTasks)) ?? false
        clipboardRelay = (try? c.decodeIfPresent(Bool.self, forKey: .clipboardRelay)) ?? false
        snippetsSync = (try? c.decodeIfPresent(Bool.self, forKey: .snippetsSync)) ?? false
        pairing = (try? c.decodeIfPresent(Bool.self, forKey: .pairing)) ?? false
    }

    public func isEnabled(_ feature: CloudFeature) -> Bool {
        switch feature {
        case .historySync: historySync
        case .dictionarySync: dictionarySync
        case .clipboardRelay: clipboardRelay
        case .snippetsSync: snippetsSync
        case .pairing: pairing
        }
    }
}

/// Features an administrator can switch off (`403 forbidden` with `details.feature`).
public enum CloudFeature: String, Codable, Sendable {
    case historySync = "history_sync"
    case dictionarySync = "dictionary_sync"
    case clipboardRelay = "clipboard_relay"
    case snippetsSync = "snippets_sync"
    case pairing
}

public struct CloudConfig: Decodable, Sendable, Equatable {
    public let models: [String]?
    public let profile: CloudProfile?
    public let limits: CloudLimits?
    public let usage: CloudUsage?
    public let minVersion: [String: String]?
    public let features: CloudFeatures
    public let consentVersions: [String: String]

    public func consentVersion(_ kind: ConsentKind) -> String? { consentVersions[kind.rawValue] }
}

public enum UsagePeriod: String, Sendable { case day, week, month }

public struct UsageReport: Decodable, Sendable, Equatable {
    public let period: String
    public let timezone: String?
    public let items: [UsageItem]

    /// Periods with at least one recorded request, token, or audio second.
    public var activeItems: [UsageItem] { items.filter(\.hasUsage) }
}

public struct UsageItem: Decodable, Sendable, Equatable {
    public let period: String
    public let requests: Int64
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let totalTokens: Int64
    public let audioSeconds: Int64

    public var hasUsage: Bool {
        requests > 0 || inputTokens > 0 || outputTokens > 0 || totalTokens > 0 || audioSeconds > 0
    }
}

// MARK: - Chat Completions

public struct ChatRequest: Encodable, Sendable {
    public var model: String
    public var messages: [ChatMessage]
    public var stream = false
    public var heytype: HeyTypeExtension?
}

public struct ChatMessage: Encodable, Sendable {
    public var role = "user"
    public var content: ChatContent
}

public enum ChatContent: Encodable, Sendable {
    case text(String)
    case parts([ContentPart])

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .text(let value): try c.encode(value)
        case .parts(let parts): try c.encode(parts)
        }
    }
}

public enum ContentPart: Encodable, Sendable {
    case inputAudio(data: String, format: String)
    case text(String)

    private enum Keys: String, CodingKey { case type, inputAudio, text }
    private enum AudioKeys: String, CodingKey { case data, format }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .inputAudio(let data, let format):
            try c.encode("input_audio", forKey: .type)
            var audio = c.nestedContainer(keyedBy: AudioKeys.self, forKey: .inputAudio)
            try audio.encode(data, forKey: .data)
            try audio.encode(format, forKey: .format)
        case .text(let value):
            try c.encode("text", forKey: .type)
            try c.encode(value, forKey: .text)
        }
    }
}

public struct HeyTypeExtension: Encodable, Sendable {
    public var entryId: String?
    public var languageHint: String?
    public var writingVariant: String?
    public var targetLanguage: String?
    public var style: String?
    public var whisper = false
    public var vocabulary: VocabularySource?
    /// `heytype-learn` only: the reply shape the client accepts. When set, nothing else is sent.
    public var learnFormat: String?
    /// `"text"` for tasks without audio.
    public var inputModality: String?
    public var dialectOutput: String?
    public var textPreset: String?
    public var rewriteSchema: String?
    public var context: HeyTypeContext?

    private enum Keys: String, CodingKey {
        case entryId, languageHint, writingVariant, targetLanguage, style, whisper, vocabulary, learnFormat
        case inputModality, dialectOutput, textPreset, rewriteSchema, context
    }

    // Explicit nulls keep the request shape identical to the backend documentation.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        if let learnFormat {
            try c.encode(learnFormat, forKey: .learnFormat)
            return
        }
        try c.encode(entryId, forKey: .entryId)
        try c.encode(languageHint, forKey: .languageHint)
        try c.encode(writingVariant, forKey: .writingVariant)
        try c.encode(targetLanguage, forKey: .targetLanguage)
        try c.encode(style ?? "", forKey: .style)
        try c.encode(whisper, forKey: .whisper)
        try c.encodeIfPresent(vocabulary, forKey: .vocabulary)
        try c.encodeIfPresent(inputModality, forKey: .inputModality)
        try c.encodeIfPresent(dialectOutput, forKey: .dialectOutput)
        try c.encodeIfPresent(textPreset, forKey: .textPreset)
        try c.encodeIfPresent(rewriteSchema, forKey: .rewriteSchema)
        try c.encodeIfPresent(context, forKey: .context)
    }

    /// Adds the options shared by audio, realtime and text requests. Defaults are left out.
    mutating func apply(_ options: RequestOptions, mode: DictationMode) {
        context = HeyTypeContext(options.context)
        dialectOutput = options.dialectOutput == .mandarin ? nil : options.dialectOutput.rawValue
        whisper = options.whisper
        if mode == .dictate || mode == .rewrite { textPreset = options.textPreset?.rawValue }
    }
}

public struct HeyTypeContext: Codable, Equatable, Sendable {
    public var appCategory: String?
    public var precedingText: String?
    public var recentSessionUtterance: String?

    /// `DictationContext` is already redacted and within the length limits.
    public init?(_ context: DictationContext) {
        guard !context.isEmpty else { return nil }
        appCategory = context.appCategory?.rawValue
        precedingText = context.precedingText
        recentSessionUtterance = context.recentUtterance
    }
}

public enum VocabularySource: Encodable, Sendable, Equatable {
    case cloud
    case inline([String])
    case none

    private enum Keys: String, CodingKey { case source, terms }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .cloud: try c.encode("cloud", forKey: .source)
        case .inline(let terms):
            try c.encode("inline", forKey: .source)
            try c.encode(terms, forKey: .terms)
        case .none: try c.encode("none", forKey: .source)
        }
    }
}

public struct ChatResponse: Decodable, Sendable {
    public let id: String?
    public let model: String?
    public let choices: [ChatChoice]
    public let usage: ChatUsage?
    public let heytype: HeyTypeResult?

    public var text: String? { choices.first?.message.content }
}

public struct ChatChoice: Decodable, Sendable {
    public let index: Int?
    public let finishReason: String?
    public let message: ChatResponseMessage
}

public struct ChatResponseMessage: Decodable, Sendable {
    public let role: String?
    public let content: String?
}

public struct ChatUsage: Decodable, Sendable, Equatable {
    public let promptTokens: Int64?
    public let completionTokens: Int64?
    public let totalTokens: Int64?
}

public struct HeyTypeResult: Decodable, Sendable {
    public let provider: String?
    public let models: [String]?
    public let calls: [HeyTypeCall]?
    public let transcript: String?
    public let promptVersion: String?
    public let thinkingLevel: String?
    public let vocabulary: HeyTypeVocabularyReport?
    public let words: Int?
    public let quota: CloudUsage?
    /// `rewrite_schema: instruction_v1` only: `"spelling"` or `"edit"`.
    public let rewriteKind: String?
    /// Position of the corrected word, in Unicode scalars of the final text.
    public let spellingRange: ScalarRange?

    public struct ScalarRange: Decodable, Sendable, Equatable {
        public let start: Int
        public let length: Int
    }
}

public struct HeyTypeCall: Decodable, Sendable {
    public let provider: String?
    public let model: String
    public let usageReported: Bool?
    public let usage: HeyTypeCallUsage?
}

public struct HeyTypeCallUsage: Decodable, Sendable {
    public let inputTokens: Int64?
    public let outputTokens: Int64?
    public let totalTokens: Int64?
    public let audioSeconds: Double?
}

public struct HeyTypeVocabularyReport: Decodable, Sendable {
    public let total: Int?
    public let sent: Int?
    public let note: String?
}

// MARK: - Sync

public struct SyncPage<Change: Decodable & Sendable>: Decodable, Sendable {
    public let changes: [Change]
    public let cursor: Int64
    public let hasMore: Bool
}

public struct SyncPushResponse<Result: Decodable & Sendable>: Decodable, Sendable {
    public let results: [Result]
    public let cursor: Int64?
}

struct SyncPushBody<Change: Encodable>: Encodable { let changes: [Change] }

/// One dictionary operation (`add`, `rename`, `delete`, `set_enabled`).
public struct DictionaryOperation: Encodable, Sendable, Equatable {
    public var op: String
    public var clientRef: String?
    public var termId: String?
    public var term: String?
    public var source: String?
    public var enabled: Bool?
    public var at: Int64

    public static func add(ref: UUID, term: String, source: TermSourceKind, at: Date) -> Self {
        Self(op: "add", clientRef: ref.uuidString.lowercased(), term: term, source: source.rawValue, at: at.cloudMillis)
    }
    public static func rename(_ id: String, to term: String, at: Date) -> Self {
        Self(op: "rename", termId: id, term: term, at: at.cloudMillis)
    }
    public static func delete(_ id: String, at: Date) -> Self { Self(op: "delete", termId: id, at: at.cloudMillis) }
    public static func setEnabled(_ id: String, _ enabled: Bool, at: Date) -> Self {
        Self(op: "set_enabled", termId: id, enabled: enabled, at: at.cloudMillis)
    }
}

public struct RemoteTermSource: Decodable, Sendable, Equatable {
    public let deviceId: String
    public let source: String
    public let firstAddedAt: Int64?
    public let lastAddedAt: Int64?
}

public struct RemoteTermVariant: Decodable, Sendable, Equatable {
    public let spelling: String
    public let deviceId: String?
    public let at: Int64?
}

/// Server state of one dictionary term (pull change, or the state attached to a push result).
public struct RemoteTerm: Decodable, Sendable, Equatable {
    public let termId: String
    public let term: String
    public let matchKey: String?
    public let enabled: Bool
    public let deleted: Bool
    public let createdAt: Int64?
    public let updatedAt: Int64?
    public let seq: Int64?
    public let sources: [RemoteTermSource]?
    public let variants: [RemoteTermVariant]?

    private enum CodingKeys: String, CodingKey {
        case termId, term, matchKey, enabled, deleted, createdAt, updatedAt, seq, sources, variants, id
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        termId = try c.decodeIfPresent(String.self, forKey: .termId) ?? c.decode(String.self, forKey: .id)
        term = try c.decode(String.self, forKey: .term)
        matchKey = try c.decodeIfPresent(String.self, forKey: .matchKey)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        createdAt = try c.decodeIfPresent(Int64.self, forKey: .createdAt)
        updatedAt = try c.decodeIfPresent(Int64.self, forKey: .updatedAt)
        seq = try c.decodeIfPresent(Int64.self, forKey: .seq)
        sources = try c.decodeIfPresent([RemoteTermSource].self, forKey: .sources)
        variants = try c.decodeIfPresent([RemoteTermVariant].self, forKey: .variants)
    }
}

public struct DictionaryPushResult: Decodable, Sendable {
    public let status: String
    public let clientRef: String?
    public let termId: String?
    public let term: RemoteTerm?
    public let overBy: Int?
    public let message: String?

    private enum CodingKeys: String, CodingKey { case status, clientRef, termId, term, state, overBy, message }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(String.self, forKey: .status)
        clientRef = try c.decodeIfPresent(String.self, forKey: .clientRef)
        overBy = try c.decodeIfPresent(Int.self, forKey: .overBy)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        // The full term state may be nested under `term` or `state`, or flattened into the result.
        let nested = (try? c.decodeIfPresent(RemoteTerm.self, forKey: .term))
            ?? (try? c.decodeIfPresent(RemoteTerm.self, forKey: .state))
        term = nested ?? (try? RemoteTerm(from: decoder))
        termId = try c.decodeIfPresent(String.self, forKey: .termId) ?? term?.termId
    }
}

/// History record as exchanged with `/v1/sync/history`.
public struct RemoteHistoryEntry: Codable, Sendable, Equatable {
    public var id: String
    public var deviceId: String
    public var createdAt: Int64
    public var updatedAt: Int64
    public var mode: String
    public var status: String
    public var route: String?
    public var provider: String?
    public var appName: String?
    public var audioMs: Int64?
    public var text: String
    public var finalText: String?
    public var attempts: String?
    public var deleted: Bool?
    public var seq: Int64?

    // Explicit nulls for the optional content fields keep the upsert shape documented.
    private enum CodingKeys: String, CodingKey {
        case id, deviceId, createdAt, updatedAt, mode, status, route, provider, appName, audioMs, text, finalText
        case attempts, deleted, seq
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(mode, forKey: .mode)
        try c.encode(status, forKey: .status)
        try c.encode(route, forKey: .route)
        try c.encode(provider, forKey: .provider)
        try c.encode(appName, forKey: .appName)
        try c.encode(audioMs ?? 0, forKey: .audioMs)
        try c.encode(text, forKey: .text)
        try c.encode(finalText, forKey: .finalText)
        try c.encode(attempts ?? "[]", forKey: .attempts)
    }
}

public struct HistoryOperation: Encodable, Sendable {
    public var op: String
    public var entry: RemoteHistoryEntry?
    public var id: String?
    public var at: Int64?

    public static func upsert(_ entry: RemoteHistoryEntry) -> Self { Self(op: "upsert", entry: entry) }
    public static func delete(_ id: UUID, at: Date) -> Self {
        Self(op: "delete", id: id.uuidString.lowercased(), at: at.cloudMillis)
    }
}

public struct HistoryPushResult: Decodable, Sendable {
    public let status: String
    public let id: String?
}

/// Snippet record as exchanged with `/v1/sync/snippets` (`server-wire.md` §1).
public struct RemoteSnippetEntry: Codable, Sendable, Equatable {
    public var id: String
    public var triggerCode: String
    public var content: String
    public var sortOrder: Int
    public var deviceId: String?
    public var createdAt: Int64
    public var updatedAt: Int64
    public var deletedAt: Int64?
    public var deleted: Bool?
    public var seq: Int64?

    public init(id: String, triggerCode: String, content: String, sortOrder: Int, deviceId: String? = nil,
                createdAt: Int64, updatedAt: Int64, deletedAt: Int64? = nil, deleted: Bool? = nil, seq: Int64? = nil) {
        self.id = id
        self.triggerCode = triggerCode
        self.content = content
        self.sortOrder = sortOrder
        self.deviceId = deviceId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.deleted = deleted
        self.seq = seq
    }

    private enum CodingKeys: String, CodingKey {
        case id, triggerCode, content, sortOrder, deviceId, createdAt, updatedAt, deletedAt, deleted, seq
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(triggerCode, forKey: .triggerCode)
        try c.encode(content, forKey: .content)
        try c.encode(sortOrder, forKey: .sortOrder)
        try c.encodeIfPresent(deviceId, forKey: .deviceId)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
    }
}

public struct SnippetOperation: Encodable, Sendable, Equatable {
    public var op: String
    public var entry: RemoteSnippetEntry?
    public var id: String?
    public var at: Int64?

    public static func upsert(_ entry: RemoteSnippetEntry) -> Self { Self(op: "upsert", entry: entry) }
    public static func delete(_ id: UUID, at: Date) -> Self {
        Self(op: "delete", id: id.uuidString.lowercased(), at: at.cloudMillis)
    }
}

public struct SnippetPushResult: Decodable, Sendable, Equatable {
    public let id: String
    public let status: String
    public let entry: RemoteSnippetEntry?
    public let error: String?
}
