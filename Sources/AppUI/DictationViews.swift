import DictationContracts
import SwiftUI

@MainActor public final class PreferencesModel: ObservableObject {
    @Published public var settings: DictationSettings {
        didSet { onSettingsChange(settings) }
    }
    @Published public var microphoneAllowed = false
    @Published public var accessibilityAllowed = false
    @Published public var writebackTestMessage: String?
    @Published public var writebackTestRunning = false
    @Published public var configuredProviders = Set<ProviderID>()
    @Published public var credentialMessage: String?

    @Published public var availableMicrophones: [MicrophoneDevice] = []
    @Published public var inputLevel: Double = 0
    @Published public var loginEnabled = false
    @Published public var loginMessage: String?
    @Published public var history: [HistoryEntry] = []
    @Published public var historyError: String?
    @Published public var page: WorkspacePage = .home

    public var onCaptureShortcut: (Bool) -> Void = { _ in }
    public var onSetLoginEnabled: (Bool) -> Void = { _ in }
    public var onDeleteHistory: (UUID) -> Void = { _ in }
    public var onSaveKey: (String, ProviderID) -> Bool = { _, _ in false }
    public var onRemoveKey: (ProviderID) -> Void = { _ in }
    public var onRequestMicrophone: () -> Void = {}
    public var onRequestAccessibility: () -> Void = {}
    public var onTestWriteback: () -> Void = {}
    public var onSettingsChange: (DictationSettings) -> Void = { _ in }

    public init(settings: DictationSettings) {
        self.settings = settings
    }
}

public struct SessionPanelView: View {
    let snapshot: SessionSnapshot
    let language: InterfaceLanguage
    let onStop: () -> Void
    let onClose: () -> Void
    let onCopy: () -> Void
    let onReplace: () -> Void
    let onRetry: () -> Void
    let onRequestAccessibility: () -> Void

    public init(
        snapshot: SessionSnapshot, language: InterfaceLanguage = .chinese, onStop: @escaping () -> Void, onClose: @escaping () -> Void,
        onCopy: @escaping () -> Void, onReplace: @escaping () -> Void, onRetry: @escaping () -> Void,
        onRequestAccessibility: @escaping () -> Void = {}
    ) {
        self.snapshot = snapshot
        self.language = language
        self.onStop = onStop
        self.onClose = onClose
        self.onCopy = onCopy
        self.onReplace = onReplace
        self.onRetry = onRetry
        self.onRequestAccessibility = onRequestAccessibility
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 9) {
                indicator
                Text(snapshot.message)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if snapshot.phase != .delivering {
                    Button(action: onClose) { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(language.text("关闭", "Close"))
                }
            }
            if let source = snapshot.sourceText {
                DisclosureGroup(language.text("查看原选区", "Show original selection")) {
                    ScrollView { Text(source).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 95)
                }
            }
            if let result = snapshot.result, snapshot.phase != .delivering {
                ScrollView {
                    Text(result)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 55, maxHeight: 170)
            }
            HStack {
                if snapshot.phase == .recording {
                    Button(language.text("停止", "Stop"), action: onStop).buttonStyle(.borderedProminent)
                }
                if snapshot.needsAccessibility {
                    Button(language.text("开启辅助功能", "Grant Accessibility"), action: onRequestAccessibility)
                        .buttonStyle(.borderedProminent)
                }
                if snapshot.canRetry { Button(language.text("重试", "Retry"), action: onRetry).buttonStyle(.borderedProminent) }
                if snapshot.canReplace { Button(language.text("替换原选区", "Replace selection"), action: onReplace).buttonStyle(.borderedProminent) }
                if snapshot.result != nil && snapshot.phase != .delivering {
                    Button(language.text("复制", "Copy"), action: onCopy).buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .frame(width: 360)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
    }

    @ViewBuilder private var indicator: some View {
        if snapshot.phase == .processing || snapshot.phase == .delivering {
            ProgressView().controlSize(.small)
        } else {
            Image(systemName: snapshot.phase == .recording ? "mic.fill" : "waveform")
                .foregroundStyle(snapshot.phase == .recording ? .red : .accentColor)
        }
    }
}
