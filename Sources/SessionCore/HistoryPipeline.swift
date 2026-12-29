import DictationContracts
import Foundation

public enum HistoryEvent: Sendable {
    case begin(HistoryEntry, Data?)
    case complete(UUID, HistoryAttempt)
    case delivery(UUID, String)
    case abandon(UUID)
    case remove(UUID)
    case flag(UUID)
    case submission(HistorySubmission)
    case learning([UUID], String, String?)
    case clear
    /// History sync: insert or replace read-only copies of other devices' records (never local rows).
    case remoteUpsert([HistoryEntry])
    /// History sync: other devices' records deleted in the cloud.
    case remoteRemove([UUID])
    /// History sync turned off: remove every copy of other devices' records.
    case removeRemoteCopies(localDevice: UUID?)

    /// Rows a sync event may touch, resolved against the encrypted index.
    public func syncTargets(_ index: [HistorySummary]) -> Set<UUID>? {
        switch self {
        case .remoteUpsert(let rows): return Set(rows.map(\.id))
        case .remoteRemove(let ids): return Set(ids)
        case .removeRemoteCopies(let device):
            return Set(index.filter { $0.deviceID != nil && $0.deviceID != device }.map(\.id))
        default: return nil
        }
    }

    /// Mutations always resolve IDs against the current retained set.
    @discardableResult
    public func apply(to entries: inout [HistoryEntry]) -> Bool {
        switch self {
        case .begin(let entry, _):
            guard !entries.contains(where: { $0.id == entry.id }) else { return false }
            entries.insert(entry, at: 0)
        case .complete(let id, let attempt):
            guard let i = entries.firstIndex(where: { $0.id == id }),
                  !entries[i].attempts.contains(where: { $0.id == attempt.id }) else { return false }
            entries[i].append(attempt)
        case .delivery(let id, let delivery):
            guard let i = entries.firstIndex(where: { $0.id == id }) else { return false }
            entries[i].delivery = delivery
        case .abandon(let id):
            guard entries.contains(where: { $0.id == id && $0.status == .processing }) else { return false }
            entries.removeAll { $0.id == id }
        case .remove(let id):
            entries.removeAll { $0.id == id }
            for i in entries.indices where entries[i].submission?.entryIDs.contains(id) == true {
                entries[i].submission = nil
            }
        case .flag(let id):
            guard let i = entries.firstIndex(where: { $0.id == id }) else { return false }
            entries[i].flagged.toggle()
        case .submission(let value):
            let ids = Set(value.entryIDs)
            guard !ids.isEmpty, ids.count == value.entryIDs.count, !value.text.isEmpty,
                  ids.isSubset(of: entries.filter({ $0.status == .success && $0.submission == nil }).map(\.id))
            else { return false }
            for i in entries.indices where ids.contains(entries[i].id) { entries[i].submission = value }
        case .learning(let ids, let result, let model):
            for i in entries.indices where entries[i].submission?.entryIDs == ids {
                entries[i].submission?.learning = result
                if result != "undone" { entries[i].submission?.correctionModel = model }
            }
        case .clear:
            entries.removeAll()
        case .remoteUpsert(let rows):
            var changed = false
            for var row in rows where row.deviceID != nil {
                row.hasAudio = false
                if let i = entries.firstIndex(where: { $0.id == row.id }) {
                    // A local record (no device) is never overwritten by a copy.
                    guard entries[i].deviceID == row.deviceID, entries[i] != row else { continue }
                    entries[i] = row
                } else {
                    entries.append(row)
                }
                changed = true
            }
            return changed
        case .remoteRemove(let ids):
            let set = Set(ids)
            let before = entries.count
            entries.removeAll { set.contains($0.id) && $0.deviceID != nil }
            return entries.count != before
        case .removeRemoteCopies(let device):
            let before = entries.count
            entries.removeAll { $0.deviceID != nil && $0.deviceID != device }
            return entries.count != before
        }
        return true
    }
}

public enum HistoryPipeline {
    public static func attempt(_ request: ProviderRequest, provider: ProviderID,
                               text: String = "", error: Error? = nil, language: InterfaceLanguage,
                               route: ServiceRoute? = nil) -> HistoryAttempt {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let failure = error as? DictationError
        let status: HistoryStatus
        if failure == .emptyAudio { status = .silent }
        else if failure == .noTranscript || (error == nil && clean.isEmpty) { status = .empty }
        else { status = error == nil ? .success : .failed }
        // Never persist exception text from remote bodies or file paths.
        let message = status == .failed ? (failure ?? .networkUnavailable).description(in: language) : nil
        var attempt = HistoryAttempt(provider: provider, mode: request.mode, language: request.languageHint,
                              target: request.targetLanguage, models: request.trace.models, text: clean,
                              transcript: request.trace.transcript, error: message, status: status)
        attempt.route = route
        let speechRoute = request.route(for: provider)
        attempt.vocabularyTotal = request.vocabulary.count
        if attempt.models.isEmpty {
            attempt.vocabularySent = 0
        } else if route == .offline {
            let validCount = request.vocabulary.compactMap(DictionaryVocabulary.term).count
            let cap = DictionaryVocabulary.appleOfflineInjectedLimit
            attempt.vocabularySent = min(validCount, cap)
            attempt.vocabularyNote = validCount > cap ? "capacity" : nil
            attempt.thinkingLevel = nil
        } else {
            let selection = speechRoute.selection(request.vocabulary)
            attempt.vocabularySent = selection.words.count
            attempt.vocabularyNote = selection.reason
            attempt.thinkingLevel = speechRoute.thinkingLevel
        }
        return attempt
    }

    public static func retryRequest(for entry: HistoryEntry, wav: Data, mode: DictationMode,
                                    settings: DictationSettings) throws -> ProviderRequest {
        guard entry.hasAudio, !wav.isEmpty, entry.status != .processing,
              mode == entry.mode || mode == .verbatim,
              !(entry.requiresSelection || entry.mode == .rewrite) || mode == .verbatim
        else { throw DictationError.invalidRequest }
        return ProviderRequest(audio: try SpeechAudio.inspect(wav),
            mode: mode, vocabulary: settings.vocabulary, targetLanguage: entry.attempts.first?.target ?? "",
            selectedText: nil, style: settings.style, languageHint: entry.attempts.first?.language,
            writingVariant: settings.writingVariant, googleModel: settings.googleModel, googleAskModel: settings.googleAskModel,
            googleTranslationModel: settings.googleTranslationModel, googleRewriteModel: settings.googleRewriteModel,
            googlePolishModel: settings.googlePolishModel,
            qwenModel: settings.qwenModel, qwenAskModel: settings.qwenAskModel,
            qwenTranslationModel: settings.qwenTranslationModel, qwenRewriteModel: settings.qwenRewriteModel,
            qwenEndpoint: settings.qwenEndpoint, entryID: entry.id, options: settings.requestOptions())
    }
}

public extension DictationSettings {
    var savesSubmission: Bool { historyRetention != .disabled && saveFinalText }
    var observesSubmission: Bool { savesSubmission || learnDictionaryCorrections }
    func learns(original: String, edited: String) -> Bool {
        learnDictionaryCorrections && !edited.isEmpty && original != edited
    }
}
