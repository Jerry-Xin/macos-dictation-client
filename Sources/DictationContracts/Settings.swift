import Foundation

public enum InterfaceLanguage: String, CaseIterable, Codable, Sendable {
    case system, chinese, english

    public var usesChinese: Bool {
        switch self {
        case .chinese: true
        case .english: false
        case .system: Locale.preferredLanguages.first?.hasPrefix("zh") == true
        }
    }

    public func text(_ chinese: String, _ english: String) -> String {
        usesChinese ? chinese : english
    }
}

public enum AppAppearance: String, CaseIterable, Codable, Sendable {
    case system, light, dark
}

public enum ShortcutModifier {
    public static let control: UInt8 = 1
    public static let option: UInt8 = 2
    public static let shift: UInt8 = 4
    public static let command: UInt8 = 8
    public static let function: UInt8 = 16
}

public struct ShortcutBinding: Codable, Equatable, Hashable, Sendable {
    public let keyCode: UInt16
    public let modifiers: UInt8
    public let label: String

    public init(keyCode: UInt16, modifiers: UInt8, label: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.label = label
    }

    public func matches(_ other: Self) -> Bool {
        keyCode == other.keyCode && modifiers == other.modifiers
    }
}

/// How the shortcut starts and stops a recording (Mac; iOS ignores it).
public enum ShortcutTriggerGesture: String, CaseIterable, Codable, Sendable {
    case tapToToggle, holdToTalk, hybrid
}

public struct MicrophoneDevice: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct DictationSettings: Codable, Equatable, Sendable {
    public static let defaultShortcuts: [DictationMode: [ShortcutBinding]] = [
        .dictate: [.init(keyCode: 63, modifiers: ShortcutModifier.function, label: "Fn")],
        .translate: [.init(keyCode: 56, modifiers: ShortcutModifier.function | ShortcutModifier.shift, label: "Fn + Left Shift")],
        .ask: [.init(keyCode: 49, modifiers: ShortcutModifier.function, label: "Fn + Space")],
        .rewrite: [.init(keyCode: 15, modifiers: ShortcutModifier.function, label: "Fn + R")],
        .verbatim: [.init(keyCode: 9, modifiers: ShortcutModifier.function, label: "Fn + V")],
    ]

    private static let previousDefaultShortcuts: [DictationMode: [ShortcutBinding]] = [
        .dictate: [.init(keyCode: 49, modifiers: 3, label: "⌃⌥Space")],
        .translate: [.init(keyCode: 17, modifiers: 3, label: "⌃⌥T")],
        .ask: [.init(keyCode: 12, modifiers: 3, label: "⌃⌥Q")],
        .rewrite: [.init(keyCode: 15, modifiers: 3, label: "⌃⌥R")],
    ]

    public var provider: ProviderID = .google {
        didSet { syncCorrectionProvider() }
    }
    public var qwenBaseURL = ""
    public var qwenEndpoint: QwenEndpoint? { QwenEndpoint(qwenBaseURL) }
    public var qwenModel: QwenDictationModel = .omni38Flash
    public var qwenAskModel: QwenOmniModel = .omni38Flash
    public var qwenTranslationModel: QwenOmniModel = .omni38Flash
    public var qwenRewriteModel: QwenOmniModel = .omni38Flash

    /// Use the same provider and encrypted API key for both stages.
    public var followsProvider: Bool {
        get { correction.engine != .local }
        set { correction.engine = newValue ? providerEngine : .local }
    }

    private var providerEngine: CorrectionEngine {
        switch provider {
        case .google: .google
        case .openAI: .openAI
        case .qwen: .qwen
        }
    }

    private mutating func syncCorrectionProvider() {
        if followsProvider { correction.engine = providerEngine }
    }
    public var googlePolishModel: GoogleFlashModel = .hydrogen4
    public var googleTranslationModel: GoogleFlashModel = .hydrogen4
    public var googleRewriteModel: GoogleFlashModel = .hydrogen4
    public var googleAskModel: GoogleFlashModel = .hydrogen4
    public var googleModel: GoogleDictationModel = .hydrogen4
    private var googleDefaultsRevision = 2
    public var mode: DictationMode = .dictate
    public var targetLanguage: String = "English"
    public var translationTargets: [String] = ["English"]
    public var observationSeconds = 60
    public var saveFinalText = true
    public var termSources: [String: String] = [:]
    public var termTimestamps: [String: TermTimestamps] = [:]
    public var vocabulary: [String] = []
    public var correction = CorrectionSettings()
    public var learnDictionaryCorrections = true
    public var style: String = ""
    public var autoPaste = true
    public var useSelectionForAsk = false
    public var shortcuts = Self.defaultShortcuts
    private var shortcutDefaultsRevision = 2
    public var interfaceLanguage: InterfaceLanguage = .chinese
    public var languageHint: String?
    public var writingVariant: String?
    public var microphoneID: String?
    public var interactionSounds = true
    public var appearance: AppAppearance = .system
    public var showInDock = false
    public var historyRetention: HistoryRetention = .days30
    /// Device-level model service choice. Older versions ignore these keys and stay on their own key.
    public var serviceRoute: ServiceRoute = .byok
    public var routeChosenByUser = false
    /// Automatically fall back to on-device speech recognition when the network is unreachable.
    public var offlineFallback = true
    /// Which local speech recognition engine (`apple` vs `zipformer`) handles offline requests.
    public var offlineEngine: OfflineEngine = .apple
    /// BYOK model choices. Keys are `"<provider>.<slot>"` (`ModelSlot.key`). The enum fields above keep their
    /// meaning and stay the fallback, so older and newer versions can read each other's settings.
    public var modelOverrides: [String: String] = [:]
    /// Protocol family of custom realtime models (`ModelFamily.rawValue`), with the same keys.
    public var modelFamilies: [String: String] = [:]
    /// `"openai"` / `"google"`. Qwen keeps using `qwenBaseURL`.
    public var baseURLs: [String: String] = [:]
    public var realtimeStreamingEnabled = true
    public var realtimePolishEnabled = true
    /// Sends the redacted text before the cursor with a request. Off until the new privacy notice is published.
    public var contextAwareDictation = false
    /// Alias matching CONTRACT.md §7 ("参考输入框前文", default false).
    public var referencePrecedingText: Bool {
        get { contextAwareDictation }
        set { contextAwareDictation = newValue }
    }
    /// A network lock on top of the offline route. `serviceRoute` is kept and applies again when it is off.
    public var pureOfflineMode = false
    public var triggerGesture: ShortcutTriggerGesture = .tapToToggle
    public var duckMediaOnRecord = false
    public var dialectOutput: DialectOutput = .mandarin
    /// Applies to dictation. Only presets with `organizesDictation` are valid.
    public var dictationPreset: TextPreset?
    public var textPreset: TextPreset? {
        get { dictationPreset }
        set { dictationPreset = newValue?.organizesDictation == true ? newValue : nil }
    }
    /// End-to-end encrypted clipboard between the user's devices.
    public var clipboardRelayEnabled = false
    public var clipboardRelayImages = false
    public var snippetsSyncEnabled = false
    /// Opens the text command bar (Mac). `nil` = the default, Fn + /.
    public var commandBarShortcut: ShortcutBinding?

    public var models: ModelOverrides {
        ModelOverrides(models: modelOverrides, families: modelFamilies, baseURLs: baseURLs)
    }

    /// The model a BYOK slot uses: override, then the existing setting, then the default.
    public func modelID(_ provider: ProviderID, _ slot: ModelSlot) -> String {
        if slot == .stream { return models.streamModel(provider) }
        if let custom = models.model(provider, slot) { return custom }
        switch (provider, slot) {
        case (.google, .dictate): return googleModel.modelID
        case (.google, .polish), (.google, .text): return googlePolishModel.modelID
        case (.google, .translate): return googleTranslationModel.modelID
        case (.google, .ask): return googleAskModel.modelID
        case (.google, .rewrite): return googleRewriteModel.modelID
        case (.qwen, .dictate): return qwenModel.modelID
        case (.qwen, .translate): return qwenTranslationModel.modelID
        case (.qwen, .ask): return qwenAskModel.modelID
        case (.qwen, .rewrite): return qwenRewriteModel.modelID
        default: return ModelCatalog.defaultModel(provider, slot)
        }
    }

    /// The route requests run with right now.
    public var activeRoute: ServiceRoute { pureOfflineMode ? .offline : serviceRoute }

    /// A copy to run one session with. Never save it: it replaces the user's route and learning engine
    /// while the offline lock is on.
    public func resolvedForSession() -> Self {
        guard pureOfflineMode else { return self }
        var copy = self
        copy.serviceRoute = .offline
        copy.correction.engine = .local
        return copy
    }

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case observationSeconds, saveFinalText, termSources, termTimestamps
        case googleTranslationModel, googleRewriteModel, googlePolishModel, googleDefaultsRevision
        case qwenBaseURL, qwenModel, qwenAskModel, qwenTranslationModel, qwenRewriteModel
        case provider, googleModel, googleAskModel, mode, targetLanguage, translationTargets, vocabulary, style, autoPaste, useSelectionForAsk
        case correction, learnDictionaryCorrections, shortcuts, shortcutDefaultsRevision, interfaceLanguage, languageHint, writingVariant, microphoneID, interactionSounds, appearance, showInDock, historyRetention
        case serviceRoute, routeChosenByUser, offlineFallback, offlineEngine
        case modelOverrides, modelFamilies, baseURLs, realtimeStreamingEnabled, realtimePolishEnabled
        case contextAwareDictation, pureOfflineMode, triggerGesture, duckMediaOnRecord
        case dialectOutput, dictationPreset, clipboardRelayEnabled, clipboardRelayImages, snippetsSyncEnabled, commandBarShortcut
    }

    private enum ExtraDecodingKeys: String, CodingKey {
        case referencePrecedingText, textPreset
    }

    public init(from decoder: any Decoder) throws {
        self.init()
        let data = try decoder.container(keyedBy: CodingKeys.self)
        let extra = try? decoder.container(keyedBy: ExtraDecodingKeys.self)
        provider = try data.decodeIfPresent(ProviderID.self, forKey: .provider) ?? provider
        qwenBaseURL = try data.decodeIfPresent(String.self, forKey: .qwenBaseURL) ?? ""
        qwenModel = (try? data.decodeIfPresent(QwenDictationModel.self, forKey: .qwenModel)) ?? .omni38Flash
        qwenAskModel = (try? data.decodeIfPresent(QwenOmniModel.self, forKey: .qwenAskModel)) ?? .omni38Flash
        qwenTranslationModel = (try? data.decodeIfPresent(QwenOmniModel.self, forKey: .qwenTranslationModel)) ?? .omni38Flash
        qwenRewriteModel = (try? data.decodeIfPresent(QwenOmniModel.self, forKey: .qwenRewriteModel)) ?? .omni38Flash
        let googleRevision = try data.decodeIfPresent(Int.self, forKey: .googleDefaultsRevision) ?? 1
        googlePolishModel = (try? data.decode(GoogleFlashModel.self, forKey: .googlePolishModel)) ?? .hydrogen4
        googleTranslationModel = (try? data.decode(GoogleFlashModel.self, forKey: .googleTranslationModel)) ?? .hydrogen4
        googleRewriteModel = (try? data.decode(GoogleFlashModel.self, forKey: .googleRewriteModel)) ?? .hydrogen4
        googleAskModel = (try? data.decode(GoogleFlashModel.self, forKey: .googleAskModel)) ?? .hydrogen4
        googleModel = (try? data.decode(GoogleDictationModel.self, forKey: .googleModel)) ?? .hydrogen4
        if googleRevision < 2 {
            if googlePolishModel == .flash38 { googlePolishModel = .hydrogen4 }
            if googleTranslationModel == .flash38 { googleTranslationModel = .hydrogen4 }
            if googleRewriteModel == .flash38 { googleRewriteModel = .hydrogen4 }
            if googleAskModel == .flash38 { googleAskModel = .hydrogen4 }
            if googleModel == .flash38 { googleModel = .hydrogen4 }
        }
        if !GoogleFlashModel.options(for: .ask).contains(googleAskModel) { googleAskModel = .hydrogen4 }
        if !GoogleFlashModel.options(for: .rewrite).contains(googleRewriteModel) { googleRewriteModel = .hydrogen4 }
        mode = try data.decodeIfPresent(DictationMode.self, forKey: .mode) ?? mode
        let savedTarget = try data.decodeIfPresent(String.self, forKey: .targetLanguage)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let savedTarget, !savedTarget.isEmpty { targetLanguage = savedTarget }
        let targets = try data.decodeIfPresent([String].self, forKey: .translationTargets) ?? [targetLanguage]
        translationTargets = []
        for target in targets where !target.isEmpty && !translationTargets.contains(target) {
            if translationTargets.count == 3 { break }
            translationTargets.append(target)
        }
        if !translationTargets.contains(targetLanguage) {
            translationTargets.insert(targetLanguage, at: 0)
            translationTargets = Array(translationTargets.prefix(3))
        }
        vocabulary = try data.decodeIfPresent([String].self, forKey: .vocabulary) ?? vocabulary
        termSources = try data.decodeIfPresent([String: String].self, forKey: .termSources) ?? [:]
        let savedTerms = Set(vocabulary)
        termSources = termSources.filter { savedTerms.contains($0.key) && ["auto", "manual"].contains($0.value) }
        // Older settings have no reliable term dates. Keep them unknown.
        let dates = try? data.decode([String: TermTimestamps].self, forKey: .termTimestamps)
        termTimestamps = (dates ?? [:]).filter { savedTerms.contains($0.key) }
        observationSeconds = try data.decodeIfPresent(Int.self, forKey: .observationSeconds) == 45 ? 45 : 60
        saveFinalText = try data.decodeIfPresent(Bool.self, forKey: .saveFinalText) ?? saveFinalText
        correction = (try? data.decode(CorrectionSettings.self, forKey: .correction)) ?? correction
        syncCorrectionProvider()
        learnDictionaryCorrections = try data.decodeIfPresent(Bool.self, forKey: .learnDictionaryCorrections) ?? learnDictionaryCorrections
        style = try data.decodeIfPresent(String.self, forKey: .style) ?? style
        autoPaste = try data.decodeIfPresent(Bool.self, forKey: .autoPaste) ?? autoPaste
        useSelectionForAsk = try data.decodeIfPresent(Bool.self, forKey: .useSelectionForAsk) ?? useSelectionForAsk
        if let savedShortcuts = try data.decodeIfPresent([DictationMode: [ShortcutBinding]].self, forKey: .shortcuts) {
            shortcuts = savedShortcuts
            let revision = try data.decodeIfPresent(Int.self, forKey: .shortcutDefaultsRevision) ?? 1
            if revision < shortcutDefaultsRevision { migratePreviousShortcutDefaults() }
        }
        interfaceLanguage = try data.decodeIfPresent(InterfaceLanguage.self, forKey: .interfaceLanguage) ?? interfaceLanguage
        languageHint = try data.decodeIfPresent(String.self, forKey: .languageHint)
        writingVariant = try data.decodeIfPresent(String.self, forKey: .writingVariant)
        microphoneID = try data.decodeIfPresent(String.self, forKey: .microphoneID)
        interactionSounds = try data.decodeIfPresent(Bool.self, forKey: .interactionSounds) ?? interactionSounds
        appearance = try data.decodeIfPresent(AppAppearance.self, forKey: .appearance) ?? appearance
        showInDock = try data.decodeIfPresent(Bool.self, forKey: .showInDock) ?? showInDock
        historyRetention = try data.decodeIfPresent(HistoryRetention.self, forKey: .historyRetention) ?? historyRetention
        serviceRoute = (try? data.decodeIfPresent(ServiceRoute.self, forKey: .serviceRoute)) ?? .byok
        routeChosenByUser = (try? data.decodeIfPresent(Bool.self, forKey: .routeChosenByUser)) ?? false
        offlineFallback = (try? data.decodeIfPresent(Bool.self, forKey: .offlineFallback)) ?? true
        offlineEngine = (try? data.decodeIfPresent(OfflineEngine.self, forKey: .offlineEngine)) ?? .apple
        modelOverrides = (try? data.decodeIfPresent([String: String].self, forKey: .modelOverrides)) ?? [:]
        modelFamilies = (try? data.decodeIfPresent([String: String].self, forKey: .modelFamilies)) ?? [:]
        baseURLs = (try? data.decodeIfPresent([String: String].self, forKey: .baseURLs)) ?? [:]
        realtimeStreamingEnabled = (try? data.decodeIfPresent(Bool.self, forKey: .realtimeStreamingEnabled)) ?? true
        realtimePolishEnabled = (try? data.decodeIfPresent(Bool.self, forKey: .realtimePolishEnabled)) ?? true
        contextAwareDictation = (try? data.decodeIfPresent(Bool.self, forKey: .contextAwareDictation))
            ?? (try? extra?.decodeIfPresent(Bool.self, forKey: .referencePrecedingText))
            ?? false
        pureOfflineMode = (try? data.decodeIfPresent(Bool.self, forKey: .pureOfflineMode)) ?? false
        triggerGesture = (try? data.decodeIfPresent(ShortcutTriggerGesture.self, forKey: .triggerGesture)) ?? .tapToToggle
        duckMediaOnRecord = (try? data.decodeIfPresent(Bool.self, forKey: .duckMediaOnRecord)) ?? false
        dialectOutput = (try? data.decodeIfPresent(DialectOutput.self, forKey: .dialectOutput)) ?? .mandarin
        let preset = (try? data.decodeIfPresent(TextPreset.self, forKey: .dictationPreset))
            ?? (try? extra?.decodeIfPresent(TextPreset.self, forKey: .textPreset))
            ?? nil
        dictationPreset = preset?.organizesDictation == true ? preset : nil
        clipboardRelayEnabled = (try? data.decodeIfPresent(Bool.self, forKey: .clipboardRelayEnabled)) ?? false
        clipboardRelayImages = (try? data.decodeIfPresent(Bool.self, forKey: .clipboardRelayImages)) ?? false
        snippetsSyncEnabled = (try? data.decodeIfPresent(Bool.self, forKey: .snippetsSyncEnabled)) ?? false
        commandBarShortcut = (try? data.decodeIfPresent(ShortcutBinding.self, forKey: .commandBarShortcut)) ?? nil
    }

    private mutating func migratePreviousShortcutDefaults() {
        for mode in DictationMode.allCases {
            guard let old = Self.previousDefaultShortcuts[mode]?.first,
                  let replacement = Self.defaultShortcuts[mode]?.first,
                  let index = shortcuts[mode]?.firstIndex(where: { $0.matches(old) }),
                  !shortcuts.values.joined().contains(where: { $0.matches(replacement) }) else { continue }
            shortcuts[mode]?[index] = replacement
        }
    }
}
