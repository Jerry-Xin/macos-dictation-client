import Foundation

public enum GoogleDictationModel: String, Codable, CaseIterable, Sendable {
    case flash38 = "gemini-3.8-flash"
    case flash36 = "gemini-3.6-flash"
    case transcribe = "gemini-transcribe-1"

    public var modelID: String { rawValue }
    public var thinkingLevel: String? {
        switch self {
        case .flash38: "low"
        case .flash36: "minimal"
        case .transcribe: nil
        }
    }
    public var title: String {
        switch self {
        case .flash38: "Gemini 3.8 Flash"
        case .flash36: "Gemini 3.6 Flash"
        case .transcribe: "Gemini Transcribe 1 · SMART"
        }
    }
}

/// Ask, translation and rewriting independently select a low-reasoning Flash model.
public enum GoogleFlashModel: String, Codable, CaseIterable, Sendable {
    case flash38 = "gemini-3.8-flash"
    case flash36 = "gemini-3.6-flash"

    public var modelID: String { rawValue }
    public var title: String { self == .flash38 ? "Gemini 3.8 Flash · low" : "Gemini 3.6 Flash · low" }
}

/// Used by the retry sheet, live requests and history. Storage order is insertion order.
public struct SpeechRoute: Sendable {
    public let provider: ProviderID
    public let mode: DictationMode
    public let googleModel: GoogleDictationModel
    public let googleAskModel: GoogleFlashModel
    public let googleTranslationModel: GoogleFlashModel
    public let googleRewriteModel: GoogleFlashModel
    public let languageHint: String?

    public init(provider: ProviderID, mode: DictationMode, googleModel: GoogleDictationModel,
                googleAskModel: GoogleFlashModel = .flash38, googleTranslationModel: GoogleFlashModel = .flash38,
                googleRewriteModel: GoogleFlashModel = .flash38, languageHint: String? = nil) {
        self.provider = provider
        self.mode = mode
        self.googleModel = googleModel
        self.googleAskModel = googleAskModel
        self.googleTranslationModel = googleTranslationModel
        self.googleRewriteModel = googleRewriteModel
        self.languageHint = languageHint
    }

    public var usesGoogleTranscribe: Bool {
        provider == .google && (mode == .verbatim || (mode == .dictate && googleModel == .transcribe))
    }
    public var modelID: String {
        if provider == .openAI { return mode == .verbatim ? "gpt-transcribe" : "gpt-audio-1.5" }
        switch mode {
        case .ask: return googleAskModel.modelID
        case .translate: return googleTranslationModel.modelID
        case .rewrite: return googleRewriteModel.modelID
        case .dictate: return googleModel.modelID
        case .verbatim: return GoogleDictationModel.transcribe.modelID
        }
    }
    public var thinkingLevel: String? {
        guard provider == .google, !usesGoogleTranscribe else { return nil }
        return mode == .dictate ? googleModel.thinkingLevel : "low"
    }

    public func terms(_ source: [String]) -> [String] { selection(source).words }

    public func selection(_ source: [String]) -> (words: [String], reason: String?) {
        // A multipart transcription with model, file and 999 keywords was rejected.
        // Keep the complete form within 1,000 parts, including any language hint.
        let limit: Int
        if provider == .openAI && mode == .verbatim {
            limit = languageHint == nil ? 998 : 997
        } else {
            limit = usesGoogleTranscribe ? DictionaryVocabulary.transcribeLimit : DictionaryVocabulary.capacity
        }
        // Cap the escaped JSON reference in bytes, reserving room for instructions, audio and result.
        // One UTF-8 byte per token is a conservative bound, not a token estimator.
        let keywords = provider == .openAI && mode == .verbatim
        let budget = provider == .openAI && !keywords ? 80_000 : 800_000
        var seen = Set<String>(), chosen = [String]()
        var bytes = 0, reason: String?
        for word in source.reversed() {
            guard let term = DictionaryVocabulary.term(word),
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
