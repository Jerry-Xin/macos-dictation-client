import AppKit
import Carbon
import DictationContracts
import MacIntegration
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
        VStack(alignment: .trailing, spacing: 4) {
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
                Text(capturing ? language.text("按下修饰键组合…", "Press shortcut…") : (value?.label ?? title))
                    .font(.system(.callout, design: .monospaced))
            }
            .buttonStyle(.bordered)
            .tint(capturing ? .accentColor : nil)
            .accessibilityLabel(title)
            .accessibilityValue(capturing ? language.text("正在录入", "Recording") : (value?.label ?? language.text("未设置", "Unset")))
            .accessibilityHint(capturing ? language.text("按 Escape 取消", "Press Escape to cancel")
                : language.text("录入新的快捷键", "Record a new shortcut"))

            if let feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 320, alignment: .trailing)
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

    private struct PendingKey {
        let keyCode: UInt16
        let candidate: Candidate
        let waitsForFunctionRelease: Bool
        var released = false
    }

    private var monitor: Any?
    private var functionGesture = FunctionShortcutGesture()
    private var pending: PendingKey?
    private var sawModifierDuringChord = false
    private var sawOrdinaryKeyDuringChord = false
    private var completionID: UUID?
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
        guard let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged], handler: { [weak self] event in
            guard let self else { return event }
            let type = event.type
            let keyCode = event.keyCode
            let flags = event.cgEvent?.flags ?? CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
            let repeated = type == .keyDown && event.isARepeat
            let chars = (type == .keyDown || type == .keyUp) ? event.charactersIgnoringModifiers : nil
            MainActor.assumeIsolated {
                self.handleLocalExtracted(type: type, keyCode: keyCode, flags: flags, repeated: repeated, characters: chars)
            }
            return nil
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
        MacShortcutCaptureRouting.receive = { [weak self] type, event in self?.handleTap(type, event: event) }
        onCaptureChange(true)
    }

    func end(owner: UUID? = nil) {
        guard let activeID, owner == nil || owner == activeID else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        MacShortcutCaptureRouting.receive = nil
        let notify = onCaptureChange
        self.activeID = nil
        self.monitor = nil
        functionGesture = FunctionShortcutGesture()
        pending = nil
        sawModifierDuringChord = false
        sawOrdinaryKeyDuringChord = false
        completionID = nil
        onCaptureChange = nil
        onCommit = nil
        onFeedback = nil
        notify?(false)
    }

    private func handleTap(_ type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            functionGesture = FunctionShortcutGesture()
            pending = nil
            completionID = nil
            return
        }
        guard let key = UInt16(exactly: event.getIntegerValueField(.keyboardEventKeycode)) else { return }
        let repeated = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        handle(type, key: key, flags: event.flags, repeated: repeated,
               characters: { NSEvent(cgEvent: event)?.charactersIgnoringModifiers })
    }

    private func handleLocalExtracted(
        type: NSEvent.EventType,
        keyCode: UInt16,
        flags: CGEventFlags,
        repeated: Bool,
        characters: String?
    ) {
        let cgType: CGEventType
        switch type {
        case .keyDown: cgType = .keyDown
        case .keyUp: cgType = .keyUp
        case .flagsChanged: cgType = .flagsChanged
        default: return
        }
        handle(cgType, key: keyCode, flags: flags, repeated: repeated, characters: { characters })
    }

    private func handle(
        _ type: CGEventType, key: UInt16, flags: CGEventFlags, repeated: Bool, characters: () -> String?
    ) {
        guard activeID != nil, completionID == nil else { return }
        switch type {
        case .flagsChanged:
            let heldMods = FunctionShortcutGesture.modifiers(from: flags)
            if heldMods != 0 {
                sawModifierDuringChord = true
            }
            if let modifierShortcut = functionGesture.flagsChanged(keyCode: key, flags: flags), pending == nil {
                sawModifierDuringChord = false
                sawOrdinaryKeyDuringChord = false
                complete(.binding(modifierShortcut))
            } else if heldMods == 0, pending == nil {
                let hadUnsupportedSoloMod = sawModifierDuringChord && !sawOrdinaryKeyDuringChord
                sawModifierDuringChord = false
                sawOrdinaryKeyDuringChord = false
                if hadUnsupportedSoloMod {
                    complete(.invalid(language.text(
                        "单修饰键仅支持 Fn / 右 Option / 右 Command；其他修饰键请按住后再按另一个键。",
                        "Solo modifier shortcuts only support Fn, Right Option, or Right Command; hold other modifiers and press another key."
                    )))
                }
            }
        case .keyDown:
            sawOrdinaryKeyDuringChord = true
            functionGesture.ordinaryKeyPressed(keyCode: key, flags: flags)
            if !repeated, pending == nil || key == UInt16(kVK_Escape) {
                pending = PendingKey(
                    keyCode: key,
                    candidate: candidate(key: key, modifiers: functionGesture.ordinaryModifiers(from: flags), characters: characters),
                    waitsForFunctionRelease: functionGesture.isPressed && key != UInt16(kVK_Escape)
                )
            }
        case .keyUp:
            functionGesture.ordinaryKeyReleased(keyCode: key)
            if pending?.keyCode == key { pending?.released = true }
        default: return
        }
        // Drain both releases before reopening the global tap to the newly assigned chord.
        if let pending, pending.released, !pending.waitsForFunctionRelease || !functionGesture.isPressed {
            self.pending = nil
            complete(pending.candidate)
        }
    }

    private func complete(_ candidate: Candidate) {
        let id = UUID()
        completionID = id
        // Applying settings or changing SwiftUI views should run after the Quartz callback returns.
        Task { @MainActor [weak self] in
            guard let self, completionID == id else { return }
            completionID = nil
            finish(candidate)
        }
    }

    private func finish(_ candidate: Candidate) {
        switch candidate {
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
    }

    private func candidate(key: UInt16, modifiers: UInt8, characters: () -> String?) -> Candidate {
        if key == UInt16(kVK_Escape) { return .cancel }

        let supported: [(UInt8, String)] = [
            (ShortcutModifier.function, "Fn "),
            (ShortcutModifier.control, "⌃"),
            (ShortcutModifier.option, "⌥"),
            (ShortcutModifier.shift, "⇧"),
            (ShortcutModifier.command, "⌘"),
        ]
        guard modifiers != 0 else {
            return .invalid(language.text(
                "可单按 Fn / 右 Option / 右 Command，或按住修饰键再按另一个键。",
                "Press Fn, Right Option, or Right Command alone, or hold a modifier and press another key."
            ))
        }
        guard modifiers != ShortcutModifier.command else {
            return .invalid(language.text("请再加一个修饰键，保留系统的 ⌘ 快捷键。", "Add another modifier to preserve system ⌘ shortcuts."))
        }
        let prefix = supported.filter { modifiers & $0.0 != 0 }.map(\.1).joined()
        let label = prefix + keyName(for: key, characters: characters)
        return .binding(ShortcutBinding(keyCode: key, modifiers: modifiers, label: label))
    }

    private func keyName(for key: UInt16, characters: () -> String?) -> String {
        switch Int(key) {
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

        if let characters = characters(), let first = characters.unicodeScalars.first {
            if (0xF704...0xF726).contains(first.value) { return "F\(first.value - 0xF704 + 1)" }
            if !CharacterSet.controlCharacters.contains(first) && !(0xE000...0xF8FF).contains(first.value) {
                return characters.uppercased()
            }
        }
        return "Key \(key)"
    }
}
