import Foundation

// Keep this file byte-identical in the Mac and iOS repositories (scripts/check-shared.sh).

/// One configurable step of a BYOK provider. `stream` uses realtime WebSocket models; every other
/// slot uses request/response models. The two kinds of model are not interchangeable.
public enum ModelSlot: String, CaseIterable, Codable, Sendable {
    case stream, polish, text, dictate, verbatim, translate, ask, rewrite, learn

    public init(_ mode: DictationMode) {
        switch mode {
        case .dictate: self = .dictate
        case .verbatim: self = .verbatim
        case .translate: self = .translate
        case .ask: self = .ask
        case .rewrite: self = .rewrite
        }
    }

    /// `"qwen.stream"`: the key used by `DictationSettings.modelOverrides` and `modelFamilies`.
    public func key(_ provider: ProviderID) -> String { "\(provider.rawValue).\(rawValue)" }
}

/// The wire protocol of a realtime model. A model ID alone does not say which endpoint to connect to.
public enum ModelFamily: String, CaseIterable, Codable, Sendable {
    case dashscopeASR = "dashscope-asr"
    case qwenRealtime = "qwen-realtime"
    case geminiTranscribeLive = "gemini-transcribe-live"
    case geminiLive = "gemini-live"
    case openAITranscription = "openai-transcription"
    case openAIRealtime = "openai-realtime"

    public var provider: ProviderID {
        switch self {
        case .dashscopeASR, .qwenRealtime: .qwen
        case .geminiTranscribeLive, .geminiLive: .google
        case .openAITranscription, .openAIRealtime: .openAI
        }
    }

    public static func options(for provider: ProviderID) -> [ModelFamily] {
        allCases.filter { $0.provider == provider }
    }

    /// Transcription-only protocols need a second (text) step for translation, questions and polishing.
    public var transcribesOnly: Bool {
        switch self {
        case .dashscopeASR, .geminiTranscribeLive, .openAITranscription: true
        case .qwenRealtime, .geminiLive, .openAIRealtime: false
        }
    }

    /// Best guess from the model ID; `nil` when the user has to choose.
    public static func infer(_ modelID: String, provider: ProviderID) -> ModelFamily? {
        let id = modelID.lowercased()
        switch provider {
        case .qwen:
            if id.hasPrefix("fun-asr") || id.hasPrefix("paraformer") { return .dashscopeASR }
            if id.contains("asr"), id.hasSuffix("-streaming") || id.hasSuffix("-message") { return .dashscopeASR }
            return id.contains("realtime") ? .qwenRealtime : nil
        case .google:
            guard id.contains("live") else { return nil }
            return id.contains("transcribe") ? .geminiTranscribeLive : .geminiLive
        case .openAI:
            if id.contains("transcribe"), id.contains("live") || id.contains("realtime") { return .openAITranscription }
            return id.contains("realtime") ? .openAIRealtime : nil
        }
    }
}

/// The user's BYOK model choices, passed to providers with each request.
/// Lookup order everywhere: valid override, then the existing enum setting, then the default.
public struct ModelOverrides: Equatable, Sendable {
    public var models: [String: String]
    public var families: [String: String]
    public var baseURLs: [String: String]

    public init(models: [String: String] = [:], families: [String: String] = [:], baseURLs: [String: String] = [:]) {
        self.models = models
        self.families = families
        self.baseURLs = baseURLs
    }

    /// The override for a slot. Malformed IDs and IDs of the wrong kind count as "not set".
    public func model(_ provider: ProviderID, _ slot: ModelSlot) -> String? {
        guard let raw = models[slot.key(provider)], let id = ModelCatalog.cleanID(raw) else { return nil }
        if slot == .stream { return family(provider, for: id) == nil ? nil : id }
        return ModelCatalog.isStreamingOnly(id) ? nil : id
    }

    public func streamModel(_ provider: ProviderID) -> String {
        model(provider, .stream) ?? ModelCatalog.defaultModel(provider, .stream)
    }

    public func streamFamily(_ provider: ProviderID) -> ModelFamily {
        let id = streamModel(provider)
        return family(provider, for: id) ?? ModelFamily.options(for: provider)[0]
    }

    private func family(_ provider: ProviderID, for id: String) -> ModelFamily? {
        // A saved family belongs to the custom ID it was chosen for, never to a preset.
        if !ModelCatalog.presets(provider, .stream).contains(id),
           let saved = families[ModelSlot.stream.key(provider)].flatMap(ModelFamily.init(rawValue:)),
           saved.provider == provider { return saved }
        return ModelFamily.infer(id, provider: provider)
    }

    /// HTTPS address of a provider call, e.g. `endpoint(.openAI, "/v1/chat/completions")`.
    /// Qwen always uses its workspace address (`QwenEndpoint`).
    public func endpoint(_ provider: ProviderID, _ path: String) -> URL? {
        guard let base = baseURL(provider) else { return nil }
        return URL(string: base + path)
    }

    /// The same address for WebSocket connections.
    public func socketEndpoint(_ provider: ProviderID, _ path: String) -> URL? {
        guard let base = baseURL(provider) else { return nil }
        return URL(string: "wss" + base.dropFirst("https".count) + path)
    }

    private func baseURL(_ provider: ProviderID) -> String? {
        let standard = ServiceBaseURL.standard(provider)
        guard let raw = baseURLs[provider.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return standard }
        // A saved but unusable address must fail, never silently send the key to the default host.
        return ServiceBaseURL.normalize(raw, provider: provider)
    }
}

public enum ServiceBaseURL {
    public static func standard(_ provider: ProviderID) -> String? {
        switch provider {
        case .google: "https://generativelanguage.googleapis.com"
        case .openAI: "https://api.openai.com"
        case .qwen: nil
        }
    }

    /// Accepts `https` origins with an optional path, and drops a pasted API version suffix.
    public static func normalize(_ input: String, provider: ProviderID) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 512, let url = URLComponents(string: text), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        var path = url.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        for version in provider == .google ? ["/v1beta"] : ["/v1"] where path.hasSuffix(version) {
            path.removeLast(version.count)
        }
        let port = url.port.map { ":\($0)" } ?? ""
        return "https://" + host.lowercased() + port + path
    }
}

public enum ModelCatalog {
    /// Preset IDs for a picker; the first one is the default.
    public static func presets(_ provider: ProviderID, _ slot: ModelSlot) -> [String] {
        switch (provider, slot) {
        case (.qwen, .stream):
            ["qwen-audio-3.1-asr-flash-streaming", "qwen-audio-3.1-asr-flash-message", "qwen3-asr-flash-realtime",
             "qwen3.8-omni-flash-realtime", "fun-asr-realtime", "paraformer-realtime-v2"]
        case (.qwen, .polish), (.qwen, .text): ["qwen3.8-flash", "qwen3.5-plus"]
        case (.qwen, .learn): ["qwen3.8-flash"]
        case (.qwen, .dictate): QwenDictationModel.allCases.map(\.modelID)
        case (.qwen, .verbatim): ["qwen-audio-3.1-asr-flash"]
        case (.qwen, .translate), (.qwen, .ask), (.qwen, .rewrite): QwenOmniModel.allCases.map(\.modelID)
        case (.google, .stream):
            ["gemini-transcribe-live-1", "gemini-3.5-transcribe-live", "gemini-4-live", "gemini-4-live-translate"]
        case (.google, .dictate): GoogleDictationModel.allCases.map(\.modelID)
        case (.google, .verbatim): [GoogleDictationModel.transcribe.modelID]
        case (.google, .ask), (.google, .rewrite): GoogleFlashModel.instructionModels.map(\.modelID)
        case (.google, .polish), (.google, .text), (.google, .translate), (.google, .learn):
            GoogleFlashModel.allCases.map(\.modelID)
        case (.openAI, .stream): ["gpt-live-transcribe", "gpt-realtime-2.1", "gpt-realtime-1.5"]
        case (.openAI, .polish), (.openAI, .text), (.openAI, .learn): ["gpt-6-luna"]
        case (.openAI, .verbatim): ["gpt-transcribe"]
        case (.openAI, .dictate), (.openAI, .translate), (.openAI, .ask), (.openAI, .rewrite): ["gpt-audio-1.5"]
        }
    }

    public static func defaultModel(_ provider: ProviderID, _ slot: ModelSlot) -> String { presets(provider, slot)[0] }

    public static func cleanID(_ raw: String) -> String? {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._:/@-]{0,127}\z"#, options: .regularExpression) == nil ? nil : id
    }

    /// Realtime models have a different endpoint and must never be sent to a batch slot.
    public static func isStreamingOnly(_ modelID: String) -> Bool {
        modelID.lowercased().range(of: #"(?:^|-)(?:live|realtime|streaming)(?:-|$)|-asr-flash-message$"#,
                                   options: .regularExpression) != nil
    }

    /// Whether a typed model ID may be saved in a slot. A custom realtime ID also needs a protocol family.
    public static func accepts(_ raw: String, provider: ProviderID, slot: ModelSlot, family: ModelFamily? = nil) -> Bool {
        guard let id = cleanID(raw) else { return false }
        guard slot == .stream else { return !isStreamingOnly(id) }
        let batch = ModelSlot.allCases.filter { $0 != .stream }.flatMap { presets(provider, $0) }
        return !batch.contains(id) && (family?.provider == provider || ModelFamily.infer(id, provider: provider) != nil)
    }

    /// Dedicated transcription models take no prompt; everything else is a general model.
    public static func isTranscriptionModel(_ modelID: String) -> Bool {
        let id = modelID.lowercased()
        return id.contains("transcribe") || id.contains("-asr") || id.hasPrefix("fun-asr") || id.hasPrefix("paraformer")
    }
}
