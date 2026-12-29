import Foundation

public enum ProviderID: String, CaseIterable, Codable, Identifiable, Sendable {
    case google
    case openAI = "openai"
    case qwen

    public var id: Self { self }

    public var title: String {
        switch self {
        case .google: "Google"
        case .openAI: "OpenAI"
        case .qwen: "Qwen"
        }
    }
}

public enum DictationMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case dictate, verbatim, translate, rewrite, ask

    public var id: Self { self }

    public var title: String {
        title(in: .chinese)
    }

    public func title(in language: InterfaceLanguage) -> String {
        switch self {
        case .dictate: language.text("智能听写", "Dictate")
        case .verbatim: language.text("逐字转写", "Verbatim")
        case .translate: language.text("翻译", "Translate")
        case .rewrite: language.text("改写选区", "Rewrite Selection")
        case .ask: language.text("语音提问", "Ask by Voice")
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
    /// Text before the cursor (raw, on this Mac only). `""` = the field is empty, `nil` = unreadable.
    public let precedingText: String?

    public init(
        id: UUID = UUID(), appName: String, bundleIdentifier: String?,
        isEditable: Bool, isProtected: Bool = false, selectedText: String? = nil, precedingText: String? = nil
    ) {
        self.precedingText = precedingText
        self.id = id
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.isEditable = isEditable
        self.isProtected = isProtected
        self.selectedText = selectedText
    }
}

/// A distinct trace per request. A failed second step still records the successful first step.
public final class RequestTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [String] = []
    private var raw: String?
    public func record(_ model: String, transcript: String? = nil) {
        lock.withLock {
            steps.append(model)
            raw = transcript
        }
    }
    public enum RewriteCheck: Sendable { case general, unverified, verified, repaired, anchorRejected, shapeRejected }
    private var check: RewriteCheck?
    public var rewriteCheck: RewriteCheck? { lock.withLock { check } }
    private var wordRange: Range<Int>?
    public var spellingRange: Range<Int>? { lock.withLock { wordRange } }
    func recordSpellingRange(_ range: Range<Int>) { lock.withLock { wordRange = range } }
    func recordRewrite(_ result: RewriteCheck) { lock.withLock { check = result; wordRange = nil } }
    public var models: [String] { lock.withLock { steps } }
    public var transcript: String? { lock.withLock { raw } }
}

public struct ProviderRequest: Sendable {
    public let trace = RequestTrace()
    public let qwenEndpoint: QwenEndpoint?
    public let qwenModel: QwenDictationModel
    public let qwenAskModel: QwenOmniModel
    public let qwenTranslationModel: QwenOmniModel
    public let qwenRewriteModel: QwenOmniModel
    public let googleModel: GoogleDictationModel
    public let googleAskModel: GoogleFlashModel
    public let googlePolishModel: GoogleFlashModel
    public let googleTranslationModel: GoogleFlashModel
    public let googleRewriteModel: GoogleFlashModel

    public func route(for provider: ProviderID) -> SpeechRoute {
        SpeechRoute(provider: provider, mode: mode, googleModel: googleModel, googleAskModel: googleAskModel,
                    googleTranslationModel: googleTranslationModel, googleRewriteModel: googleRewriteModel,
                    qwenModel: qwenModel, qwenAskModel: qwenAskModel,
                    qwenTranslationModel: qwenTranslationModel, qwenRewriteModel: qwenRewriteModel,
                    languageHint: languageHint, qwenEndpoint: qwenEndpoint, overrides: options.models)
    }

    public func terms(for provider: ProviderID) -> [String] { route(for: provider).terms(vocabulary) }
    public let audio: AudioRecording
    public let mode: DictationMode
    public let vocabulary: [String]
    public let targetLanguage: String
    public let selectedText: String?
    public let style: String?
    public let languageHint: String?
    public let writingVariant: String?
    /// The history entry this request belongs to (HeyType Cloud links usage to it). BYOK providers ignore it.
    public let entryID: UUID?
    /// Custom models, context and output choices.
    public let options: RequestOptions

    public init(
        audio: AudioRecording, mode: DictationMode, vocabulary: [String] = [],
        targetLanguage: String = "English", selectedText: String? = nil, style: String? = nil,
        languageHint: String? = nil, writingVariant: String? = nil,
        googleModel: GoogleDictationModel = .hydrogen4, googleAskModel: GoogleFlashModel = .hydrogen4,
        googleTranslationModel: GoogleFlashModel = .hydrogen4, googleRewriteModel: GoogleFlashModel = .hydrogen4,
        googlePolishModel: GoogleFlashModel = .hydrogen4,
        qwenModel: QwenDictationModel = .omni38Flash, qwenAskModel: QwenOmniModel = .omni38Flash,
        qwenTranslationModel: QwenOmniModel = .omni38Flash, qwenRewriteModel: QwenOmniModel = .omni38Flash,
        qwenEndpoint: QwenEndpoint? = nil,
        entryID: UUID? = nil, options: RequestOptions = RequestOptions()
    ) {
        self.options = options
        self.entryID = entryID
        self.qwenEndpoint = qwenEndpoint
        self.qwenModel = qwenModel
        self.qwenAskModel = qwenAskModel
        self.qwenTranslationModel = qwenTranslationModel
        self.qwenRewriteModel = qwenRewriteModel
        self.googleModel = googleModel
        self.googleAskModel = googleAskModel
        self.googlePolishModel = googlePolishModel
        self.googleTranslationModel = googleTranslationModel
        self.googleRewriteModel = googleRewriteModel
        self.audio = audio
        self.mode = mode
        self.vocabulary = vocabulary
        self.targetLanguage = targetLanguage
        self.selectedText = selectedText
        self.style = style
        self.languageHint = languageHint
        self.writingVariant = writingVariant
    }
}

public enum DeliveryResult: Equatable, Sendable {
    case inserted
    // The editor changed or accepted Paste, but an exact insertion is unconfirmed.
    case pasteRequested
    case previewRequired, unknown
}

@MainActor public protocol AudioRecorder: AnyObject {
    func start() throws
    func stop() throws -> AudioRecording
    func cancel()
    var processesOffMain: Bool { get }
    var isWhispering: Bool { get }
    var hasDetectedWhisper: Bool { get }
    var onStreamingChunk: (@Sendable (Data) -> Void)? { get set }
    func flushStreamingChunk() -> Data?
    func detachRecording() throws -> @Sendable () throws -> AudioRecording
}

public extension AudioRecorder {
    var processesOffMain: Bool { false }
    var isWhispering: Bool { false }
    var hasDetectedWhisper: Bool { false }
    var onStreamingChunk: (@Sendable (Data) -> Void)? {
        get { nil }
        set {}
    }
    func flushStreamingChunk() -> Data? { nil }
    func detachRecording() throws -> @Sendable () throws -> AudioRecording {
        let recording = try stop()
        return { recording }
    }
}

@MainActor public protocol TextTargeting: AnyObject {
    func capture(includeSelection: Bool) -> FocusAnchor?
    func deliver(_ text: String, to anchor: FocusAnchor, replaceSelection: Bool) async -> DeliveryResult
    func discard(_ anchor: FocusAnchor)
    func captureImplicitRewriteSelection() -> (anchor: FocusAnchor, text: String)?
    func deliverImplicitRewrite(_ text: String, to anchor: FocusAnchor) async -> DeliveryResult
}

public extension TextTargeting {
    func captureImplicitRewriteSelection() -> (anchor: FocusAnchor, text: String)? { nil }
    func deliverImplicitRewrite(_ text: String, to anchor: FocusAnchor) async -> DeliveryResult {
        await deliver(text, to: anchor, replaceSelection: true)
    }
}

@MainActor public protocol StreamingTextTargeting: TextTargeting {
    /// `false` = show the text in the capsule only.
    func beginStreaming(at anchor: FocusAnchor) -> Bool
    func updateStreaming(_ text: StreamingTranscript)
    func finishStreaming(_ final: String) async -> DeliveryResult
    func abortStreaming(removingText: Bool) async
    /// Retracts any undisturbed live draft and restores the pre-streaming target snapshot for seamless batch fallback.
    func retractStreamingForBatchFallback() async -> Bool
}

public extension StreamingTextTargeting {
    func retractStreamingForBatchFallback() async -> Bool {
        await abortStreaming(removingText: true)
        return false
    }
}

public protocol SpeechProvider: Sendable {
    var id: ProviderID { get }
    func process(_ request: ProviderRequest, apiKey: String) async throws -> String
}

public enum DictationError: Error, Equatable, LocalizedError, Sendable {
    case permissionDenied(String)
    case audioUnavailable, emptyAudio, noTranscript, recordingFailed
    case invalidCredential, quotaExceeded, rateLimited, providerUnavailable(status: Int)
    case invalidResponse, invalidRequest, unsupportedMode, networkUnavailable, requestTimedOut
    // HeyType Cloud (account) failures. Own API keys keep working in every one of these states.
    case signInRequired, accountDisabled, upgradeRequired
    case cloudQuotaExceeded(resetsAt: Date?)
    case cloudUnavailable(period: CloudPausePeriod, resumesAt: Date?)
    case consentRequired(kind: String)
    case offlineUnavailable(locale: String)
    case offlineUnsupportedMode
    case offlineModelNotInstalled

    public var errorDescription: String? { description(in: .chinese) }

    public func description(in language: InterfaceLanguage) -> String {
        switch self {
        case .permissionDenied(let permission):
            language.text("请在系统设置中允许访问\(permission)。", "Allow access to \(permission) in System Settings.")
        case .audioUnavailable:
            language.text("当前麦克风不可用。", "The selected microphone is unavailable.")
        case .emptyAudio:
            language.text("这段录音里没有检测到语音。", "No speech was detected in this recording.")
        case .noTranscript:
            language.text("这段录音没有生成文字。", "This recording did not produce any text.")
        case .recordingFailed:
            language.text("录音失败。", "Recording failed.")
        case .invalidCredential:
            language.text("API Key 无效，或当前项目没有模型权限。", "Check the API key and the project’s model access.")
        case .quotaExceeded:
            language.text("当前项目额度不足或达到消费上限。", "The project has run out of quota or reached its spending limit.")
        case .rateLimited:
            language.text("请求过于频繁，请稍后再试。", "Too many requests. Try again in a moment.")
        case .providerUnavailable(let status):
            language.text("模型请求失败（HTTP \(status)）。", "The provider request failed (HTTP \(status)).")
        case .invalidResponse:
            language.text("模型未返回可用文字。", "The model returned no usable text.")
        case .invalidRequest:
            language.text("请求参数有误，或音频超出模型限制。", "The request was invalid or the audio exceeded a model limit.")
        case .unsupportedMode:
            language.text("当前模型不支持此模式。", "The current model does not support this mode.")
        case .requestTimedOut:
            language.text("请求超时，请检查网络后重试。", "The request timed out. Check your connection and retry.")
        case .networkUnavailable:
            language.text("无法连接 API。录音已保留，可重试。", "Could not reach the API. You can retry with this recording.")
        case .signInRequired:
            language.text("登录已失效，请重新登录 HeyType。", "Your HeyType sign-in has expired. Sign in again.")
        case .accountDisabled:
            language.text("你的 HeyType 账号已停用，如有疑问请联系管理员。自己的 API Key 仍可使用。",
                          "Your HeyType account has been disabled. Contact the administrator. Your own API keys still work.")
        case .upgradeRequired:
            language.text("请升级 HeyType 后再使用 HeyType 云端。", "Update HeyType to keep using HeyType Cloud.")
        case .cloudQuotaExceeded(let resetsAt):
            resetsAt.map { language.text("本周 HeyType 云端额度已用完，将于 \(CloudDate.text($0, language)) 重置。",
                                         "This week's HeyType Cloud quota is used up. It resets on \(CloudDate.text($0, language)).") }
                ?? language.text("本周 HeyType 云端额度已用完。", "This week's HeyType Cloud quota is used up.")
        case .cloudUnavailable(let period, let resumesAt):
            CloudDate.pause(period, resumesAt, language)
        case .consentRequired:
            language.text("请先阅读并同意 HeyType 的说明后再试。", "Review and accept the HeyType notice, then try again.")
        case .offlineUnavailable(let locale):
            language.text("此设备尚未准备好「\(locale)」离线语音包，请在系统设置中下载该语言的听写资源或联网使用。",
                          "The offline speech model for \(locale) is not ready on this device. Download it in Settings or connect to the internet.")
        case .offlineUnsupportedMode:
            language.text("本机离线模式当前支持智能听写与逐字转写；该模式请联网后使用。",
                          "Offline mode supports Dictate and Verbatim on this system. Connect to the internet for this mode.")
        case .offlineModelNotInstalled:
            language.text("尚未下载 Zipformer 中英离线语音包，请先在「设置 → 模型服务」中下载，或改用 Apple 系统原生离线。",
                          "The Zipformer bilingual offline speech pack is not downloaded yet. Download it in Settings → Model Service, or switch to Apple On-Device Speech.")
        }
    }
}

public enum SessionPhase: Equatable, Sendable {
    case idle, recording, processing, preview, delivering, failed
}

public struct SessionSnapshot: Equatable, Sendable {
    public var phase: SessionPhase
    public var message: String
    public var result: String?
    public var needsResultRecovery = false
    public var sourceText: String?
    public var canRetry: Bool
    public var canReplace: Bool
    public var needsAccessibility: Bool
    public var isOffline = false
    public var isPureOfflineLocked = false
    public var isWhispering = false
    /// Live caption shown in the expanded HUD capsule when target field cannot be written directly (e.g. Ask question, terminal, or non-editable target).
    public var streamingCaption: String?

    public init(
        phase: SessionPhase = .idle, message: String = "就绪", result: String? = nil,
        sourceText: String? = nil, canRetry: Bool = false, canReplace: Bool = false,
        needsAccessibility: Bool = false, isOffline: Bool = false,
        isPureOfflineLocked: Bool = false, isWhispering: Bool = false,
        streamingCaption: String? = nil
    ) {
        self.phase = phase
        self.message = message
        self.result = result
        self.sourceText = sourceText
        self.canRetry = canRetry
        self.canReplace = canReplace
        self.needsAccessibility = needsAccessibility
        self.isOffline = isOffline
        self.isPureOfflineLocked = isPureOfflineLocked
        self.isWhispering = isWhispering
        self.streamingCaption = streamingCaption
    }
}
