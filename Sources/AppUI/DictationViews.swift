import Combine
import DictationContracts
import Foundation
import HeyTypeCloud
import MacIntegration
import SwiftUI

@MainActor public final class PreferencesModel: ObservableObject {
    // Transient panels also emit willClose. Only dismiss drafts and pending
    // confirmations when their own workspace closes.
    public weak var window: NSWindow?

    static func closesWorkspace(_ notification: Notification, owner: AnyObject?) -> Bool {
        guard let owner else { return false }
        return notification.name == NSWindow.willCloseNotification && notification.object as AnyObject? === owner
    }

    @Published public var settings: DictationSettings {
        didSet {
            guard !suppressSettingsCallback else { return }
            onSettingsChange(settings)
        }
    }
    public let cloud: CloudAccountModel
    public let dictionary: DictionaryStore
    public let snippets: SnippetsStore
    @Published public internal(set) var dictionaryEntries: [DictionaryEntry] = []
    @Published public internal(set) var snippetEntries: [SnippetEntry] = []
    private var cloudCancellable: AnyCancellable?
    private var dictionaryObserver: UUID?
    private var snippetsObserver: UUID?
    private var suppressSettingsCallback = false
    @Published public var microphonePermission: PermissionStep = .request
    @Published public var accessibilityPermission: PermissionStep = .request
    public var microphoneAllowed: Bool { microphonePermission == .allowed }
    public var accessibilityAllowed: Bool { accessibilityPermission == .allowed }
    @Published public var shortcutBlockingIssue: MacShortcutBlockingIssue?
    @Published public var shortcutTapHealthy = false
    @Published public var shortcutSignalProbeActive = false
    @Published public var shortcutSignalProbeMessage: String?
    @Published public var shortcutSignalProbeIsWarning = false
    @Published public var writebackTestMessage: String?
    @Published public var writebackTestRunning = false
    @Published public var configuredProviders = Set<ProviderID>()
    @Published public var credentialMessage: String?
    @Published public var testingConnection = false
    @Published public var connectionTestMessage: String?
    @Published public var connectionTestSucceeded = false
    @Published public var correctionStatus: String?
    @Published var learningIDs = Set<UUID>()
    var onRelearn: (UUID) -> Void = { _ in }
    var cancelHistoryLearning: (UUID?) -> Void = { _ in }

    @Published public var availableMicrophones: [MicrophoneDevice] = []
    @Published public var inputLevel: Double = 0
    @Published public var loginEnabled = false
    @Published public var loginMessage: String?
    @Published public var history: [HistoryEntry] = []
    @Published var historyIndex: [HistorySummary] = []
    @Published var hasMoreHistory = false
    @Published var loadingHistory = false
    var onBrowseHistory: (HistoryQuery?) -> Void = { _ in }
    var onMoreHistory: () -> Void = {}
    var historyRecords: ([UUID]) async throws -> [HistoryEntry] = { _ in [] }
    var matchHistory: ([UUID], String) async throws -> [UUID] = { _, _ in [] }
    @Published public var historyError: String?
    @Published public var page: WorkspacePage = .home

    @Published public var settingsPage: WorkspacePage?
    @Published public var addingTerm = false
    @Published public var storageBytes: Int64 = 0
    @Published public var offlineCacheBytes: Int64 = 0
    @Published public var zipformerState: ZipformerPackState = .notInstalled
    @Published public var updateMessage: String?
    @Published public var checkingUpdates = false
    @Published public var exporting = false
    @Published public var retrying = Set<UUID>()
    @Published public var notice: String?
    public var onStartMode: (DictationMode) -> Void = { _ in }
    public var onCheckUpdates: () -> Void = {}
    public var onClearHistory: () -> Void = {}
    public var onRebuildHistory: () -> Void = {}
    public var onClearOfflineCache: () -> Void = {}
    public var onDownloadZipformer: () -> Void = {}
    public var onCancelZipformerDownload: () -> Void = {}
    public var onDeleteZipformer: () -> Void = {}
    public var onShowExport: () -> Void = {}
    public var onFlag: (UUID) -> Void = { _ in }
    public var onRetryHistory: (UUID, ProviderID, DictationMode) -> Void = { _, _, _ in }
    public var onRetryHistoryCloud: ((UUID, DictationMode) -> Void)?
    public var onRetryHistoryOffline: ((UUID, DictationMode) -> Void)?
    public var onRetryHistoryZipformer: ((UUID, DictationMode) -> Void)?
    public var audioData: (UUID) async throws -> Data = { _ in throw CocoaError(.fileNoSuchFile) }
    public var exportData: ([UUID], URL) async throws -> Void = { _, _ in }

    public var onCaptureShortcut: (Bool) -> Void = { _ in }
    public var onSetLoginEnabled: (Bool) -> Void = { _ in }
    public var onDeleteHistory: (UUID) -> Void = { _ in }
    public var onSaveKey: (String, ProviderID) -> Bool = { _, _ in false }
    public var onRemoveKey: (ProviderID) -> Void = { _ in }
    public var onTestConnection: (ProviderID) -> Void = { _ in }
    public var onOpenCommandBar: () -> Void = {}
    public var onRequestMicrophone: () -> Void = {}
    public var onRequestAccessibility: () -> Void = {}
    public var onOpenAccessibilitySettings: () -> Void = {}
    public var onOpenInputMonitoringSettings: () -> Void = {}
    public var onOpenApplicationsFolder: () -> Void = {}
    public var onActivateProcess: (Int32) -> Void = { _ in }
    public var onRetryShortcutMonitor: () -> Void = {}
    public var onToggleShortcutSignalProbe: () -> Void = {}
    public var onStopShortcutSignalProbe: () -> Void = {}
    public var onTestWriteback: () -> Void = {}
    public var onSettingsChange: (DictationSettings) -> Void = { _ in }

    public init(
        settings: DictationSettings,
        localDevice: UUID = UUID(),
        dictionary: DictionaryStore? = nil,
        snippets: SnippetsStore? = nil
    ) {
        let store = dictionary ?? DictionaryStore(
            url: FileManager.default.temporaryDirectory
                .appendingPathComponent("heytype-dict-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("terms.json"),
            deviceID: localDevice
        )
        let snippetsStore = snippets ?? SnippetsStore(
            url: FileManager.default.temporaryDirectory
                .appendingPathComponent("heytype-snippets-\(UUID().uuidString)", isDirectory: true)
                .appendingPathComponent("snippets.json"),
            deviceID: store.deviceID
        )
        var initial = settings
        if store.migrate(from: initial) {
            store.project(into: &initial)
        }
        self.settings = initial
        self.cloud = CloudAccountModel(localDevice: store.deviceID)
        self.dictionary = store
        self.snippets = snippetsStore
        self.dictionaryEntries = store.entries
        self.snippetEntries = snippetsStore.entries
        self.cloudCancellable = cloud.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        self.dictionaryObserver = store.observe { [weak self] in
            Task { @MainActor in self?.syncDictionaryFromStore() }
        }
        self.snippetsObserver = snippetsStore.observe { [weak self] in
            Task { @MainActor in self?.syncSnippetsFromStore() }
        }
    }

    public func syncSnippetsFromStore() {
        let current = snippets.entries
        if snippetEntries != current {
            snippetEntries = current
        }
    }

    /// Synchronously refreshes `dictionaryEntries` and projects `DictionaryStore` back into `settings`.
    public func syncDictionaryFromStore() {
        let current = dictionary.entries
        if dictionaryEntries != current { dictionaryEntries = current }
        var projected = settings
        dictionary.project(into: &projected)
        if projected.vocabulary != settings.vocabulary ||
            projected.termSources != settings.termSources ||
            projected.termTimestamps != settings.termTimestamps {
            settings = projected
        }
    }
}

public struct SessionPanelView: View {
    public static let width: CGFloat = 344

    let snapshot: SessionSnapshot
    let language: InterfaceLanguage
    let onClose: () -> Void
    let onCopy: () -> Void
    let onReplace: () -> Void
    let onRetry: () -> Void
    let onRequestAccessibility: () -> Void
    let onHeightChange: (CGFloat) -> Void

    public init(
        snapshot: SessionSnapshot, language: InterfaceLanguage = .chinese, onClose: @escaping () -> Void,
        onCopy: @escaping () -> Void, onReplace: @escaping () -> Void, onRetry: @escaping () -> Void,
        onRequestAccessibility: @escaping () -> Void = {},
        onHeightChange: @escaping (CGFloat) -> Void = { _ in }
    ) {
        self.snapshot = snapshot
        self.language = language
        self.onClose = onClose
        self.onCopy = onCopy
        self.onReplace = onReplace
        self.onRetry = onRetry
        self.onRequestAccessibility = onRequestAccessibility
        self.onHeightChange = onHeightChange
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let source = snapshot.sourceText {
                DisclosureGroup(language.text("查看原选区", "Show original selection")) {
                    textPreview(source, maxHeight: 80, tint: HUDStyle.secondaryText)
                        .padding(.top, 5)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HUDStyle.secondaryText)
                .tint(HUDStyle.secondaryText)
            }
            if let result = snapshot.result {
                textPreview(result, maxHeight: 144, tint: HUDStyle.primaryText)
                    .padding(8)
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            }
            if snapshot.needsAccessibility || snapshot.canRetry || snapshot.canReplace || snapshot.result != nil {
                actions
            }
        }
        .padding(9)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(HUDSurface())
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: PanelHeightKey.self, value: geometry.size.height)
            }
        }
        .onPreferenceChange(PanelHeightKey.self, perform: onHeightChange)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: snapshot.phase == .failed ? "exclamationmark.circle" : "text.alignleft")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(snapshot.phase == .failed ? HUDStyle.warning : HUDStyle.accent)
                .frame(width: 16, height: 28)
                .accessibilityHidden(true)

            Text(snapshot.message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HUDStyle.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 6)

            Spacer(minLength: 0)
            HUDIconButton(icon: "xmark", title: language.text("关闭", "Close"), action: onClose)
        }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            if snapshot.needsAccessibility {
                HUDActionButton(
                    language.text("开启辅助功能", "Grant Accessibility"),
                    emphasized: true, action: onRequestAccessibility
                )
            }
            if snapshot.canRetry {
                HUDActionButton(language.text("重试", "Retry"), emphasized: true, action: onRetry)
            }
            if snapshot.canReplace {
                HUDActionButton(language.text("替换原选区", "Replace selection"), emphasized: true, action: onReplace)
            }
            if snapshot.result != nil {
                HUDActionButton(language.text("复制", "Copy"), action: onCopy)
            }
        }
    }

    private func textPreview(_ text: String, maxHeight: CGFloat, tint: Color) -> some View {
        let content = Text(text)
            .font(.system(size: 12))
            .foregroundStyle(tint)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        return ViewThatFits(in: .vertical) {
            content
            ScrollView { content }.frame(height: maxHeight)
        }
        .frame(maxHeight: maxHeight)
    }
}

private struct PanelHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
