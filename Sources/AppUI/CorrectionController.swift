import DictationContracts
import Foundation
import HeyTypeCloud
import OSLog
import SessionCore

private extension HistorySubmission {
    var canRetryLearning: Bool {
        !["added", "addedFallback", "unchanged"].contains(learning ?? "") && !text.isEmpty
    }
}

extension HistoryEntry {
    func correctionPair(combined: String? = nil) -> (original: String, final: String)? {
        guard status == .success, let record = submission, record.entryIDs.contains(id),
              record.canRetryLearning,
              let before = record.original ?? (record.entryIDs.count == 1 ? text : combined),
              !before.isEmpty, !record.text.isEmpty, before != record.text else { return nil }
        return (before, record.text)
    }
}

/// One path for automatic learning and explicit re-analysis of an archived text pair.
/// Manual requests are bound to the same confirmed submission until completion.
@MainActor public final class CorrectionController {
    private let model: PreferencesModel
    private let history: HistoryController
    private let learner: CorrectionLearner
    private let cloud: @MainActor () -> CorrectionLearner.Cloud?
    private let isOffline: @MainActor () -> Bool
    private let loadKey: @MainActor @Sendable (ProviderID) throws -> String?
    private let logger = Logger(subsystem: "com.jerryxin.voicedraft", category: "dictionary")
    private struct Job {
        let token: UUID
        let ids: [UUID]
        let task: Task<Void, Never>
    }
    private var jobs: [UUID: Job] = [:]
    /// Every term added by one learning job (one undo notice covers them all).
    public var onAdded: ([DictionaryAddition], [UUID]) -> Void = { _, _ in }
    /// Duration (<= 10 s) the learned term is held from cloud push while the undo notice is active (Mac design 6.4).
    public var undoHoldSeconds: TimeInterval = 8

    public init(
        model: PreferencesModel, history: HistoryController, learner: CorrectionLearner,
        cloud: @escaping @MainActor () -> CorrectionLearner.Cloud? = { nil },
        isOffline: @escaping @MainActor () -> Bool = { false },
        loadKey: @escaping @MainActor @Sendable (ProviderID) throws -> String?
    ) {
        self.model = model
        self.history = history
        self.learner = learner
        self.cloud = cloud
        self.isOffline = isOffline
        self.loadKey = loadKey
        model.onRelearn = { [weak self] id in self?.retry(id) }
        model.cancelHistoryLearning = { [weak self] id in self?.cancel(containing: id) }
    }

    public func cancel(containing id: UUID? = nil) {
        for (anchor, job) in jobs where id.map({ job.ids.contains($0) }) ?? true {
            job.task.cancel()
            jobs[anchor] = nil
            model.learningIDs.subtract(job.ids)
            logger.notice("cancelled anchor=\(anchor.uuidString, privacy: .public)")
        }
        if id == nil { model.correctionStatus = nil }
    }

    public func submitted(original: String, edited: String, ids: [UUID], action: String) {
        guard !ids.isEmpty else { return }
        let settings = model.settings
        if settings.savesSubmission {
            var record = HistorySubmission(entryIDs: ids, text: edited, action: action)
            record.original = original
            record.learning = !settings.learnDictionaryCorrections ? "off" : original == edited ? "unchanged" : nil
            history.enqueue(.submission(record))
        }
        if settings.learns(original: original, edited: edited) {
            start(original: original, edited: edited, ids: ids, archived: nil)
        }
    }

    @discardableResult
    func retry(_ id: UUID) -> Task<Void, Never>? {
        guard model.settings.savesSubmission, model.settings.learnDictionaryCorrections,
              let entry = model.history.first(where: { $0.id == id }), let record = entry.submission,
              record.entryIDs.count == Set(record.entryIDs).count,
              entry.status == .success, record.entryIDs.contains(id), record.canRetryLearning,
              (record.entryIDs.count > 1 && record.original == nil) || entry.correctionPair() != nil,
              retained(record) else { return nil }
        return start(original: record.original ?? entry.text, edited: record.text, ids: record.entryIDs, archived: record)
    }

    private func retained(_ record: HistorySubmission) -> Bool {
        let ids = Set(record.entryIDs)
        let seconds = model.settings.historyRetention.seconds
        let now = Date()
        return model.historyIndex.filter {
            ids.contains($0.id) && $0.group == record.entryIDs && now.timeIntervalSince($0.date) <= seconds
        }.count == ids.count
    }

    @discardableResult
    private func start(original: String, edited: String, ids: [UUID], archived: HistorySubmission?) -> Task<Void, Never>? {
        guard let anchor = ids.last, model.learningIDs.isDisjoint(with: ids) else { return nil }
        let settings = model.settings.correction
        let token = UUID()
        let started = ProcessInfo.processInfo.systemUptime
        model.learningIDs.formUnion(ids)
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if jobs[anchor]?.token == token {
                    jobs[anchor] = nil
                    model.learningIDs.subtract(ids)
                }
            }
            var before = original
            if let archived {
                guard !Task.isCancelled, let rows = try? await model.historyRecords(ids),
                      rows.count == ids.count, rows.allSatisfy({ $0.submission == archived }),
                      retained(archived) else { return }
                before = archived.original ?? rows.map(\.text).joined()
            }
            guard !Task.isCancelled, model.settings.correction == settings,
                  model.settings.learns(original: before, edited: edited) else { return }
            var effectiveSettings = settings
            if model.settings.serviceRoute == .offline || isOffline() {
                effectiveSettings.engine = .local
            }
            let activeCloud = effectiveSettings.engine == .local ? nil : self.cloud()
            logger.notice("learning anchor=\(anchor.uuidString, privacy: .public) manual=\(archived != nil, privacy: .public) segments=\(ids.count, privacy: .public)")
            let result = await learner.identify(original: before, edited: edited, settings: effectiveSettings,
                                                anchor: anchor, cloud: activeCloud, loadKey: loadKey)
            guard !Task.isCancelled, result.route != .cancelled, model.settings.learnDictionaryCorrections,
                  model.settings.correction == settings else { return }
            if let archived {
                guard model.settings.savesSubmission, retained(archived) else { return }
            }
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            let l = model.settings.interfaceLanguage
            let usedModel = result.route == .model || result.route == .requestFailed
            let modelLabel: String? = activeCloud != nil ? nil : settings.model
            var status = result.route.rawValue
            let terms = result.terms.compactMap(DictionaryVocabulary.term)
            if !terms.isEmpty {
                var additions: [DictionaryAddition] = []
                var duplicate = false
                let activeLimit = DictionaryCapacity.effectiveLimit(
                    for: model.settings,
                    cloudLimit: model.cloud.vocabularyLimit
                )
                for term in terms {
                    if let addition = model.dictionary.add(term, source: .auto, hold: undoHoldSeconds, limit: activeLimit) {
                        additions.append(addition)
                    } else if model.dictionary.entry(term: term) != nil {
                        duplicate = true
                    }
                }
                if !additions.isEmpty {
                    model.syncDictionaryFromStore()
                    status = result.route == .requestFailed ? "addedFallback" : "added"
                    onAdded(additions, ids)
                } else {
                    status = duplicate ? "duplicate" : "full"
                }
            }
            logger.notice("correction checked anchor=\(anchor.uuidString, privacy: .public) engine=\(settings.engine.rawValue, privacy: .public) route=\(result.route.rawValue, privacy: .public) duration_ms=\(ms, privacy: .public) candidate=\(!terms.isEmpty, privacy: .public) terms=\(terms.count, privacy: .public) outcome=\(status, privacy: .public)")
            switch result.route {
            case .model: model.correctionStatus = l.text("上次识别用时 \(ms) 毫秒", "Last analysis took \(ms) ms")
            case .local: model.correctionStatus = nil
            case .boundedLocal: model.correctionStatus = l.text("上次修改仅在本机处理。", "Processed locally.")
            default: model.correctionStatus = l.text("上次云端纠错不可用，已改用本地识别。", "Cloud unavailable. Used local detection.")
            }
            if model.settings.savesSubmission {
                history.enqueue(.learning(ids, status, usedModel ? modelLabel : nil))
                await withCheckedContinuation { c in self.history.flush { c.resume() } }
            }
        }
        jobs[anchor] = Job(token: token, ids: ids, task: task)
        return task
    }
}
