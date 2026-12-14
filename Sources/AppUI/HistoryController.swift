import DictationContracts
import Foundation
import LocalData
import SessionCore
import OSLog

/// All disk operations, including reads issued by the player, run away from the UI.
private actor HistoryWorker {
    private let store: LocalHistory
    private var cached: [HistoryEntry]?

    init(_ store: LocalHistory) { self.store = store }

    func perform(_ event: HistoryEvent?, retention: HistoryRetention) throws -> ([HistoryEntry], Int64) {
        var committed = false
        defer { if !committed { cached = nil } }
        var records: [HistoryEntry]
        if event == nil || cached == nil || retention == .disabled {
            records = try store.load(retention: retention)
            if cached == nil {
                // A force quit can leave an audio attachment without a network result.
                for i in records.indices where records[i].status == .processing {
                    records[i].status = .failed
                }
            }
        } else { records = cached ?? [] }
        var files: [UUID:Data] = [:]
        if let event, retention != .disabled, event.apply(to: &records) {
            if case let .begin(entry, data?) = event { files[entry.id] = data }
            records = try store.save(records, retention: retention, audio: files)
        } else if cached == nil && records.contains(where: { $0.status == .failed && $0.attempts.isEmpty }) {
            records = try store.save(records, retention: retention)
        }
        committed = true
        cached = records
        return (records, store.sizeOnDisk)
    }

    func retryRequest(_ entry: HistoryEntry, mode: DictationMode, settings: DictationSettings) throws -> ProviderRequest {
        try HistoryPipeline.retryRequest(for: entry, wav: store.wav(for: entry.id), mode: mode, settings: settings)
    }

    func wav(_ id: UUID) throws -> Data { try store.wav(for: id) }
    func export(_ ids: [UUID], to folder: URL) throws {
        let records = (cached ?? []).filter { ids.contains($0.id) }
        guard !records.isEmpty, records.count == ids.count else { throw CocoaError(.fileNoSuchFile) }
        try store.export(records, to: folder)
    }
}

@MainActor public final class HistoryController {
    private let model: PreferencesModel
    private let worker: HistoryWorker
    private var last: Task<Void, Never>?
    private var retries = [UUID: Task<Void, Never>]()
    private var revision = 0
    private var pending = 0
    private var termination: (() -> Void)?
    private var expiryTask: Task<Void, Never>?
    public var busy: Bool { pending != 0 }

    public init(model: PreferencesModel, store: LocalHistory = LocalHistory()) {
        self.model = model
        worker = HistoryWorker(store)
        model.onDeleteHistory = { [weak self] id in
            self?.retries[id]?.cancel()
            self?.enqueue(.remove(id))
        }
        model.onClearHistory = { [weak self] in
            self?.retries.values.forEach { $0.cancel() }
            self?.enqueue(.clear)
        }
        model.onFlag = { [weak self] in self?.enqueue(.flag($0)) }
        model.onShowExport = { [weak model] in model?.exporting = true }
        model.audioData = { [worker] in try await worker.wav($0) }
        model.exportData = { [worker] in try await worker.export($0, to: $1) }
    }

    public func flush(_ completion: @escaping () -> Void) {
        if busy { termination = completion } else { completion() }
    }

    public func enqueue(_ event: HistoryEvent? = nil) {
        let retention = model.settings.historyRetention
        if retention == .disabled {
            guard event == nil else { return }
            model.history = []
            retries.values.forEach { $0.cancel() }
        }
        if event == nil { revision += 1 }
        let current = revision
        pending += 1
        // Task creation alone has no FIFO guarantee. Serialize submissions behind writes.
        last = Task { [weak self, previous = last, worker] in
            await previous?.value
            guard let self else { return }
            defer {
                pending -= 1
                if pending == 0 {
                    last = nil
                    termination?()
                    termination = nil
                }
            }
            do {
                let (entries, bytes) = try await worker.perform(event, retention: retention)
                guard current == revision else { return }
                model.history = entries
                model.storageBytes = bytes
                if event == nil { model.historyError = nil }
                for (id, task) in retries where !entries.contains(where: { $0.id == id }) { task.cancel() }
                scheduleExpiry()
            } catch {
                model.historyError = model.settings.interfaceLanguage.text(
                    "历史记录读写失败。请检查磁盘空间和本机加密服务。", "History unavailable. Check storage and device encryption.")
            }
        }
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        let seconds = model.settings.historyRetention.seconds
        guard seconds.isFinite, seconds > 0, let oldest = model.history.last else { return }
        let delay = max(1, oldest.date.timeIntervalSinceNow + seconds + 0.1)
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.enqueue()
        }
    }

    public func retry(_ id: UUID, using provider: any SpeechProvider, mode: DictationMode,
               key: @escaping () throws -> String?) {
        guard retries[id] == nil, let entry = model.history.first(where: { $0.id == id }),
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
                guard model.settings.historyRetention != .disabled, model.history.contains(where: { $0.id == id }) else { return }
                let log = Logger(subsystem: "com.jerryxin.voicedraft", category: "session")
                log.notice("retry history id=\(id.uuidString, privacy: .public) provider=\(provider.id.rawValue, privacy: .public) duration=\(request.audio.duration) speech=\(request.audio.hasSpeech)")
                let start = ProcessInfo.processInfo.systemUptime
                let attempt: HistoryAttempt
                do {
                    guard request.audio.hasSpeech else { throw DictationError.emptyAudio }
                    guard let credential = try key(), !credential.isEmpty else { throw DictationError.invalidCredential }
                    let result = try await provider.process(request, apiKey: credential)
                    attempt = HistoryPipeline.attempt(request, provider: provider.id, text: result, language: l)
                } catch {
                    attempt = HistoryPipeline.attempt(request, provider: provider.id, error: error, language: l)
                }
                guard !Task.isCancelled, model.history.contains(where: { $0.id == id }) else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                log.notice("retry finished model=\(attempt.models.first ?? "-", privacy: .public) status=\(attempt.status.rawValue, privacy: .public) terms=\(attempt.vocabularySent ?? 0)/\(request.vocabulary.count) ms=\(elapsed)")
                enqueue(.complete(id, attempt))
                await last?.value
                if !Task.isCancelled {
                    guard model.history.contains(where: { row in row.id == id && row.attempts.contains(where: { $0.id == attempt.id }) }) else {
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
