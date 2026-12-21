import DictationContracts
import Foundation
import OSLog
import Speech

/// Background builder and single-slot disk cache for Apple's `SFSpeechLanguageModel` custom vocabulary
/// on macOS 15+ and iOS 18+.
///
/// Resource rules (especially for iOS background survival):
/// - Never blocks the active dictation request: if a compiled LM for `(locale, terms)` is already on disk,
///   returns it immediately; otherwise kicks off at most one background build task and lets the current
///   request proceed immediately with `contextualStrings`.
/// - Compiles out-of-process via Apple's Speech service and stores at most one active cache directory per
///   locale (~4.3 MB, excluded from iCloud backup), purging older fingerprints automatically.
@available(macOS 15.0, iOS 18.0, *)
public actor AppleCustomLanguageModelCache {
    public static let shared = AppleCustomLanguageModelCache()

    private let rootDirectory: URL?
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "offline-speech")
    private var inFlight: Set<String> = []
    private var failedKeys: Set<String> = []

    public init(rootDirectory: URL? = AppleCustomLanguageModelCache.defaultRootDirectory()) {
        self.rootDirectory = rootDirectory
    }

    public static func defaultRootDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("HeyTypeAppleSpeechLM", isDirectory: true)
    }

    /// Selects up to `appleOfflineInjectedLimit` most-recent valid dictionary terms for custom LM injection.
    public static func selectedTerms(from vocabulary: [String]) -> [String] {
        var seen = Set<String>()
        var chosen: [String] = []
        for raw in vocabulary.reversed() {
            guard let term = DictionaryVocabulary.term(raw),
                  term.count <= 48,
                  seen.insert(DictionaryVocabulary.matchKey(term)).inserted else { continue }
            chosen.append(term)
            if chosen.count == DictionaryVocabulary.appleOfflineInjectedLimit { break }
        }
        return Array(chosen.reversed())
    }

    /// Stable FNV-1a 64-bit fingerprint over locale + ordered terms (never logs or exposes term contents).
    public static func fingerprint(localeIdentifier: String, terms: [String]) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in localeIdentifier.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        for term in terms {
            hash ^= 0xff
            hash &*= 0x100000001b3
            for byte in term.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x100000001b3
            }
        }
        return String(hash, radix: 16)
    }

    /// Returns a compiled `SFSpeechLanguageModel.Configuration` immediately if cached on disk,
    /// or schedules a background compile for future requests and returns `nil`.
    public func configurationIfReady(
        locale: Locale,
        vocabulary: [String],
        clientIdentifier: String = Bundle.main.bundleIdentifier ?? "com.jerryxin.heytype"
    ) -> SFSpeechLanguageModel.Configuration? {
        let terms = Self.selectedTerms(from: vocabulary)
        guard !terms.isEmpty, let rootDirectory else { return nil }
        let safeLocale = sanitize(locale.identifier)
        let hash = Self.fingerprint(localeIdentifier: safeLocale, terms: terms)
        let key = "\(safeLocale)-\(hash)"
        guard !failedKeys.contains(key) else { return nil }

        let dir = rootDirectory.appendingPathComponent(key, isDirectory: true)
        let lmURL = dir.appendingPathComponent("lm.bin")
        let vocabURL = dir.appendingPathComponent("vocab.bin")
        let readyURL = dir.appendingPathComponent("ready")
        let fm = FileManager.default
        if fm.fileExists(atPath: readyURL.path),
           fm.fileExists(atPath: lmURL.path),
           fm.fileExists(atPath: vocabURL.path) {
            return SFSpeechLanguageModel.Configuration(languageModel: lmURL, vocabulary: vocabURL)
        }

        guard !inFlight.contains(key) else { return nil }
        guard !SFCustomLanguageModelData.supportedPhonemes(locale: locale).isEmpty else {
            failedKeys.insert(key)
            return nil
        }
        inFlight.insert(key)
        Task.detached(priority: .utility) { [weak self] in
            await self?.prepareInBackground(
                key: key,
                safeLocale: safeLocale,
                locale: locale,
                terms: terms,
                dir: dir,
                rootDirectory: rootDirectory,
                clientIdentifier: clientIdentifier
            )
        }
        return nil
    }

    /// Purges a cached supplemental LM if `SFSpeechRecognizer` reports a supplemental model error.
    public func invalidate(locale: Locale, vocabulary: [String]) {
        let terms = Self.selectedTerms(from: vocabulary)
        guard !terms.isEmpty, let rootDirectory else { return }
        let safeLocale = sanitize(locale.identifier)
        let hash = Self.fingerprint(localeIdentifier: safeLocale, terms: terms)
        let key = "\(safeLocale)-\(hash)"
        failedKeys.insert(key)
        let dir = rootDirectory.appendingPathComponent(key, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    private func prepareInBackground(
        key: String,
        safeLocale: String,
        locale: Locale,
        terms: [String],
        dir: URL,
        rootDirectory: URL,
        clientIdentifier: String
    ) async {
        defer { inFlight.remove(key) }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
            var root = rootDirectory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? root.setResourceValues(values)

            // Keep at most one compiled LM per locale to minimize storage footprint on iOS.
            let prefix = "\(safeLocale)-"
            if let existing = try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) {
                for item in existing where item.lastPathComponent.hasPrefix(prefix) && item.lastPathComponent != key {
                    try? fm.removeItem(at: item)
                }
            }

            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let assetURL = dir.appendingPathComponent("asset.bin")
            let lmURL = dir.appendingPathComponent("lm.bin")
            let vocabURL = dir.appendingPathComponent("vocab.bin")
            let readyURL = dir.appendingPathComponent("ready")

            let lmData = SFCustomLanguageModelData(locale: locale, identifier: "\(clientIdentifier).dict", version: "1")
            for term in terms {
                lmData.insert(phraseCount: SFCustomLanguageModelData.PhraseCount(phrase: term, count: 50))
            }
            try await lmData.export(to: assetURL)
            defer { try? fm.removeItem(at: assetURL) }

            let config = SFSpeechLanguageModel.Configuration(languageModel: lmURL, vocabulary: vocabURL)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                SFSpeechLanguageModel.prepareCustomLanguageModel(
                    for: assetURL,
                    clientIdentifier: clientIdentifier,
                    configuration: config,
                    ignoresCache: false
                ) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            try Data("1".utf8).write(to: readyURL, options: .atomic)
            logger.notice("prepared custom offline LM locale=\(safeLocale, privacy: .public) terms=\(terms.count, privacy: .public)")
        } catch {
            failedKeys.insert(key)
            try? fm.removeItem(at: dir)
            logger.notice("custom offline LM skipped locale=\(safeLocale, privacy: .public) code=\((error as NSError).code, privacy: .public)")
        }
    }

    private func sanitize(_ id: String) -> String {
        id.replacingOccurrences(of: "_", with: "-")
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}
