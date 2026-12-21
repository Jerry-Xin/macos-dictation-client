import AppKit
import DictationContracts
import HeyTypeCloud
import LocalData
import SwiftUI

/// Hidden panel (press and hold the version block in Settings → About for 3 seconds) for the API address.
@MainActor struct ServerAddressSheet: View {
    @ObservedObject var cloud: CloudAccountModel
    let language: InterfaceLanguage
    @Environment(\.dismiss) private var dismiss

    private enum Probe: Equatable { case idle, running, ok, failed(String) }
    private enum Pending: Identifiable { case save(URL), restore; var id: String { if case .save(let u) = self { return u.absoluteString }; return "restore" } }

    @State private var draft = ""
    @State private var probe = Probe.idle
    @State private var pending: Pending?

    private var l: InterfaceLanguage { language }
    private var normalized: URL? { CloudServerAddress.normalize(draft) }
    private var unchanged: Bool { normalized == cloud.server.url && cloud.server.source == .custom }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.text("服务器地址", "Server address")).font(.title3.weight(.semibold))
            VStack(alignment: .leading, spacing: 4) {
                Text(l.text("当前使用", "In use")).font(.caption).foregroundStyle(HTTheme.muted)
                Text(cloud.server.url.absoluteString)
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .accessibilityIdentifier("server.current")
                Text(sourceLabel).font(.caption).foregroundStyle(HTTheme.muted)
            }
            VStack(alignment: .leading, spacing: 6) {
                TextField(l.text("例如 https://api.example.com 或 IP 地址", "e.g. https://api.example.com or an IP address"), text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .onChange(of: draft) { _, _ in probe = .idle }
                    .onSubmit(save)
                    .accessibilityIdentifier("server.url")
                if !draft.trimmingCharacters(in: .whitespaces).isEmpty, normalized == nil {
                    Text(l.text("地址格式不正确，只支持 http:// 或 https://", "Invalid address. Only http:// and https:// are supported."))
                        .font(.caption).foregroundStyle(.red)
                } else if let normalized, normalized.absoluteString != draft.trimmingCharacters(in: .whitespaces) {
                    Text(l.text("将使用：\(normalized.absoluteString)", "Will use: \(normalized.absoluteString)"))
                        .font(.caption).foregroundStyle(HTTheme.muted)
                }
                probeLine
            }
            Text(l.text("切换服务器会退出当前账号，并重新启动 HeyType。", "Switching servers signs you out and restarts HeyType."))
                .font(.caption).foregroundStyle(HTTheme.muted)
            HStack {
                Button(l.text("测试连接", "Test connection"), action: test)
                    .disabled(normalized == nil || probe == .running)
                    .accessibilityIdentifier("server.test")
                if cloud.server.source == .custom {
                    Button(l.text("恢复默认", "Restore default")) { pending = .restore }
                        .accessibilityIdentifier("server.restore")
                }
                Spacer()
                Button(l.text("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(l.text("保存", "Save"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(normalized == nil || unchanged)
                    .accessibilityIdentifier("server.save")
            }
        }
        .padding(22)
        .frame(width: 460)
        .onAppear { draft = cloud.server.url.absoluteString }
        .alert(
            pending.map { if case .restore = $0 { return l.text("恢复默认服务器？", "Restore the default server?") }
                          return l.text("切换服务器？", "Switch servers?") } ?? "",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            presenting: pending
        ) { item in
            Button(l.text("退出账号并重启", "Sign out and restart"), role: .destructive) {
                if case .save(let url) = item { cloud.onApplyServer(url) } else { cloud.onApplyServer(nil) }
            }
            .accessibilityIdentifier("server.confirm")
            Button(l.text("取消", "Cancel"), role: .cancel) {}
        } message: { item in
            if case .save(let url) = item {
                Text(l.text("将改用 \(url.absoluteString)。", "HeyType will use \(url.absoluteString)."))
            } else {
                Text(l.text("将清除自定义地址，改用默认地址。", "The custom address will be cleared."))
            }
        }
    }

    private var sourceLabel: String {
        switch cloud.server.source {
        case .custom: l.text("来源：自定义（在此面板中设置）", "Source: custom (set in this panel)")
        case .bundled: l.text("来源：打包默认", "Source: build default")
        case .builtIn: l.text("来源：内置默认", "Source: built-in default")
        }
    }

    @ViewBuilder private var probeLine: some View {
        switch probe {
        case .idle: EmptyView()
        case .running: Label(l.text("正在测试…", "Testing…"), systemImage: "hourglass").font(.caption).foregroundStyle(HTTheme.muted)
        case .ok: Label(l.text("连接正常", "Connected"), systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
        case .failed(let message): Label(message, systemImage: "xmark.octagon.fill").font(.caption).foregroundStyle(.red)
        }
    }

    private func test() {
        guard let url = normalized else { return }
        probe = .running
        Task {
            do {
                try await CloudServerProbe.check(url)
                probe = .ok
            } catch CloudServerProbeError.badStatus(let status) {
                probe = .failed(l.text("服务器返回 HTTP \(status)", "Server returned HTTP \(status)"))
            } catch {
                probe = .failed(l.text("无法连接：\(error.localizedDescription)", "Cannot connect: \(error.localizedDescription)"))
            }
        }
    }

    private func save() {
        guard let url = normalized, !unchanged else { return }
        pending = .save(url)
    }
}

/// Press and hold for 3 seconds to open the hidden server panel; a Force Touch trackpad taps once on trigger.
struct HiddenServerPanelTrigger: ViewModifier {
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 3) {
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                isPresented = true
            }
    }
}
