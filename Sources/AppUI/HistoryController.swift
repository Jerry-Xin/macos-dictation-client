import DictationContracts
import Foundation
import HeyTypeCloud
import LocalData
import SessionCore
import OSLog

private extension HistoryEvent {
    func targets(_ index: [HistorySummary]) -> Set<UUID> {
        if let sync = syncTargets(index) { return sync }
        switch self {
        case .begin(let e, _): return [e.id]
        case .complete(let id, _), .delivery(let id, _), .abandon(let id), .flag(let id): return [id]
        case .remove(let id):
            return Set(index.filter { $0.group?.contains(id) == true }.map(\.id)).union([id])
        case .submission(let group): return Set(group.entryIDs)
        case .learning(let ids, _, _): return Set(ids)
        case .clear: return []
        default: return []
        }
    }
}

/// Which device's records the history list shows (Mac design 7.2). Default: this Mac only.
public enum HistoryDeviceFilter: Hashable, Sendable {
    case local, all
    case device(UUID)

    public func includes(_ deviceID: UUID?, localDevice: UUID?) -> Bool {
        let isLocal = deviceID == nil || deviceID == localDevice
        switch self {
        case .local: return isLocal
        case .all: return true
        case .device(let id): return id == localDevice ? isLocal : deviceID == id
        }
    }

    private static let key = "heytype.historyDeviceFilter"
    /// Persisted on this Mac only.
    public static func saved(_ defaults: UserDefaults = .standard) -> Self {
        switch defaults.string(forKey: key) {
        case "all": return .all
        case let value? where value.hasPrefix("device:"):
            return UUID(uuidString: String(value.dropFirst(7))).map { .device($0) } ?? .local
        default: return .local
        }
    }
    public func save(_ defaults: UserDefaults = .standard) {
        switch self {
        case .local: defaults.removeObject(forKey: Self.key)
        case .all: defaults.set("all", forKey: Self.key)
        case .device(let id): defaults.set("device:\(id.uuidString)", forKey: Self.key)
        }
    }
}

public struct HistoryQuery: Hashable, Sendable {
    public var filter: HistoryFilter
    public var text: String
    public var device: HistoryDeviceFilter

    public init(filter: HistoryFilter = .all, text: String = "", device: HistoryDeviceFilter = .local) {
        self.filter = filter
        self.text = text
        self.device = device
    }
}

private struct HistorySnapshot: Sendable {
    let index: [HistorySummary]
    let rows: [HistoryEntry]
    let more: Bool
    let bytes: Int64
}

/// Disk and decryption stay off the UI thread. Only requested rows keep text in memory.
private actor HistoryWorker {
    private let store: LocalHistory
    private var index: [HistorySummary]?
    private var cache: [UUID: HistoryEntry] = [:]
    private var cachedQuery: HistoryQuery?
    private var matches: [UUID] = []
    private var bytes: Int64 = 0
    private var hasOpened = false
    private let localDevice: UUID?

    init(_ store: LocalHistory, localDevice: UUID?) {
        self.store = store
        self.localDevice = localDevice
    }

    func perform(_ event: HistoryEvent?, retention: HistoryRetention, reload: Bool) throws {
        var audio: [UUID:Data] = [:]
        if case let .begin(entry, data?) = event { audio[entry.id] = data }
        do {
            let policy: HistoryRetention
            if case .clear = event { policy = .disabled } else { policy = retention }
            let next = try store.updateIndex(reload ? nil : index, retention: policy, recover: !hasOpened,
                audio: audio, targets: { event?.targets($0) ?? [] },
                change: { rows in _ = event?.apply(to: &rows) })
            hasOpened = true
            let versions = Dictionary(uniqueKeysWithValues: (index ?? []).map { ($0.id, $0.version) })
            let unchanged = Set(next.compactMap { versions[$0.id] == $0.version ? $0.id : nil })
            cache = cache.filter { unchanged.contains($0.key) }
            index = next
            cachedQuery = nil
            bytes = store.sizeOnDisk
        } catch {
            index = nil
            cache.removeAll()
            cachedQuery = nil
            throw error
        }
    }

    func page(_ query: HistoryQuery, limit: Int, retention: HistoryRetention) throws -> HistorySnapshot {
        if index == nil { try perform(nil, retention: retention, reload: true) }
        guard let all = index else { throw CocoaError(.fileReadUnknown) }
        guard limit > 0 else {
            cache.removeAll()
            matches.removeAll()
            cachedQuery = nil
            return HistorySnapshot(index: all, rows: [], more: false, bytes: bytes)
        }
        if cachedQuery != query {
            let candidates = all.filter {
                query.filter.includes($0.mode, $0.status) && query.device.includes($0.deviceID, localDevice: localDevice)
            }.map(\.id)
            matches = try store.matchingIDs(candidates, query: query.text)
            cachedQuery = query
        }
        let ids = Array(matches.prefix(limit))
        let wanted = Set(ids)
        cache = cache.filter { wanted.contains($0.key) }
        for row in try store.records(ids: ids.filter { cache[$0] == nil }) { cache[row.id] = row }
        return HistorySnapshot(index: all, rows: ids.compactMap { cache[$0] },
                               more: matches.count > ids.count, bytes: bytes)
    }

    func records(_ ids: [UUID]) throws -> [HistoryEntry] { try store.records(ids: ids) }

    /// Every record made on this Mac (history sync upload), newest first.
    func localRecords(retention: HistoryRetention) throws -> [HistoryEntry] {
        if index == nil { try perform(nil, retention: retention, reload: true) }
        let ids = (index ?? []).filter { $0.deviceID == nil || $0.deviceID == localDevice }.map(\.id)
        return try store.records(ids: ids)
    }
    func matchingIDs(_ ids: [UUID], query: String) throws -> [UUID] { try store.matchingIDs(ids, query: query) }

    func retryRequest(_ entry: HistoryEntry, mode: DictationMode, settings: DictationSettings) throws -> ProviderRequest {
        try HistoryPipeline.retryRequest(for: entry, wav: store.wav(for: entry.id), mode: mode, settings: settings)
    }

    func wav(_ id: UUID) throws -> Data { try store.wav(for: id) }

    func resetArchive() throws {
        try store.resetArchive()
        hasOpened = true
        index = []
        cache.removeAll()
        matches.removeAll()
        cachedQuery = nil
        bytes = store.sizeOnDisk
    }

    func export(_ ids: [UUID], to folder: URL) throws {
        let requested = Set(ids)
        // The dataset is built around recordings: other devices' copies are never exported.
        let available = (index ?? []).filter {
            requested.contains($0.id) && ($0.deviceID == nil || $0.deviceID == localDevice)
        }.map(\.id)
        guard !available.isEmpty, available.count == ids.count else { throw CocoaError(.fileNoSuchFile) }
        try store.export(store.records(ids: available), to: folder)
    }
}

@MainActor public final class HistoryController {
    private let model: PreferencesModel
    private let worker: HistoryWorker
    private var last: Task<Void, Never>?
    private var retries = [UUID: Task<Void, Never>]()
    static let pageSize = HistorySummary.pageSize
    private var query = HistoryQuery()
    private var limit: Int
    private var revision = 0
    private var pending = 0
    private var completions: [() -> Void] = []
    private var expiryTask: Task<Void, Never>?
    public var busy: Bool { pending != 0 }
    /// This Mac's device ID (records without a device or with this one are local).
    public let localDevice: UUID?
    /// Called for a user deletion of a local record (history sync pushes a `delete`).
    /// Retention cleanup does not call it: the cloud has its own retention period.
    public var onUserDeletion: (UUID) -> Void = { _ in }
    /// Called when a local record is created or updated (triggers debounced history sync push).
    public var onLocalMutation: () -> Void = {}
    /// Called after an unreadable local archive is rebuilt so cloud history sync can restore remote transcripts.
    public var onArchiveRebuilt: () -> Void = {}
    /// Called when a cloud history retry fails so account/consent/quota notices can be shown.
    public var onFailure: (Error) -> Void = { _ in }

    public init(model: PreferencesModel, store: LocalHistory = LocalHistory(), localDevice: UUID? = nil) {
        self.model = model
        self.localDevice = localDevice
        query.device = HistoryDeviceFilter.saved()
        worker = HistoryWorker(store, localDevice: localDevice)
        limit = model.page == .history ? Self.pageSize : 0
        model.onBrowseHistory = { [weak self] query in self?.browse(query) }
        model.onMoreHistory = { [weak self] in self?.more() }
        model.historyRecords = { [worker] in try await worker.records($0) }
        model.matchHistory = { [worker] in try await worker.matchingIDs($0, query: $1) }
        model.onDeleteHistory = { [weak self] id in
            guard let self else { return }
            // Other devices' copies can only be deleted on their own device.
            if let summary = model.historyIndex.first(where: { $0.id == id }),
               let device = summary.deviceID, device != localDevice { return }
            model.cancelHistoryLearning(id)
            retries[id]?.cancel()
            enqueue(.remove(id))
            onUserDeletion(id)
        }
        model.onClearHistory = { [weak self] in
            self?.model.cancelHistoryLearning(nil)
            self?.retries.values.forEach { $0.cancel() }
            self?.enqueue(.clear)
        }
        model.onRebuildHistory = { [weak self] in
            self?.rebuildArchive()
        }
        model.onFlag = { [weak self] in self?.enqueue(.flag($0)) }
        model.onShowExport = { [weak model] in model?.exporting = true }
        model.audioData = { [worker] in try await worker.wav($0) }
        model.exportData = { [worker] in try await worker.export($0, to: $1) }
    }

    // MARK: History sync

    /// Records of this Mac for upload.
    public func localRecordsForSync() async throws -> [HistoryEntry] {
        await waitForWrites()
        return try await worker.localRecords(retention: model.settings.historyRetention)
    }

    /// Applies a sync event (copies of other devices) and waits until it is written.
    public func applySync(_ event: HistoryEvent) async {
        guard model.settings.historyRetention != .disabled else { return }
        enqueue(event)
        await waitForWrites()
    }

    private func waitForWrites() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            flush { continuation.resume() }
        }
    }

    public func flush(_ completion: @escaping () -> Void) {
        if busy { completions.append(completion) } else { completion() }
    }

    public func resetDeviceFilter() {
        query.device = .local
        if limit > 0 {
            revision += 1
            schedule(nil, readOnly: true)
        }
    }

    private static func isLocalContentMutation(_ event: HistoryEvent?) -> Bool {
        guard let event, event.syncTargets([]) == nil else { return false }
        switch event {
        case .begin, .complete, .delivery, .submission, .learning, .flag:
            return true
        case .abandon, .remove, .clear:
            return false
        default:
            return false
        }
    }

    private func browse(_ value: HistoryQuery?) {
        if value == query && limit == Self.pageSize && !model.history.isEmpty { return }
        query = value ?? HistoryQuery()
        limit = value == nil ? 0 : Self.pageSize
        revision += 1
        model.history = []
        model.hasMoreHistory = false
        schedule(nil, readOnly: true)
    }

    private func more() {
        guard model.hasMoreHistory, !model.loadingHistory else { return }
        limit += Self.pageSize
        schedule(nil, readOnly: true)
    }

    public func enqueue(_ event: HistoryEvent? = nil) {
        schedule(event, readOnly: false)
    }

    public func rebuildArchive() {
        model.cancelHistoryLearning(nil)
        retries.values.forEach { $0.cancel() }
        expiryTask?.cancel()
        revision += 1
        let current = revision
        pending += 1
        model.loadingHistory = true
        last = Task { [weak self, previous = last, worker] in
            await previous?.value
            guard let self else { return }
            defer {
                pending -= 1
                if pending == 0 {
                    model.loadingHistory = false
                    last = nil
                    let waiting = completions
                    completions.removeAll()
                    waiting.forEach { $0() }
                }
            }
            do {
                try await worker.resetArchive()
                guard current == revision else { return }
                model.history = []
                model.hasMoreHistory = false
                model.historyIndex = []
                model.storageBytes = 0
                model.historyError = nil
                onArchiveRebuilt()
            } catch {
                guard current == revision else { return }
                model.hasMoreHistory = false
                model.historyError = model.settings.interfaceLanguage.text(
                    "历史记录读写失败。请检查磁盘空间和本机加密服务。", "History unavailable. Check storage and device encryption.")
            }
        }
    }

    private func schedule(_ event: HistoryEvent?, readOnly: Bool) {
        let retention = model.settings.historyRetention
        if retention == .disabled {
            guard event == nil else { return }
            model.history = []
            model.historyIndex = []
            model.hasMoreHistory = false
            retries.values.forEach { $0.cancel() }
        }
        if event == nil && !readOnly { revision += 1 }
        let current = revision
        let request = query
        let count = limit
        pending += 1
        model.loadingHistory = true
        // Task creation alone has no FIFO guarantee. Serialize submissions behind writes.
        last = Task { [weak self, previous = last, worker] in
            await previous?.value
            guard let self else { return }
            defer {
                pending -= 1
                if pending == 0 {
                    model.loadingHistory = false
                    last = nil
                    let waiting = completions
                    completions.removeAll()
                    waiting.forEach { $0() }
                }
            }
            do {
                if !readOnly {
                    try await worker.perform(event, retention: retention, reload: event == nil)
                    if Self.isLocalContentMutation(event) {
                        onLocalMutation()
                    }
                }
                guard current == revision else { return }
                let result = try await worker.page(request, limit: count, retention: retention)
                guard current == revision else { return }
                model.history = result.rows
                model.hasMoreHistory = result.more
                model.historyIndex = result.index
                model.storageBytes = result.bytes
                let clearedArchive: Bool = {
                    if case .clear = event { return true }
                    return false
                }()
                if event == nil || clearedArchive { model.historyError = nil }
                for (id, task) in retries where !result.index.contains(where: { $0.id == id }) { task.cancel() }
                scheduleExpiry()
            } catch {
                guard current == revision else { return }
                model.hasMoreHistory = false
                model.historyError = model.settings.interfaceLanguage.text(
                    "历史记录读写失败。请检查磁盘空间和本机加密服务。", "History unavailable. Check storage and device encryption.")
            }
        }
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        let seconds = model.settings.historyRetention.seconds
        guard seconds.isFinite, seconds > 0, let oldest = model.historyIndex.last else { return }
        let delay = max(1, oldest.date.timeIntervalSinceNow + seconds + 0.1)
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.enqueue()
        }
    }

    public func retry(_ id: UUID, using provider: any SpeechProvider, mode: DictationMode,
               key: @escaping () throws -> String?) {
        retry(id, mode: mode, resolver: { [provider] _ in
            guard let credential = try key(), !credential.isEmpty else { throw DictationError.invalidCredential }
            return SessionCredential(provider: provider, credential: credential, route: .byok, historyProvider: provider.id)
        })
    }

    public func retry(_ id: UUID, mode: DictationMode, resolver: @escaping ServiceResolver,
                      cloudService: CloudSessionService? = nil) {
        guard retries[id] == nil, let entry = model.history.first(where: { $0.id == id }),
              !entry.isRemote(localDevice: localDevice),
              entry.hasAudio, entry.status != .processing, model.settings.historyRetention != .disabled else { return }
        let settings = model.settings
        let l = settings.interfaceLanguage
        model.retrying.insert(id)
        retries[id] = Task { [weak self, worker] in
            guard let self else { return }
            defer { retries[id] = nil; model.retrying.remove(id) }
            do {
                let request = try await worker.retryRequest(entry, mode: mode, settings: settings)
                try Task.checkCancellation()
                guard model.settings.historyRetention != .disabled, model.historyIndex.contains(where: { $0.id == id }) else { return }
                let log = Logger(subsystem: "com.jerryxin.voicedraft", category: "session")
                let start = ProcessInfo.processInfo.systemUptime
                let attempt: HistoryAttempt
                var recordedRoute: ServiceRoute?
                var fallbackProvider = settings.provider
                do {
                    guard request.audio.hasSpeech else { throw DictationError.emptyAudio }
                    let resolved = try await resolver(settings)
                    recordedRoute = resolved.route == .byok ? nil : resolved.route
                    fallbackProvider = resolved.historyProvider
                    let serviceLabel: String = switch resolved.route {
                    case .cloud: "heytype"
                    case .offline: "apple-offline"
                    case .byok: resolved.provider.id.rawValue
                    }
                    log.notice("retry history id=\(id.uuidString, privacy: .public) provider=\(serviceLabel, privacy: .public) duration=\(request.audio.duration) speech=\(request.audio.hasSpeech)")
                    let result = try await resolved.provider.process(request, apiKey: resolved.credential)
                    let actualProvider = resolved.route == .cloud
                        ? (cloudService?.providerForEntry(id) ?? resolved.historyProvider)
                        : resolved.provider.id
                    attempt = HistoryPipeline.attempt(request, provider: actualProvider, text: result,
                                                      language: l, route: recordedRoute)
                } catch {
                    onFailure(error)
                    attempt = HistoryPipeline.attempt(request, provider: fallbackProvider, error: error,
                                                      language: l, route: recordedRoute)
                }
                guard !Task.isCancelled, model.historyIndex.contains(where: { $0.id == id }) else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                log.notice("retry finished model=\(attempt.models.first ?? "-", privacy: .public) status=\(attempt.status.rawValue, privacy: .public) terms=\(attempt.vocabularySent ?? 0)/\(request.vocabulary.count) ms=\(elapsed)")
                enqueue(.complete(id, attempt))
                await last?.value
                if !Task.isCancelled {
                    let saved = try await worker.records([id])
                    guard saved.first?.attempts.contains(where: { $0.id == attempt.id }) == true else {
                        model.notice = l.text("重试结果未保存，请检查记录和存储空间。", "Could not save retry. Check the record and available storage.")
                        return
                    }
                    model.notice = attempt.status == .success
                        ? l.text("重试完成，请在「查看全部内容」中查看。", "Retry saved. Open details to compare.")
                        : attempt.error ?? (attempt.status == .silent
                            ? l.text("音频无声，未发送录音。", "No speech detected. Nothing was uploaded.")
                            : l.text("未识别到文字。", "No transcript."))
                }
            } catch is CancellationError {
                return
            } catch {
                model.notice = (error as? DictationError) == .invalidRequest
                    ? l.text("录音无法读取，请检查音频格式。", "Unable to read the recording. Check its format.")
                    : (error as? DictationError)?.description(in: l)
                    ?? l.text("无法读取录音或密钥，请检查设置。", "Audio or credentials unavailable.")
            }
        }
    }
}
