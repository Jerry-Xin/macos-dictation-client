import Foundation

public enum GoogleDictationModel: String, Codable, CaseIterable, Sendable {
    case hydrogen4 = "gemini-4-hydrogen"
    case flash38 = "gemini-3.8-flash"
    case flash36 = "gemini-3.6-flash"
    case transcribe = "gemini-transcribe-1"

    public var modelID: String { rawValue }
    public var thinkingLevel: String? {
        switch self {
        case .hydrogen4, .flash38: "low"
        case .flash36: "minimal"
        case .transcribe: nil
        }
    }
    public var title: String {
        switch self {
        case .hydrogen4: GoogleFlashModel.hydrogen4.title
        case .flash38: GoogleFlashModel.flash38.title
        case .flash36: GoogleFlashModel.flash36.title
        case .transcribe: "Gemini Transcribe 1 · SMART"
        }
    }
}

/// Translation, SMART polishing and dictionary learning can use the full list.
public enum GoogleFlashModel: String, Codable, CaseIterable, Sendable {
    case hydrogen4 = "gemini-4-hydrogen"
    case flash38 = "gemini-3.8-flash"
    case flash36 = "gemini-3.6-flash"
    case flash35Lite = "gemini-3.5-flash-lite"

    // Restrict spoken instructions until Lite is reliable on edits and questions.
    public static let instructionModels: [Self] = [.hydrogen4, .flash38, .flash36]

    public static func options(for mode: DictationMode) -> [Self] {
        switch mode {
        case .translate: allCases
        case .ask, .rewrite: instructionModels
        case .dictate: instructionModels
        case .verbatim: []
        }
    }

    public var modelID: String { rawValue }
    public var title: String {
        switch self {
        case .hydrogen4: "Gemini 4 Hydrogen"
        case .flash38: "Gemini 3.8 Flash"
        case .flash36: "Gemini 3.6 Flash"
        case .flash35Lite: "Gemini 3.5 Flash-Lite"
        }
    }
}

public enum QwenOmniModel: String, Codable, CaseIterable, Sendable {
    case omni38Flash = "qwen3.8-omni-flash"
    case omni35Plus = "qwen3.5-omni-plus"

    public var modelID: String { rawValue }
    public var title: String {
        switch self {
        case .omni38Flash: "Qwen3.8 Omni Flash"
        case .omni35Plus: "Qwen3.5 Omni Plus"
        }
    }
}

public enum QwenDictationModel: String, Codable, CaseIterable, Sendable {
    case omni38Flash = "qwen3.8-omni-flash"
    case omni35Plus = "qwen3.5-omni-plus"
    case asrPolish = "qwen-audio-3.1-asr-flash"

    public var modelID: String { rawValue }
    public var title: String {
        switch self {
        case .omni38Flash: QwenOmniModel.omni38Flash.title
        case .omni35Plus: QwenOmniModel.omni35Plus.title
        case .asrPolish: "Qwen Audio 3.1 ASR Flash + Qwen3.8 Flash"
        }
    }
}

/// Used by the retry sheet, live requests and history. Storage order is insertion order.
public struct SpeechRoute: Sendable {
    public let provider: ProviderID
    public let mode: DictationMode
    public let googleModel: GoogleDictationModel
    public let googleAskModel: GoogleFlashModel
    public let googleTranslationModel: GoogleFlashModel
    public let googleRewriteModel: GoogleFlashModel
    public let qwenModel: QwenDictationModel
    public let qwenAskModel: QwenOmniModel
    public let qwenTranslationModel: QwenOmniModel
    public let qwenRewriteModel: QwenOmniModel
    public let languageHint: String?
    public let overrides: ModelOverrides

    public init(provider: ProviderID, mode: DictationMode, googleModel: GoogleDictationModel,
                googleAskModel: GoogleFlashModel = .hydrogen4, googleTranslationModel: GoogleFlashModel = .hydrogen4,
                googleRewriteModel: GoogleFlashModel = .hydrogen4,
                qwenModel: QwenDictationModel = .omni38Flash, qwenAskModel: QwenOmniModel = .omni38Flash,
                qwenTranslationModel: QwenOmniModel = .omni38Flash, qwenRewriteModel: QwenOmniModel = .omni38Flash,
                languageHint: String? = nil, qwenEndpoint: QwenEndpoint? = nil,
                overrides: ModelOverrides = ModelOverrides()) {
        _ = qwenEndpoint
        self.overrides = overrides
        self.provider = provider
        self.mode = mode
        self.googleModel = googleModel
        self.googleAskModel = googleAskModel
        self.googleTranslationModel = googleTranslationModel
        self.googleRewriteModel = googleRewriteModel
        self.qwenModel = qwenModel
        self.qwenAskModel = qwenAskModel
        self.qwenTranslationModel = qwenTranslationModel
        self.qwenRewriteModel = qwenRewriteModel
        self.languageHint = languageHint
    }

    // Decided by what the effective model can do, so a custom model ID takes the matching branch.
    public var usesGoogleTranscribe: Bool {
        provider == .google && (mode == .verbatim || (mode == .dictate && ModelCatalog.isTranscriptionModel(modelID)))
    }
    public var usesQwenASRPolish: Bool {
        provider == .qwen && mode == .dictate && ModelCatalog.isTranscriptionModel(modelID)
    }
    public var hasCustomModel: Bool { overrides.model(provider, ModelSlot(mode)) != nil }
    public var modelID: String { overrides.model(provider, ModelSlot(mode)) ?? standardModelID }
    private var standardModelID: String {
        if provider == .qwen {
            switch mode {
            case .verbatim: return "qwen-audio-3.1-asr-flash"
            case .dictate: return qwenModel.modelID
            case .ask: return qwenAskModel.modelID
            case .translate: return qwenTranslationModel.modelID
            case .rewrite: return qwenRewriteModel.modelID
            }
        }
        if provider == .openAI { return ModelCatalog.defaultModel(.openAI, ModelSlot(mode)) }
        switch mode {
        case .ask: return googleAskModel.modelID
        case .translate: return googleTranslationModel.modelID
        case .rewrite: return googleRewriteModel.modelID
        case .dictate: return googleModel.modelID
        case .verbatim: return GoogleDictationModel.transcribe.modelID
        }
    }
    public var thinkingLevel: String? {
        if provider == .qwen {
            return (mode == .verbatim || usesQwenASRPolish) ? nil : "none"
        }
        guard provider == .google, !usesGoogleTranscribe else { return nil }
        guard mode == .dictate else { return "low" }
        return GoogleDictationModel(rawValue: modelID)?.thinkingLevel ?? "low"
    }

    public var displayName: String {
        if usesQwenASRPolish, !hasCustomModel || modelID == QwenDictationModel.asrPolish.modelID {
            return QwenDictationModel.asrPolish.title
        }
        switch modelID {
        case "qwen3.8-omni-flash": return QwenOmniModel.omni38Flash.title
        case "qwen3.5-omni-plus": return QwenOmniModel.omni35Plus.title
        case "qwen-audio-3.1-asr-flash": return "Qwen Audio 3.1 ASR Flash"
        default: return GoogleFlashModel(rawValue: modelID)?.title ?? modelID
        }
    }

    public static func isValidQwenHotword(_ term: String) -> Bool { validHotword(term) }

    private static func validHotword(_ term: String) -> Bool {
        if term.utf8.allSatisfy({ $0 < 128 }) { return term.split(separator: " ").count <= 7 }
        return term.unicodeScalars.count <= 15
    }

    public func terms(_ source: [String]) -> [String] { selection(source).words }

    public func selection(_ source: [String]) -> (words: [String], reason: String?) {
        // A multipart transcription with model, file and 999 keywords was rejected.
        // Keep the complete form within 1,000 parts, including any language hint.
        let limit: Int
        let hotwords = provider == .qwen && mode == .verbatim
        if provider == .openAI && mode == .verbatim {
            limit = languageHint == nil ? 998 : 997
        } else if hotwords {
            limit = DictionaryVocabulary.qwenHotwordLimit
        } else if usesGoogleTranscribe {
            limit = DictionaryVocabulary.transcribeLimit
        } else {
            limit = DictionaryVocabulary.capacity
        }
        // Cap the escaped JSON reference in bytes, reserving room for instructions, audio and result.
        // One UTF-8 byte per token is a conservative bound, not a token estimator.
        let keywords = provider == .openAI && mode == .verbatim
        let budget = (provider == .openAI && !keywords) ? 80_000 : 800_000
        var seen = Set<String>(), chosen = [String]()
        var bytes = 0, reason: String?
        for word in source.reversed() {
            guard let term = DictionaryVocabulary.term(word),
                  !hotwords || Self.validHotword(term),
                  !keywords || !term.contains(where: { "<>".contains($0) }) else {
                reason = reason ?? "format"
                continue
            }
            guard seen.insert(DictionaryVocabulary.matchKey(term)).inserted else {
                reason = reason ?? "dedup"
                continue
            }
            if chosen.count == limit { reason = "capacity"; break }
            bytes += term.utf8.reduce(3) { n, byte in
                switch byte {
                case 34, 92, 47: n + 2
                case 60, 62: n + 6
                default: n + 1
                }
            }
            if bytes > budget { reason = "budget"; break }
            chosen.append(term)
        }
        return (Array(chosen.reversed()), reason)
    }
}
