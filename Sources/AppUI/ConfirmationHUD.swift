import DictationContracts
import SwiftUI

struct ConfirmationHUD: View {
    let title: String
    let actionTitle: String
    let language: InterfaceLanguage
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.18)
            VStack(alignment: .leading, spacing: 14) {
                Label(title, systemImage: "exclamationmark.circle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HUDStyle.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer()
                    HUDActionButton(language.text("取消", "Cancel"), action: onCancel)
                        .keyboardShortcut(.cancelAction)
                    HUDActionButton(actionTitle, emphasized: true, action: onConfirm)
                }
            }
            .padding(14)
            .frame(width: 310)
            .modifier(HUDSurface())
        }
        .accessibilityAddTraits(.isModal)
    }
}
