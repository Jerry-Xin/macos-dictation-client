import Foundation

public enum ProviderID: String, CaseIterable, Codable, Identifiable, Sendable {
    case google
    case openAI = "openai"

    public var id: Self { self }

    public var title: String {
        switch self {
        case .google: "Google"
        case .openAI: "OpenAI"
        }
    }
}

public enum DictationMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case dictate, verbatim, translate, rewrite, ask

    public var id: Self { self }

    public var title: String {
        switch self {
        case .dictate: "智能听写"
        case .verbatim: "逐字转写"
        case .translate: "翻译"
        case .rewrite: "改写选区"
        case .ask: "语音提问"
        }
    }
}

public struct AudioRecording: Sendable {
    public let wav: Data
    public let duration: TimeInterval
    public let hasSpeech: Bool

    public init(wav: Data, duration: TimeInterval, hasSpeech: Bool) {
        self.wav = wav
        self.duration = duration
        self.hasSpeech = hasSpeech
    }
}

public struct FocusAnchor: Sendable {
    public let id: UUID
    public let appName: String
    public let bundleIdentifier: String?
    public let isEditable: Bool
    public let isProtected: Bool
    public let selectedText: String?

    public init(
        id: UUID = UUID(), appName: String, bundleIdentifier: String?,
        isEditable: Bool, isProtected: Bool = false, selectedText: String? = nil
    ) {
        self.id = id
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.isEditable = isEditable
        self.isProtected = isProtected
        self.selectedText = selectedText
    }
}

public struct ProviderRequest: Sendable {
    public let audio: AudioRecording
    public let mode: DictationMode
    public let vocabulary: [String]
    public let targetLanguage: String
    public let selectedText: String?
    public let style: String?

    public init(
        audio: AudioRecording, mode: DictationMode, vocabulary: [String] = [],
        targetLanguage: String = "English", selectedText: String? = nil, style: String? = nil
    ) {
        self.audio = audio
        self.mode = mode
        self.vocabulary = vocabulary
        self.targetLanguage = targetLanguage
        self.selectedText = selectedText
        self.style = style
    }
}

public enum DeliveryResult: Equatable, Sendable {
    case inserted, previewRequired, unknown
}

@MainActor public protocol AudioRecorder: AnyObject {
    func start() throws
    func stop() throws -> AudioRecording
    func cancel()
}

@MainActor public protocol TextTargeting: AnyObject {
    func capture(includeSelection: Bool) -> FocusAnchor?
    func deliver(_ text: String, to anchor: FocusAnchor, replaceSelection: Bool) async -> DeliveryResult
    func discard(_ anchor: FocusAnchor)
}

public protocol SpeechProvider: Sendable {
    var id: ProviderID { get }
    func process(_ request: ProviderRequest, apiKey: String) async throws -> String
}

public enum DictationError: Error, Equatable, LocalizedError, Sendable {
    case permissionDenied(String)
    case audioUnavailable, emptyAudio, recordingFailed
    case invalidCredential, quotaExceeded, rateLimited, providerUnavailable(status: Int)
    case invalidResponse, invalidRequest, unsupportedMode, networkUnavailable

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let permission): "请在系统设置中允许访问\(permission)。"
        case .audioUnavailable: "当前麦克风不可用。"
        case .emptyAudio: "这段录音里没有检测到语音。"
        case .recordingFailed: "录音失败。"
        case .invalidCredential: "API Key 无效，或当前项目没有模型权限。"
        case .quotaExceeded: "当前项目额度不足或达到消费上限。"
        case .rateLimited: "请求过于频繁，请稍后再试。"
        case .providerUnavailable(let status): "模型请求失败（HTTP \(status)）。"
        case .invalidResponse: "模型未返回可用文字。"
        case .invalidRequest: "请求参数有误，或音频超出模型限制。"
        case .unsupportedMode: "当前模型不支持此模式。"
        case .networkUnavailable: "无法连接 API。录音已保留，可重试。"
        }
    }
}

public struct DictationSettings: Codable, Equatable, Sendable {
    public var provider: ProviderID = .google
    public var mode: DictationMode = .dictate
    public var targetLanguage: String = "English"
    public var vocabulary: [String] = []
    public var style: String = ""
    public var autoPaste = true
    public var useSelectionForAsk = false

    public init() {}
}

public enum SessionPhase: Equatable, Sendable {
    case idle, recording, processing, preview, delivering, failed
}

public struct SessionSnapshot: Equatable, Sendable {
    public var phase: SessionPhase
    public var message: String
    public var result: String?
    public var sourceText: String?
    public var canRetry: Bool
    public var canReplace: Bool

    public init(
        phase: SessionPhase = .idle, message: String = "就绪", result: String? = nil,
        sourceText: String? = nil, canRetry: Bool = false, canReplace: Bool = false
    ) {
        self.phase = phase
        self.message = message
        self.result = result
        self.sourceText = sourceText
        self.canRetry = canRetry
        self.canReplace = canReplace
    }
}
