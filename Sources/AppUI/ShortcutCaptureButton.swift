import AppKit
import Carbon
import DictationContracts
import SwiftUI

@MainActor
public struct ShortcutCaptureButton: View {
    private let title: String
    private let value: ShortcutBinding?
    private let onCaptureChange: (Bool) -> Void
    private let onCommit: (ShortcutBinding) -> String?
    private let language: InterfaceLanguage

    @ObservedObject private var recorder = ShortcutRecorder.shared
    @State private var id = UUID()
    @State private var feedback: String?

    public init(
        title: String,
        value: ShortcutBinding?,
        onCaptureChange: @escaping (Bool) -> Void,
        onCommit: @escaping (ShortcutBinding) -> String?,
        language: InterfaceLanguage = .chinese
    ) {
        self.title = title
        self.value = value
        self.onCaptureChange = onCaptureChange
        self.onCommit = onCommit
        self.language = language
    }

    public var body: some View {
        let capturing = recorder.activeID == id
        VStack(alignment: .leading, spacing: 4) {
            Button {
                feedback = nil
                if capturing {
                    recorder.end(owner: id)
                } else {
                    recorder.begin(owner: id, language: language, onCaptureChange: onCaptureChange, onCommit: onCommit) {
                        feedback = $0
                    }
                }
            } label: {
                Text(capturing ? language.text("按下快捷键…", "Press a shortcut…") : (value?.label ?? title))
                    .font(.system(.callout, design: .monospaced))
            }
            .buttonStyle(.bordered)
            .tint(capturing ? .accentColor : nil)
            .accessibilityLabel(title)
            .accessibilityValue(capturing ? language.text("正在录入", "Recording") : (value?.label ?? language.text("未设置", "Unset")))
            .accessibilityHint(capturing ? language.text("按 Escape 取消", "Press Escape to cancel")
                : language.text("录入新的组合键", "Record a new shortcut"))

            if let feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            recorder.end(owner: id)
        }
        .onDisappear { recorder.end(owner: id) }
    }
}

@MainActor
private final class ShortcutRecorder: ObservableObject {
    static let shared = ShortcutRecorder()

    @Published private(set) var activeID: UUID?

    private enum Candidate {
        case cancel
        case binding(ShortcutBinding)
        case invalid(String)
    }

    private var monitor: Any?
    private var pending: (keyCode: UInt16, candidate: Candidate)?
    private var onCaptureChange: ((Bool) -> Void)?
    private var onCommit: ((ShortcutBinding) -> String?)?
    private var onFeedback: ((String?) -> Void)?
    private var language: InterfaceLanguage = .chinese

    private init() {}

    func begin(
        owner: UUID,
        language: InterfaceLanguage,
        onCaptureChange: @escaping (Bool) -> Void,
        onCommit: @escaping (ShortcutBinding) -> String?,
        onFeedback: @escaping (String?) -> Void
    ) {
        end()
        guard let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp], handler: { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated { self.handle(event) }
        }) else {
            onFeedback(language.text("无法开始录入快捷键。", "Could not start recording a shortcut."))
            return
        }
        self.monitor = monitor
        self.language = language
        self.onCaptureChange = onCaptureChange
        self.onCommit = onCommit
        self.onFeedback = onFeedback
        activeID = owner
        onCaptureChange(true)
    }

    func end(owner: UUID? = nil) {
        guard let activeID, owner == nil || owner == activeID else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        let notify = onCaptureChange
        self.activeID = nil
        self.monitor = nil
        pending = nil
        onCaptureChange = nil
        onCommit = nil
        onFeedback = nil
        notify?(false)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        if event.type == .keyDown {
            if !event.isARepeat, pending == nil || event.keyCode == UInt16(kVK_Escape) {
                pending = (event.keyCode, candidate(for: event))
            }
            return nil
        }
        guard let pending, event.keyCode == pending.keyCode else { return nil }
        self.pending = nil
        // End on key-up so a newly assigned key cannot leak to the app or its global tap.
        switch pending.candidate {
        case .cancel:
            onFeedback?(nil)
            end()
        case .binding(let shortcut):
            if let error = onCommit?(shortcut) {
                onFeedback?(error)
            } else {
                onFeedback?(nil)
                end()
            }
        case .invalid(let error):
            onFeedback?(error)
        }
        return nil
    }

    private func candidate(for event: NSEvent) -> Candidate {
        if event.keyCode == UInt16(kVK_Escape) { return .cancel }

        let flags = event.cgEvent?.flags ?? CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        let supported: [(CGEventFlags, UInt8, String)] = [
            (.maskSecondaryFn, ShortcutModifier.function, "Fn "),
            (.maskControl, ShortcutModifier.control, "⌃"),
            (.maskAlternate, ShortcutModifier.option, "⌥"),
            (.maskShift, ShortcutModifier.shift, "⇧"),
            (.maskCommand, ShortcutModifier.command, "⌘"),
        ]
        var modifiers: UInt8 = 0
        var label = ""
        for (flag, value, symbol) in supported where flags.contains(flag) {
            modifiers |= value
            label += symbol
        }
        guard modifiers != 0 else {
            return .invalid(language.text("请按住修饰键，再按一个普通键。", "Hold a modifier and press another key."))
        }
        guard modifiers != ShortcutModifier.command else {
            return .invalid(language.text("请再加一个修饰键，保留系统的 ⌘ 快捷键。", "Add another modifier to preserve system ⌘ shortcuts."))
        }
        label += keyName(for: event)
        return .binding(ShortcutBinding(keyCode: event.keyCode, modifiers: modifiers, label: label))
    }

    private func keyName(for event: NSEvent) -> String {
        switch Int(event.keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return, kVK_ANSI_KeypadEnter: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        default: break
        }

        if let characters = event.charactersIgnoringModifiers, let first = characters.unicodeScalars.first {
            if (0xF704...0xF726).contains(first.value) { return "F\(first.value - 0xF704 + 1)" }
            if !CharacterSet.controlCharacters.contains(first) && !(0xE000...0xF8FF).contains(first.value) {
                return characters.uppercased()
            }
        }
        return "Key \(event.keyCode)"
    }
}
