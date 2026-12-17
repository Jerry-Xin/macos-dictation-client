// Only compiled by build-qa-host.sh. No production app delegate, credentials,
// hardware recording, system hotkeys, writeback or network clients.
import AppKit
import AppUI
import Combine
@testable import MacIntegration
import CryptoKit
import DictationContracts
import Foundation
import SessionCore
import SwiftUI
@testable import LocalData

private struct OfflineCorrection: CorrectionProvider {
    let id: ProviderID
    func identify(_ edit: CorrectionEdit, model: String, apiKey: String, timeoutSeconds: Int) async throws -> String? {
        // Exercise the production retry and local fallback without a real key or connection.
        throw DictationError.requestTimedOut
    }
}

private struct FixtureProvider: SpeechProvider {
    let id: ProviderID
    let response: String

    func process(_ request: ProviderRequest, apiKey: String) async throws -> String {
        guard apiKey == "fixture", request.selectedText == nil else { throw DictationError.invalidRequest }
        try await Task.sleep(for: .milliseconds(800))
        request.trace.record(request.route(for: id).modelID)
        if !request.audio.wav.dropFirst(44).contains(where: { $0 != 0 }) { throw DictationError.noTranscript }
        return response
    }
}

private struct Fixtures {
    let folder: URL
    let store: LocalHistory
    var preferences: URL { folder.appendingPathComponent("test-settings.json") }

    init() throws {
        guard Bundle.main.bundleIdentifier == "com.jerryxin.heytype.qa",
              let label = Bundle.main.infoDictionary?["FixtureID"] as? String,
              let id = UUID(uuidString: label) else { throw CocoaError(.fileReadCorruptFile) }
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("HeyType-QA-" + id.uuidString)
        let device = DeviceAgreement { saved, peer in
            // Disposable software key for the QA database only.
            let key = try saved.map { try P256.KeyAgreement.PrivateKey(rawRepresentation: $0) }
                ?? P256.KeyAgreement.PrivateKey()
            return (key.rawRepresentation, try key.sharedSecretFromKeyAgreement(with: peer))
        }
        store = LocalHistory(fileURL: folder.appendingPathComponent("history.json"), device: device)
    }

    func loadOrSeed() throws -> DictationSettings {
        if FileManager.default.fileExists(atPath: preferences.path) {
            return try JSONDecoder().decode(DictationSettings.self, from: Data(contentsOf: preferences))
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        var settings = DictationSettings()
        // Seed an existing user with permanent history so the 31-day row
        // is visible until the tester deliberately shortens retention.
        settings.historyRetention = .forever
        settings.followsProvider = true
        settings.vocabulary = ["Claude", "OCTO", "青松站"] + (4...24).map { String(format: "样词%02d", $0) }
        for (index, term) in settings.vocabulary.enumerated() where term != "青松站" {
            settings.termSources[term] = index.isMultiple(of: 2) ? "auto" : "manual"
        }
        let a = try Self.audio("A", seconds: 4)
        let b = try Self.audio("B", seconds: 3)
        let silence = try Self.audio("S", seconds: 3)
        var rows = [HistoryEntry]()
        var audio = [UUID: Data]()
        let now = Date()

        @discardableResult
        func append(_ age: TimeInterval, _ text: String, _ data: Data?, _ mode: DictationMode = .dictate,
                    provider: ProviderID = .google, language: String? = "zh", status: HistoryStatus = .success,
                    transcript: String? = nil, error: String? = nil) -> UUID {
            let start = now.addingTimeInterval(-age)
            let seconds = data.map { Double($0.count - 44) / 32_000 } ?? 3
            var row = HistoryEntry(date: start, mode: mode, provider: provider, appName: "QA Editor",
                                   text: text, audioDuration: seconds, status: status, requiresSelection: mode == .rewrite)
            if let data {
                // Simulate saved history from a pre-upgrade installation.
                let models = provider == .openAI
                    ? [mode == .verbatim ? "gpt-transcribe" : "gpt-audio-1.5"]
                    : (transcript == nil ? ["gemini-transcribe-1"] : ["gemini-transcribe-1", "gemini-3.5-flash-lite"])
                var attempt = HistoryAttempt(provider: provider, mode: mode, language: language,
                                             target: "English", models: status == .silent ? [] : models, text: text,
                                             transcript: transcript, error: error, status: status)
                attempt.date = start
                row.append(attempt)
                audio[row.id] = data
            }
            rows.append(row)
            return row.id
        }

        let first = append(70, "请查一下 Cloud Code", a, provider: .openAI)
        var retry = HistoryAttempt(provider: .google, mode: .dictate, language: "zh",
                                   models: ["gemini-transcribe-1"], text: "请查询 Cloud Code")
        retry.date = now.addingTimeInterval(-30)
        rows[0].append(retry)
        rows[0].delivery = "inserted"
        var submission = HistorySubmission(entryIDs: [first], text: "请查一下 Claude Code", action: "search")
        submission.learning = "added"
        submission.correctionModel = "gpt-6-luna"
        rows[0].submission = submission
        append(140, "", b, status: .failed, error: "网络连接失败。")
        append(210, "", silence, status: .silent)
        let unchanged = append(280, "周五下午开会", b, .verbatim, provider: .openAI)
        rows[3].submission = HistorySubmission(entryIDs: [unchanged], text: rows[3].text, action: "enter")
        append(350, "Meeting on Friday afternoon.", b, .translate, transcript: "周五下午开会")
        append(420, "", b, status: .empty)
        append(490, "旧版纯文字样本", nil)
        append(560, "请于周五下午参加会议。", b, .rewrite, transcript: "请改得正式一点")
        append(630, "Friday afternoon is available.", b, .ask, provider: .openAI, language: nil)
        append(700, String(repeating: "仅供本地测试的长稿。请检查换行和详情展开。", count: 9), b, language: nil)
        let ids = [append(93_000, "请查 Cloud", a), append(92_940, " Code", a), append(92_880, " Code", a)]
        HistoryEvent.submission(.init(entryIDs: ids, text: "请查 Claude Code", action: "send")).apply(to: &rows)
        append(2 * 86_400, "两天前的模拟输入", b)
        append(8 * 86_400, "八天前的模拟输入", b)
        append(31 * 86_400, "三十一天前的模拟输入", a)
        let missed = append(40, "看，周兮林是本次演示的负责人。", nil)
        var pair = HistorySubmission(entryIDs: [missed], text: "邵熙琳是本次演示的负责人。", action: "enter")
        pair.learning = "requestFailed"
        pair.correctionModel = "gemini-3.8-flash"
        rows[rows.count - 1].submission = pair
        for i in 1...401 {
            append(3 * 86_400 + Double(i), String(format: "分页样本 %03d", i), nil)
        }
        let saved = try store.save(rows, retention: settings.historyRetention, audio: audio)
        guard saved.count == rows.count else { throw CocoaError(.fileWriteUnknown) }
        for (id, expected) in audio {
            guard try store.wav(for: id) == expected else { throw CocoaError(.fileReadCorruptFile) }
        }
        try JSONEncoder().encode(settings).write(to: preferences, options: .atomic)
        return settings
    }

    private static func audio(_ label: String, seconds: Int) throws -> Data {
        var pcm = Data(count: seconds * 32_000)
        if let resource = Bundle.main.url(forResource: label, withExtension: "pcm") {
            let sample = try Data(contentsOf: resource)
            pcm.replaceSubrange(0..<min(sample.count, pcm.count), with: sample)
        } else if label != "S" {
            // Short, low-level, non-musical clicks if no local speech voice is installed.
            for offset in stride(from: 3200, to: pcm.count - 320, by: label == "A" ? 16_000 : 24_000) {
                for i in 0..<80 {
                    let value = Int16((80 - i) * 32 * (i.isMultiple(of: 2) ? 1 : -1))
                    pcm[offset + 2 * i] = UInt8(truncatingIfNeeded: value)
                    pcm[offset + 2 * i + 1] = UInt8(truncatingIfNeeded: value >> 8)
                }
            }
        }
        return HistoryAudio.header(pcmBytes: pcm.count) + pcm
    }
}

@MainActor
private final class QAHost: NSObject, NSApplicationDelegate {
    private let model: PreferencesModel
    private let history: HistoryController
    private lazy var learning = CorrectionController(model: model, history: history,
        learner: CorrectionLearner(providers: ProviderID.allCases.map { OfflineCorrection(id: $0) }),
        loadKey: { _ in "fixture" })
    private let settingsURL: URL
    private var window: NSWindow?
    private var pageObservation: AnyCancellable?
    private var retention: HistoryRetention

    init(fixtures: Fixtures, settings: DictationSettings) {
        let model = PreferencesModel(settings: settings)
        self.model = model
        self.history = HistoryController(model: model, store: fixtures.store)
        self.settingsURL = fixtures.preferences
        self.retention = settings.historyRetention
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = learning
        model.microphonePermission = .allowed
        if CommandLine.arguments.contains("--qa-accessibility") {
            // Simulate a removed entry without changing the Mac's actual permissions.
            model.settingsPage = .general
            model.accessibilityPermission = .request
            model.onRequestAccessibility = { [weak model] in
                guard let model else { return }
                model.accessibilityPermission.perform(request: {
                    model.accessibilityPermission = .accessibility(trusted: false, requested: true)
                }, openSettings: {})
            }
        } else {
            model.accessibilityPermission = .allowed
        }
        model.availableMicrophones = [.init(id: "qa1", name: "QA 麦克风 A"), .init(id: "qa2", name: "QA 麦克风 B")]
        model.configuredProviders = Set(ProviderID.allCases.filter { $0 != .qwen })
        model.inputLevel = 0.45
        model.onCheckUpdates = { [weak self] in self?.model.updateMessage = "QA · 已模拟离线状态" }
        // Simulate only presence in memory. Never use a vault or send a credential.
        model.onSaveKey = { [weak self] value, id in
            guard let self else { return false }
            guard value == "fixture-key" else {
                model.credentialMessage = "QA · 模拟保存失败"
                return false
            }
            model.configuredProviders.insert(id)
            model.credentialMessage = nil
            return true
        }
        model.onRemoveKey = { [weak self] id in self?.model.configuredProviders.remove(id) }
        model.onSetLoginEnabled = { [weak self] in self?.model.loginEnabled = $0 }
        model.onStartMode = { [weak self] _ in self?.model.page = .history }
        model.onTestWriteback = { [weak self] in self?.exerciseFocusGap() }
        model.onRetryHistory = { [weak self] id, provider, mode in
            guard let self, let row = model.history.first(where: { $0.id == id }) else { return }
            let text = row.text.contains("Cloud") ? "请查询 Cloud Code" : "周五下午开会"
            history.retry(id, using: FixtureProvider(id: provider, response: text), mode: mode) { "fixture" }
        }
        model.onSettingsChange = { [weak self] settings in self?.apply(settings) }
        apply(model.settings)
        history.enqueue()
        let menu = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "设置…", action: #selector(settings), keyEquivalent: ",").target = self
        app.addItem(withTitle: "退出 HeyType QA", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem(); appItem.submenu = app; menu.addItem(appItem)
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem(); editItem.submenu = edit; menu.addItem(editItem)
        NSApp.mainMenu = menu

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 805, height: 605),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        pageObservation = model.$history.map { $0.count }.removeDuplicates().sink { [weak window] count in
            window?.title = "HeyType QA · 隔离样本 · 已载入 \(count) 条"
        }
        window.titlebarAppearsTransparent = true
        window.contentMinSize = NSSize(width: 735, height: 530)
        window.isReleasedWhenClosed = false
        model.window = window
        window.contentView = NSHostingView(rootView: PreferencesView(model: model))
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    // An in-memory editor exercises focus recovery and submission with the same
    // observer and learning controller as the signed app, without global input.
    private func exerciseFocusGap() {
        let text = "林晓琳是本次演示的联系人。"
        let row = HistoryEntry(mode: .dictate, provider: .google, appName: "QA Editor", text: text, audioDuration: 2)
        guard let span = DictatedCorrectionSpan(inserting: text, into: "", at: 0) else { return }
        history.enqueue(.begin(row, nil))
        var sample = CorrectionEditorRead(text: text)
        var sameWindow = true
        model.writebackTestMessage = "QA · 未确认提交"
        let observer = MacCorrectionObservation(group: ObservedDictation(insertion: span, id: row.id),
            observationSeconds: 60, delayedInsertion: nil, canRead: { true },
            readDraft: { _ in sample }, readSubmittedDraft: { sample }, submitButtonAtPoint: { _ in nil },
            keyboardSearch: false, readPageState: { _ in (sameWindow, nil) },
            onSubmission: { [weak self] before, after, ids, action in
                self?.model.writebackTestMessage = "QA · 已跨窗口恢复焦点并确认提交"
                self?.learning.submitted(original: before, edited: after, ids: ids, action: action)
            }, onEnd: { _ in }, startedAt: 0)
        observer.sample(at: 0)
        sameWindow = false
        sample = CorrectionEditorRead(failure: .differentApplication)
        observer.sample(at: 2.0)
        observer.handle(.edit, at: 5.0)
        observer.handle(.enter, at: 6.0)
        sameWindow = true
        sample = CorrectionEditorRead(text: text)
        observer.sample(at: 18.0)
        sample = CorrectionEditorRead(text: "林晓霖是本次演示的联系人。")
        observer.handle(.edit, at: 19.0)
        observer.sample(at: 19.2)
        observer.handle(.enter, at: 19.5)
        sample = CorrectionEditorRead(text: "Queue a message...", caretAtStart: true)
        observer.sample(at: 19.65)
    }

    @objc private func settings() { model.settingsPage = .general }

    private func apply(_ value: DictationSettings) {
        try? JSONEncoder().encode(value).write(to: settingsURL, options: .atomic)
        if retention != value.historyRetention {
            retention = value.historyRetention
            history.enqueue()
        }
        switch value.appearance {
        case .system: NSApp.appearance = nil
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard history.busy else { return .terminateNow }
        history.flush { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

@main
private enum Runner {
    @MainActor static func main() throws {
        let files = try Fixtures()
        let settings = try files.loadOrSeed()
        if CommandLine.arguments.contains("--verify-fixtures") {
            let rows = try files.store.load(retention: settings.historyRetention)
            guard settings.vocabulary.count == 24, rows.count == 418, rows.filter(\.hasAudio).count == 15,
                  rows.filter({ $0.submission?.entryIDs.count == 3 }).count == 3,
                  Set(rows.map(\.mode)).count == 5 else { throw CocoaError(.fileReadCorruptFile) }
            print("Verified QA fixtures: 24 terms, 418 entries, 15 audio files, 5 modes. Data: " + files.folder.path)
            return
        }
        let app = NSApplication.shared
        let host = QAHost(fixtures: files, settings: settings)
        app.setActivationPolicy(.regular)
        app.delegate = host
        withExtendedLifetime(host) { app.run() }
    }
}
