import AppKit
import SwiftUI

@MainActor struct SecureKeyField: NSViewRepresentable {
    @Binding var text: String
    let label: String
    let prompt: String
    let onSubmit: () -> Void

    func makeNSView(context: Context) -> NSSecureTextField {
        context.coordinator.makeField()
    }

    func updateNSView(_ field: NSSecureTextField, context: Context) {
        context.coordinator.entry = self
        context.coordinator.update(field)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(entry: self)
    }

    static func clipboardText(from pasteboard: NSPasteboard) -> String? {
        guard let text = pasteboard.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var entry: SecureKeyField

        init(entry: SecureKeyField) { self.entry = entry }

        func makeField() -> NSSecureTextField {
            let field = NSSecureTextField()
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.isEditable = true
            field.isSelectable = true
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.delegate = self
            update(field)
            return field
        }

        func update(_ field: NSSecureTextField) {
            field.placeholderString = entry.prompt
            field.setAccessibilityLabel(entry.label)
            let text = entry.text
            if let editor = field.currentEditor(), editor.string != text {
                editor.string = text
                editor.selectedRange = NSRange(location: text.utf16.count, length: 0)
            }
            if field.stringValue != text { field.stringValue = text }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSecureTextField else { return }
            let text = field.currentEditor()?.string ?? field.stringValue
            if entry.text != text { entry.text = text }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
            entry.text = textView.string
            entry.onSubmit()
            return true
        }
    }
}
