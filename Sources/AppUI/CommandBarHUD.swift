import AppKit
import DictationContracts
import HeyTypeCloud
import MacIntegration
import SwiftUI

@MainActor
public final class CommandBarController: ObservableObject {
    public enum Phase: Equatable {
        case idle
        case running
        case ready
        case failed(String)
    }

    public enum QuickChip: String, CaseIterable, Identifiable {
        case politeWork
        case concise
        case translateToggle
        case fixTypo
        case organizePoints
        case organizeTodo

        public var id: String { rawValue }

        public func title(_ l: InterfaceLanguage) -> String {
            switch self {
            case .politeWork: l.text("职场得体", "Professional")
            case .concise: l.text("精简", "Shorten")
            case .translateToggle: l.text("中英互译", "Translate")
            case .fixTypo: l.text("纠错", "Fix typos")
            case .organizePoints: l.text("提炼要点", "Key points")
            case .organizeTodo: l.text("转待办", "To-do")
            }
        }

        public var preset: TextPreset? {
            switch self {
            case .politeWork: .politeWork
            case .concise: .concise
            case .translateToggle: nil
            case .fixTypo: .fixTypo
            case .organizePoints: .organizePoints
            case .organizeTodo: .organizeTodo
            }
        }
    }

    public typealias Runner = @MainActor (
        TextTaskRequest,
        @escaping @Sendable (String) -> Void
    ) async throws -> String

    @Published public var query = ""
    @Published public private(set) var previewText = ""
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var isOpen = false
    @Published public private(set) var capturedAnchor: FocusAnchor?
    @Published public private(set) var activeChip: QuickChip?

    private let textTarget: any TextTargeting
    private let settingsProvider: () -> DictationSettings
    private let snippetsProvider: () -> [SnippetEntry]
    private let isAvailableProvider: () -> Bool
    private let runner: Runner
    private let presentPanel: Bool

    private var panel: CommandBarPanel?
    private var hostingView: NSHostingView<CommandBarView>?
    private var activeTask: Task<Void, Never>?

    public init(
        textTarget: any TextTargeting,
        settingsProvider: @escaping () -> DictationSettings,
        snippetsProvider: @escaping () -> [SnippetEntry] = { [] },
        isAvailableProvider: @escaping () -> Bool = { true },
        presentPanel: Bool = true,
        runner: @escaping Runner
    ) {
        self.textTarget = textTarget
        self.settingsProvider = settingsProvider
        self.snippetsProvider = snippetsProvider
        self.isAvailableProvider = isAvailableProvider
        self.presentPanel = presentPanel
        self.runner = runner
    }

    public var hasSelection: Bool {
        guard let sel = capturedAnchor?.selectedText else { return false }
        return !sel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var canWriteBackToAnchor: Bool {
        capturedAnchor?.isEditable == true && capturedAnchor?.isProtected != true
    }

    public var matchingSnippets: [SnippetEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle: String
        if trimmed.hasPrefix("/") {
            needle = String(trimmed.dropFirst()).lowercased()
        } else if !trimmed.isEmpty, trimmed.count <= 16, !trimmed.contains(" ") {
            needle = trimmed.lowercased()
        } else {
            return []
        }
        let all = snippetsProvider()
        if needle.isEmpty {
            return Array(all.prefix(5))
        }
        return Array(all.filter { $0.triggerCode.lowercased().hasPrefix(needle) }.prefix(5))
    }

    public func toggle() {
        if isOpen {
            close(discardAnchor: true)
        } else {
            open()
        }
    }

    public func open() {
        let settings = settingsProvider()
        let l = settings.interfaceLanguage
        activeTask?.cancel()
        activeTask = nil
        query = ""
        previewText = ""
        activeChip = nil

        // Capture target focus BEFORE showing the non-activating panel so frontmostApplication and caret remain intact.
        if let old = capturedAnchor {
            textTarget.discard(old)
        }
        capturedAnchor = textTarget.capture(includeSelection: true)
        isOpen = true

        if settings.pureOfflineMode {
            phase = .failed(l.text("单机纯离线模式已开启，文字指令已锁定。", "Pure Offline Mode is locked. Text commands are disabled."))
        } else if !isAvailableProvider() {
            phase = .failed(l.text("当前服务暂未开启文字指令能力。", "Text tasks are not enabled for the current service."))
        } else {
            phase = .idle
        }

        if presentPanel {
            showFloatingPanel()
        }
    }

    public func close(discardAnchor: Bool = true) {
        activeTask?.cancel()
        activeTask = nil
        isOpen = false
        phase = .idle
        previewText = ""
        query = ""
        activeChip = nil
        if presentPanel {
            panel?.orderOut(nil)
        }
        if discardAnchor, let anchor = capturedAnchor {
            textTarget.discard(anchor)
            capturedAnchor = nil
        }
    }

    public func selectChip(_ chip: QuickChip) {
        activeChip = chip
        if hasSelection || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            runCurrentInput(chipOverride: chip)
        }
    }

    public func applySnippet(_ snippet: SnippetEntry) async -> DeliveryResult {
        previewText = snippet.content
        phase = .ready
        return await commitWriteback()
    }

    /// Handles `Enter` key inside the command bar:
    /// - If a preview result is already ready, writes it back to the original control.
    /// - If input matches `/trigger` of a snippet exactly, expands and writes back immediately.
    /// - Otherwise starts streaming the text task preview.
    public func submitOnEnter() {
        if phase == .ready, !previewText.isEmpty {
            Task { _ = await commitWriteback() }
            return
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") {
            let code = String(trimmed.dropFirst()).lowercased()
            if let exact = snippetsProvider().first(where: { $0.triggerCode.lowercased() == code }) {
                Task { _ = await applySnippet(exact) }
                return
            }
        }
        runCurrentInput(chipOverride: activeChip)
    }

    public func runCurrentInput(chipOverride: QuickChip? = nil) {
        let settings = settingsProvider()
        let l = settings.interfaceLanguage
        guard !settings.pureOfflineMode else {
            phase = .failed(l.text("单机纯离线模式已开启，文字指令已锁定。", "Pure Offline Mode is locked."))
            return
        }
        guard isAvailableProvider() else {
            phase = .failed(l.text("当前服务暂未开启文字指令能力。", "Text tasks are unavailable."))
            return
        }

        let chip = chipOverride ?? activeChip
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let selection = capturedAnchor?.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSel = selection?.isEmpty == false

        let category = HostAppCategory.classify(bundleID: capturedAnchor?.bundleIdentifier)
        let context = ContextPolicy.context(preceding: capturedAnchor?.precedingText, recent: nil, category: category)

        let request: TextTaskRequest
        do {
            if chip == .translateToggle {
                let source = hasSel ? selection! : trimmedQuery
                guard !source.isEmpty else {
                    phase = .failed(l.text("请先选中要翻译的文字，或在输入框中输入内容。", "Select text or type text to translate."))
                    return
                }
                let target = Self.autoTranslationTarget(for: source, preferred: settings.targetLanguage)
                request = try TextTaskRequest(
                    mode: .translate,
                    text: source,
                    settings: settings,
                    context: context,
                    targetLanguage: target,
                    entryID: UUID()
                )
            } else if let preset = chip?.preset {
                let source = hasSel ? selection! : trimmedQuery
                guard !source.isEmpty else {
                    phase = .failed(l.text("请先选中文字或输入要处理的文本。", "Select text or enter text first."))
                    return
                }
                request = try TextTaskRequest(
                    mode: .rewrite,
                    text: source,
                    instruction: hasSel && !trimmedQuery.isEmpty ? trimmedQuery : nil,
                    preset: preset,
                    settings: settings,
                    context: context,
                    entryID: UUID()
                )
            } else if hasSel {
                guard !trimmedQuery.isEmpty else {
                    phase = .failed(l.text("请输入改写指令，或点击下方快捷预设。", "Type a rewrite instruction or pick a preset."))
                    return
                }
                request = try TextTaskRequest(
                    mode: .rewrite,
                    text: selection!,
                    instruction: trimmedQuery,
                    settings: settings,
                    context: context,
                    entryID: UUID()
                )
            } else {
                guard !trimmedQuery.isEmpty else { return }
                request = try TextTaskRequest(
                    mode: .ask,
                    text: trimmedQuery,
                    settings: settings,
                    context: context,
                    entryID: UUID()
                )
            }
        } catch {
            phase = .failed((error as? DictationError)?.description(in: l) ?? error.localizedDescription)
            return
        }

        activeTask?.cancel()
        previewText = ""
        phase = .running
        resizePanelIfNeeded()

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let final = try await runner(request) { [weak self] partial in
                    Task { @MainActor in
                        guard let self, self.phase == .running else { return }
                        self.previewText = partial
                        self.resizePanelIfNeeded()
                    }
                }
                guard !Task.isCancelled else { return }
                let cleaned = final.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else {
                    self.phase = .failed(l.text("未生成可用文字。", "No text was generated."))
                    self.resizePanelIfNeeded()
                    return
                }
                self.previewText = cleaned
                self.phase = .ready
                self.resizePanelIfNeeded()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.phase = .failed((error as? DictationError)?.description(in: l) ?? error.localizedDescription)
                self.resizePanelIfNeeded()
            }
        }
    }

    /// Closes the floating bar first so focus settles back onto the original target control, then delivers the text.
    @discardableResult
    public func commitWriteback() async -> DeliveryResult {
        let text = previewText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .previewRequired }
        let anchor = capturedAnchor
        let replacing = hasSelection
        capturedAnchor = nil
        close(discardAnchor: false)

        if presentPanel {
            // Allow key focus to return to the non-deactivated frontmost window before AX validation.
            try? await Task.sleep(for: .milliseconds(35))
        }

        guard let anchor, anchor.isEditable, !anchor.isProtected else {
            if presentPanel {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            return .previewRequired
        }
        let outcome = await textTarget.deliver(text, to: anchor, replaceSelection: replacing)
        if outcome == .previewRequired || outcome == .unknown, presentPanel {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        return outcome
    }

    static func autoTranslationTarget(for source: String, preferred: String) -> String {
        let hasCJK = source.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
        }
        if hasCJK {
            return preferred.lowercased().contains("chinese") ? "English" : preferred
        }
        return "Simplified Chinese"
    }

    // MARK: - Non-Activating Floating Panel

    private func showFloatingPanel() {
        if panel == nil {
            let p = CommandBarPanel(
                contentRect: NSRect(x: 0, y: 0, width: CommandBarView.width, height: 92),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isReleasedWhenClosed = false
            p.isFloatingPanel = true
            p.becomesKeyOnlyIfNeeded = false
            p.level = .floating
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel = p
        }
        guard let panel else { return }
        let view = CommandBarView(
            controller: self,
            language: settingsProvider().interfaceLanguage
        )
        if let hostingView {
            hostingView.rootView = view
        } else {
            let hv = NSHostingView(rootView: view)
            hostingView = hv
            panel.contentView = hv
        }
        let fitting = hostingView?.fittingSize ?? NSSize(width: CommandBarView.width, height: 92)
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let height = max(52, ceil(fitting.height))
        let frame = NSRect(
            x: bounds.midX - CommandBarView.width / 2,
            y: bounds.minY + bounds.height * 0.62 - height / 2,
            width: CommandBarView.width,
            height: height
        )
        panel.setFrame(frame, display: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func resizePanelIfNeeded() {
        guard presentPanel, let panel, panel.isVisible, let hostingView else { return }
        hostingView.layoutSubtreeIfNeeded()
        let nextHeight = max(52, ceil(hostingView.fittingSize.height))
        var frame = panel.frame
        let top = frame.maxY
        guard abs(frame.height - nextHeight) >= 1 else { return }
        frame.size.height = nextHeight
        frame.origin.y = top - nextHeight
        panel.setFrame(frame, display: true)
    }
}

/// Non-activating floating panel that accepts keyboard input without stealing `frontmostApplication`.
private final class CommandBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

@MainActor
public struct CommandBarView: View {
    public static let width: CGFloat = 480

    @ObservedObject var controller: CommandBarController
    let language: InterfaceLanguage
    @FocusState private var inputFocused: Bool

    public init(controller: CommandBarController, language: InterfaceLanguage) {
        self.controller = controller
        self.language = language
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 480 x 52 primary input row
            HStack(spacing: 10) {
                Image(systemName: controller.hasSelection ? "pencil.and.sparkles" : "sparkles")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(HUDStyle.accent)

                TextField(
                    controller.hasSelection
                        ? language.text("输入选区改写指令，或输入 / 触发常用语…", "Instruction for selection, or /snippet…")
                        : language.text("输入指令或问题（如：写一封请假邮件，或 / 常用语）…", "Ask or instruct (or /snippet)…"),
                    text: $controller.query
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .foregroundStyle(HUDStyle.primaryText)
                .focused($inputFocused)
                .onSubmit { controller.submitOnEnter() }

                if controller.phase == .running {
                    ProgressView().controlSize(.small)
                } else if controller.phase == .ready {
                    let actionTitle: String = {
                        guard controller.canWriteBackToAnchor else {
                            return language.text("回车复制", "Enter: Copy")
                        }
                        return controller.hasSelection
                            ? language.text("回车替换", "Enter: Replace")
                            : language.text("回车写入", "Enter: Insert")
                    }()
                    HUDActionButton(actionTitle, emphasized: true) {
                        Task { _ = await controller.commitWriteback() }
                    }
                }
                HUDIconButton(icon: "xmark", title: language.text("关闭 (Esc)", "Close (Esc)")) {
                    controller.close(discardAnchor: true)
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 12)
            .frame(height: 44)

            // Preset chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if controller.hasSelection {
                        Text(language.text("已捕获选区", "Selection ready"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(HUDStyle.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(HUDStyle.accent.opacity(0.14), in: Capsule())
                    }
                    ForEach(CommandBarController.QuickChip.allCases) { chip in
                        let active = controller.activeChip == chip
                        Button {
                            controller.selectChip(chip)
                        } label: {
                            Text(chip.title(language))
                                .font(.system(size: 11, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? Color.black : HUDStyle.secondaryText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(active ? HUDStyle.accent : Color.white.opacity(0.08), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
            }

            // Quick Snippets matching `/trigger`
            let snippets = controller.matchingSnippets
            if !snippets.isEmpty {
                Divider().overlay(Color.white.opacity(0.10))
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(snippets) { item in
                        Button {
                            Task { _ = await controller.applySnippet(item) }
                        } label: {
                            HStack(spacing: 8) {
                                Text("/\(item.triggerCode)")
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(HUDStyle.accent)
                                Text(item.content.replacingOccurrences(of: "\n", with: " "))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(HUDStyle.secondaryText)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
            }

            // Streaming Preview / Error
            if !controller.previewText.isEmpty {
                Divider().overlay(Color.white.opacity(0.10))
                ScrollView {
                    Text(controller.previewText)
                        .font(.system(size: 12.5))
                        .foregroundStyle(HUDStyle.primaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .frame(maxHeight: 160)
            } else if case .failed(let message) = controller.phase {
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(HUDStyle.warning)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
            }
        }
        .padding(.vertical, 6)
        .frame(width: Self.width)
        .modifier(HUDSurface())
        .onAppear {
            DispatchQueue.main.async { inputFocused = true }
        }
    }
}
