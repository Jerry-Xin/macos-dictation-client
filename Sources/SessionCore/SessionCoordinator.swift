import DictationContracts
import Foundation

@MainActor public final class SessionCoordinator {
    private struct Session {
        let id = UUID()
        let settings: DictationSettings
        let anchor: FocusAnchor?
        var audio: AudioRecording?
    }

    private let recorder: any AudioRecorder
    private let target: any TextTargeting
    private let providers: [ProviderID: any SpeechProvider]
    private let keyForProvider: (ProviderID) throws -> String?
    private let maximumDuration: TimeInterval
    private var session: Session?
    private var task: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    public private(set) var snapshot = SessionSnapshot() {
        didSet { onChange?(snapshot) }
    }
    public var onChange: ((SessionSnapshot) -> Void)?

    public init(
        recorder: any AudioRecorder,
        target: any TextTargeting,
        providers: [any SpeechProvider],
        maximumDuration: TimeInterval = 120,
        keyForProvider: @escaping (ProviderID) throws -> String?
    ) {
        self.recorder = recorder
        self.target = target
        self.providers = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0) })
        self.maximumDuration = maximumDuration
        self.keyForProvider = keyForProvider
    }

    public func toggle(settings: DictationSettings) {
        switch snapshot.phase {
        case .recording: stop()
        case .processing, .delivering: return
        case .idle, .preview, .failed: start(settings: settings)
        }
    }

    public func cancel() {
        if snapshot.phase == .delivering { return }
        clearSession()
        snapshot = SessionSnapshot()
    }

    public func retry() {
        guard snapshot.phase == .failed, snapshot.canRetry,
              let session, let audio = session.audio else { return }
        process(session, audio: audio)
    }

    public func confirmReplacement() {
        guard snapshot.phase == .preview, snapshot.canReplace, let session,
              let anchor = session.anchor, let result = snapshot.result else { return }
        snapshot = SessionSnapshot(phase: .delivering, message: "正在校验选区…", result: result)
        task = Task { [weak self] in
            guard let self else { return }
            let delivery = await target.deliver(result, to: anchor, replaceSelection: true)
            guard self.session?.id == session.id else { return }
            finishDelivery(delivery, text: result, replacing: true)
        }
    }

    private func start(settings: DictationSettings) {
        clearSession()
        do {
            guard let key = try keyForProvider(settings.provider), !key.isEmpty else {
                snapshot = SessionSnapshot(phase: .failed, message: "请先在设置中保存 \(settings.provider.title) API Key。")
                return
            }
            let includesSelection = settings.mode == .rewrite || (settings.mode == .ask && settings.useSelectionForAsk)
            let anchor = target.capture(includeSelection: includesSelection)
            if anchor?.isProtected == true {
                if let anchor { target.discard(anchor) }
                snapshot = SessionSnapshot(phase: .failed, message: "当前输入框处于受保护状态。")
                return
            }
            if settings.mode == .rewrite, anchor?.selectedText?.isEmpty != false {
                if let anchor { target.discard(anchor) }
                snapshot = SessionSnapshot(phase: .failed, message: "请先选中一段可以读取的文字（最多 4,000 字符）。")
                return
            }
            session = Session(settings: settings, anchor: anchor)
            try recorder.start()
            snapshot = SessionSnapshot(phase: .recording, message: "\(settings.mode.title) · \(settings.provider.title)")
            startTimer(for: maximumDuration) { $0.stop() }
        } catch {
            clearSession()
            snapshot = SessionSnapshot(phase: .failed, message: error.localizedDescription)
        }
    }

    private func stop() {
        guard snapshot.phase == .recording, var session else { return }
        timer?.cancel()
        do {
            let audio = try recorder.stop()
            guard audio.hasSpeech else { throw DictationError.emptyAudio }
            session.audio = audio
            self.session = session
            process(session, audio: audio)
        } catch {
            clearSession()
            snapshot = SessionSnapshot(phase: .failed, message: error.localizedDescription)
        }
    }

    private func process(_ session: Session, audio: AudioRecording) {
        timer?.cancel()
        do {
            let settings = session.settings
            guard let provider = providers[settings.provider] else { throw DictationError.unsupportedMode }
            guard let key = try keyForProvider(settings.provider), !key.isEmpty else {
                throw DictationError.invalidCredential
            }
            let style = settings.style.trimmingCharacters(in: .whitespacesAndNewlines)
            let request = ProviderRequest(
                audio: audio, mode: settings.mode, vocabulary: settings.vocabulary,
                targetLanguage: settings.targetLanguage, selectedText: session.anchor?.selectedText,
                style: style.isEmpty ? nil : style
            )
            snapshot = SessionSnapshot(phase: .processing, message: "\(settings.provider.title) 正在处理…")
            task = Task { [weak self] in
                do {
                    let text = try await provider.process(request, apiKey: key)
                    guard let self, !Task.isCancelled, self.session?.id == session.id else { return }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { throw DictationError.invalidResponse }
                    self.session?.audio = nil
                    await deliver(trimmed, from: session)
                } catch {
                    guard let self, !Task.isCancelled, self.session?.id == session.id else { return }
                    recoverableFailure(error)
                }
            }
        } catch {
            recoverableFailure(error)
        }
    }

    private func deliver(_ text: String, from session: Session) async {
        let settings = session.settings
        if settings.mode == .rewrite {
            snapshot = SessionSnapshot(
                phase: .preview, message: "校对后替换原选区",
                result: text, sourceText: session.anchor?.selectedText,
                canReplace: session.anchor?.isEditable == true
            )
            return
        }
        guard settings.autoPaste, settings.mode != .ask, let anchor = session.anchor, anchor.isEditable else {
            releaseAnchor()
            snapshot = SessionSnapshot(phase: .preview, message: "成稿已就绪", result: text)
            return
        }
        snapshot = SessionSnapshot(phase: .delivering, message: "正在校验输入位置…", result: text)
        let result = await target.deliver(text, to: anchor, replaceSelection: false)
        guard self.session?.id == session.id else { return }
        finishDelivery(result, text: text, replacing: false)
    }

    private func finishDelivery(_ delivery: DeliveryResult, text: String, replacing: Bool) {
        releaseAnchor()
        switch delivery {
        case .inserted:
            snapshot = SessionSnapshot(message: replacing ? "已替换原选区" : "已粘贴", result: text)
        case .previewRequired:
            snapshot = SessionSnapshot(phase: .preview, message: "目标已变化或无法安全写入，请手动复制。", result: text)
        case .unknown:
            snapshot = SessionSnapshot(phase: .preview, message: "粘贴结果未确认，请先检查目标字段。", result: text)
        }
    }

    private func recoverableFailure(_ error: Error) {
        snapshot = SessionSnapshot(phase: .failed, message: error.localizedDescription, canRetry: session?.audio != nil)
        startTimer(for: 120) {
            $0.releaseAnchor()
            $0.snapshot.canRetry = false
        }
    }

    private func startTimer(for seconds: TimeInterval, operation: @escaping @MainActor (SessionCoordinator) -> Void) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            if let self, !Task.isCancelled { operation(self) }
        }
    }

    private func releaseAnchor() {
        if let anchor = session?.anchor { target.discard(anchor) }
        session = nil
    }

    private func clearSession() {
        task?.cancel()
        timer?.cancel()
        task = nil
        timer = nil
        recorder.cancel()
        releaseAnchor()
    }
}
