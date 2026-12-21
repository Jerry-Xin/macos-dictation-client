import DictationContracts
import Foundation
import OSLog
import Speech

/// Cross-OS (macOS 14+ / iOS 17+) disk footprint inspection and one-click unloading entry point
/// for the on-demand Apple offline custom vocabulary cache (`Caches/HeyTypeAppleSpeechLM`).
public enum AppleOfflineCacheStore {
    public static func defaultRootDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("HeyTypeAppleSpeechLM", isDirectory: true)
    }

    /// Total bytes occupied on disk by compiled offline custom language models (`0` when unloaded/unused).
    public static func diskUsageBytes(in rootDirectory: URL? = defaultRootDirectory()) -> Int64 {
        guard let rootDirectory else { return 0 }
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path),
              let enumerator = fm.enumerator(
                at: rootDirectory,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    /// Immediately unloads and deletes all cached offline custom language models from disk (`0 MB` remaining).
    public static func purgeAll() async {
        if #available(macOS 15.0, iOS 18.0, *) {
            await AppleCustomLanguageModelCache.shared.purgeAll()
        } else if let root = defaultRootDirectory() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}

/// On-demand builder and single-slot disk cache for Apple's `SFSpeechLanguageModel` custom vocabulary
/// on macOS 15+ and iOS 18+.
///
/// Resource rules (especially for iOS background survival):
/// - Zero startup / idle overhead: `0 MB` persistent RAM and `0 MB` disk while online using Cloud or BYOK.
/// - On the first actual offline dictation, compiles the user's personal dictionary out-of-process with
///   sentence-context templates (`PhraseCountsFromTemplates`) and waits up to a bounded budget (`2.5s`,
///   typical build `~0.9–1.8s`) so even the very first offline call benefits from custom vocabulary without
///   risking an unbounded hang on slower devices.
/// - Stores at most one active cache directory per locale (`~4.4–6.4 MB`, excluded from iCloud backup),
///   purging older fingerprints automatically, and supports full unloading (`purgeAll()`) when turned off.
@available(macOS 15.0, iOS 18.0, *)
public actor AppleCustomLanguageModelCache {
    public typealias Compiler = @Sendable (
        _ locale: Locale,
        _ terms: [String],
        _ directory: URL,
        _ clientIdentifier: String
    ) async throws -> Void

    public static let shared = AppleCustomLanguageModelCache()
    public static let schemaVersion = "v2"
    public static let defaultMaxWaitSeconds: TimeInterval = 2.5

    private let rootDirectory: URL?
    private let compiler: Compiler?
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "offline-speech")
    private var inFlight: [String: Task<SFSpeechLanguageModel.Configuration?, Never>] = [:]
    private var failedKeys: Set<String> = []
    private var generation: UInt64 = 0

    public init(
        rootDirectory: URL? = AppleCustomLanguageModelCache.defaultRootDirectory(),
        compiler: Compiler? = nil
    ) {
        self.rootDirectory = rootDirectory
        self.compiler = compiler
    }

    public static func defaultRootDirectory() -> URL? {
        AppleOfflineCacheStore.defaultRootDirectory()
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

    /// Expands symbol-joined dictionary terms (such as `cc-sandbox` or `codex.mlamp.cn`) with their natural
    /// spoken forms so the acoustic/n-gram decoder recognizes them mid-sentence before `AppleOfflinePolish`
    /// restores the exact canonical spelling.
    public static func expandedPhrases(for terms: [String], localeIdentifier: String) -> [String] {
        let lowerLocale = localeIdentifier.replacingOccurrences(of: "_", with: "-").lowercased()
        let isChinese = lowerLocale.hasPrefix("zh") || lowerLocale.hasPrefix("yue")
        let isEnglish = lowerLocale.hasPrefix("en")

        var seen = Set<String>()
        var out: [String] = []
        func appendUnique(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 64 else { return }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted { out.append(trimmed) }
        }

        for term in terms {
            appendUnique(term)
            if term.contains("-") {
                let spaced = term.replacingOccurrences(of: "-", with: " ")
                    .replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
                appendUnique(spaced)
            }
            if term.contains("."), hasLetterDotLetter(term) {
                if isChinese {
                    appendUnique(replaceLetterDots(in: term, with: "点"))
                } else if isEnglish {
                    appendUnique(replaceLetterDots(in: term, with: " dot "))
                }
            }
        }
        return out
    }

    /// Locale-appropriate mid-sentence carrier templates for `SFCustomLanguageModelData.PhraseCountsFromTemplates`
    /// so personal dictionary terms gain realistic n-gram transition probabilities inside full spoken sentences.
    public static func contextualTemplates(for localeIdentifier: String) -> [String] {
        let key = localeIdentifier.replacingOccurrences(of: "_", with: "-").lowercased()
        if key.hasPrefix("zh") || key.hasPrefix("yue") {
            return [
                "<term>",
                "用<term>", "使用<term>", "打开<term>", "看一下<term>", "问一下<term>",
                "测试<term>", "试试<term>", "这个<term>", "那个<term>", "和<term>",
                "跟<term>", "把<term>", "在<term>", "给<term>", "叫<term>", "找<term>", "关于<term>",
                "<term>的", "<term>里", "<term>上", "<term>中", "<term>是", "<term>和", "<term>了", "<term>吗", "<term>呢",
                "在<term>里", "在<term>上", "用<term>做", "把<term>改",
            ]
        }
        if key.hasPrefix("en") {
            return [
                "<term>",
                "use <term>", "using <term>", "open <term>", "check <term>", "test <term>",
                "ask <term>", "with <term>", "in <term>", "on <term>", "for <term>",
                "about <term>", "from <term>", "to <term>", "the <term>",
                "<term> is", "<term> and", "<term> in", "<term> on",
            ]
        }
        if key.hasPrefix("ja") {
            return [
                "<term>", "<term>を", "<term>の", "<term>に", "<term>で", "<term>は", "<term>と", "<term>を使う",
            ]
        }
        return ["<term>"]
    }

    /// Stable FNV-1a 64-bit fingerprint over schema version + locale + ordered terms (never logs term contents).
    public static func fingerprint(localeIdentifier: String, terms: [String]) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in (schemaVersion + ":" + localeIdentifier.lowercased()).utf8 {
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

    /// Returns a compiled `SFSpeechLanguageModel.Configuration` immediately if already cached on disk,
    /// or compiles it on-demand and waits up to `maxWait` seconds so the first offline dictation uses it directly.
    public func configuration(
        locale: Locale,
        vocabulary: [String],
        clientIdentifier: String = Bundle.main.bundleIdentifier ?? "com.jerryxin.heytype",
        maxWait: TimeInterval = AppleCustomLanguageModelCache.defaultMaxWaitSeconds
    ) async -> SFSpeechLanguageModel.Configuration? {
        let terms = Self.selectedTerms(from: vocabulary)
        guard !terms.isEmpty, let rootDirectory else { return nil }
        let safeLocale = sanitize(locale.identifier)
        let hash = Self.fingerprint(localeIdentifier: safeLocale, terms: terms)
        let key = "\(safeLocale)-\(hash)"
        guard !failedKeys.contains(key) else { return nil }

        let dir = rootDirectory.appendingPathComponent(key, isDirectory: true)
        if let ready = Self.cachedConfiguration(in: dir) {
            return ready
        }

        if compiler == nil, SFCustomLanguageModelData.supportedPhonemes(locale: locale).isEmpty {
            failedKeys.insert(key)
            return nil
        }

        let buildTask: Task<SFSpeechLanguageModel.Configuration?, Never>
        if let existing = inFlight[key] {
            buildTask = existing
        } else {
            let expectedGeneration = generation
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                await self?.prepare(
                    key: key,
                    expectedGeneration: expectedGeneration,
                    safeLocale: safeLocale,
                    locale: locale,
                    terms: terms,
                    dir: dir,
                    rootDirectory: rootDirectory,
                    clientIdentifier: clientIdentifier
                )
            }
            inFlight[key] = task
            buildTask = task
        }

        guard maxWait > 0 else { return nil }
        let nanos = UInt64(max(0.01, maxWait) * 1_000_000_000)
        return await withTaskGroup(of: SFSpeechLanguageModel.Configuration?.self) { group in
            group.addTask {
                await buildTask.value
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: nanos)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Non-blocking check that returns immediately (`maxWait: 0`) while kicking off a background build if needed.
    public func configurationIfReady(
        locale: Locale,
        vocabulary: [String],
        clientIdentifier: String = Bundle.main.bundleIdentifier ?? "com.jerryxin.heytype"
    ) async -> SFSpeechLanguageModel.Configuration? {
        await configuration(locale: locale, vocabulary: vocabulary, clientIdentifier: clientIdentifier, maxWait: 0)
    }

    /// Purges a single cached supplemental LM if `SFSpeechRecognizer` reports a supplemental model error.
    public func invalidate(locale: Locale, vocabulary: [String]) {
        let terms = Self.selectedTerms(from: vocabulary)
        guard !terms.isEmpty, let rootDirectory else { return }
        let safeLocale = sanitize(locale.identifier)
        let hash = Self.fingerprint(localeIdentifier: safeLocale, terms: terms)
        let key = "\(safeLocale)-\(hash)"
        inFlight[key]?.cancel()
        inFlight.removeValue(forKey: key)
        failedKeys.insert(key)
        let dir = rootDirectory.appendingPathComponent(key, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    /// Unloads and deletes all compiled offline custom language models from disk (`0 MB` remaining).
    public func purgeAll() {
        generation &+= 1
        for (_, task) in inFlight {
            task.cancel()
        }
        inFlight.removeAll()
        failedKeys.removeAll()
        if let rootDirectory {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
    }

    /// Current disk usage in bytes for this cache instance (`0` when unloaded).
    public nonisolated func cachedBytes() -> Int64 {
        AppleOfflineCacheStore.diskUsageBytes(in: rootDirectory)
    }

    private func prepare(
        key: String,
        expectedGeneration: UInt64,
        safeLocale: String,
        locale: Locale,
        terms: [String],
        dir: URL,
        rootDirectory: URL,
        clientIdentifier: String
    ) async -> SFSpeechLanguageModel.Configuration? {
        defer {
            if generation == expectedGeneration {
                inFlight.removeValue(forKey: key)
            }
        }
        let fm = FileManager.default
        do {
            try Task.checkCancellation()
            try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
            var root = rootDirectory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? root.setResourceValues(values)

            // Keep at most one compiled LM per locale to keep storage strictly bounded (~4.4–6.4 MB).
            let prefix = "\(safeLocale)-"
            if let existing = try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) {
                for item in existing where item.lastPathComponent.hasPrefix(prefix) && item.lastPathComponent != key {
                    try? fm.removeItem(at: item)
                }
            }

            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let lmURL = dir.appendingPathComponent("lm.bin")
            let vocabURL = dir.appendingPathComponent("vocab.bin")
            let readyURL = dir.appendingPathComponent("ready")

            if let compiler {
                try await compiler(locale, terms, dir, clientIdentifier)
            } else {
                try await Self.compileWithSystemSpeech(
                    locale: locale,
                    terms: terms,
                    dir: dir,
                    lmURL: lmURL,
                    vocabURL: vocabURL,
                    clientIdentifier: clientIdentifier
                )
            }

            guard generation == expectedGeneration, !Task.isCancelled else {
                try? fm.removeItem(at: dir)
                return nil
            }
            try Data("1".utf8).write(to: readyURL, options: .atomic)
            logger.notice("prepared custom offline LM v2 locale=\(safeLocale, privacy: .public) terms=\(terms.count, privacy: .public)")
            return SFSpeechLanguageModel.Configuration(languageModel: lmURL, vocabulary: vocabURL)
        } catch {
            if generation == expectedGeneration, !(error is CancellationError) {
                failedKeys.insert(key)
                logger.notice("custom offline LM skipped locale=\(safeLocale, privacy: .public) code=\((error as NSError).code, privacy: .public)")
            }
            try? fm.removeItem(at: dir)
            return nil
        }
    }

    private static func compileWithSystemSpeech(
        locale: Locale,
        terms: [String],
        dir: URL,
        lmURL: URL,
        vocabURL: URL,
        clientIdentifier: String
    ) async throws {
        let assetURL = dir.appendingPathComponent("asset.bin")
        let phrases = expandedPhrases(for: terms, localeIdentifier: locale.identifier)
        let templates = contextualTemplates(for: locale.identifier)

        let lmData = SFCustomLanguageModelData(
            locale: locale,
            identifier: "\(clientIdentifier).dict",
            version: "2"
        ) {
            for phrase in phrases {
                SFCustomLanguageModelData.PhraseCount(phrase: phrase, count: 500)
            }
            SFCustomLanguageModelData.PhraseCountsFromTemplates(classes: ["term": phrases]) {
                for body in templates {
                    SFCustomLanguageModelData.TemplatePhraseCountGenerator.Template(body, count: 200)
                }
            }
        }
        try await lmData.export(to: assetURL)
        defer { try? FileManager.default.removeItem(at: assetURL) }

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
    }

    private static func cachedConfiguration(in dir: URL) -> SFSpeechLanguageModel.Configuration? {
        let lmURL = dir.appendingPathComponent("lm.bin")
        let vocabURL = dir.appendingPathComponent("vocab.bin")
        let readyURL = dir.appendingPathComponent("ready")
        let fm = FileManager.default
        guard fm.fileExists(atPath: readyURL.path),
              fm.fileExists(atPath: lmURL.path),
              fm.fileExists(atPath: vocabURL.path) else {
            return nil
        }
        return SFSpeechLanguageModel.Configuration(languageModel: lmURL, vocabulary: vocabURL)
    }

    private static func hasLetterDotLetter(_ term: String) -> Bool {
        let chars = Array(term)
        guard chars.count >= 3 else { return false }
        for i in 1..<(chars.count - 1) where chars[i] == "." {
            if chars[i - 1].isASCII && chars[i - 1].isLetter && chars[i + 1].isASCII && chars[i + 1].isLetter {
                return true
            }
        }
        return false
    }

    private static func replaceLetterDots(in term: String, with spokenDot: String) -> String {
        let chars = Array(term)
        var out = ""
        for i in chars.indices {
            if chars[i] == ".",
               i > 0, i + 1 < chars.count,
               chars[i - 1].isASCII, chars[i - 1].isLetter,
               chars[i + 1].isASCII, chars[i + 1].isLetter {
                out += spokenDot
            } else {
                out.append(chars[i])
            }
        }
        return out
    }

    private func sanitize(_ id: String) -> String {
        id.replacingOccurrences(of: "_", with: "-")
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}
