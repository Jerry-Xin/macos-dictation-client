import DictationContracts
import MacIntegration
import SwiftUI

/// Prominent, actionable warning card shown on Home and Settings -> Shortcuts whenever global shortcuts
/// are blocked despite permissions appearing enabled (e.g. AppTranslocation, stale TCC / Input Monitoring, or Secure Input lock).
@MainActor
struct ShortcutBlockingIssueBanner: View {
    @ObservedObject var model: PreferencesModel
    let issue: MacShortcutBlockingIssue
    let showGoToShortcutsButton: Bool

    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(titleText)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(HTTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(detailText)
                .font(.callout)
                .foregroundStyle(HTTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                switch issue {
                case .translocatedOrDiskImage:
                    Button(l.text("打开“应用程序”文件夹", "Open Applications Folder")) {
                        model.onOpenApplicationsFolder()
                    }
                    .buttonStyle(HTButtonStyle(primary: true))

                    Button(l.text("打开辅助功能设置", "Open Accessibility Settings")) {
                        model.onOpenAccessibilitySettings()
                    }
                    .buttonStyle(HTButtonStyle())

                case .eventTapCreationFailed(let inputMonitoringAllowed):
                    Button(l.text("打开辅助功能设置", "Open Accessibility Settings")) {
                        model.onOpenAccessibilitySettings()
                    }
                    .buttonStyle(HTButtonStyle(primary: true))

                    Button(inputMonitoringAllowed
                           ? l.text("检查输入监控设置", "Check Input Monitoring")
                           : l.text("开启输入监控权限", "Allow Input Monitoring")) {
                        model.onOpenInputMonitoringSettings()
                    }
                    .buttonStyle(HTButtonStyle())

                    Button(l.text("重新启动监听", "Retry Listener")) {
                        model.onRetryShortcutMonitor()
                    }
                    .buttonStyle(HTButtonStyle())

                case .secureInputLocked(let ownerPID, let ownerAppName):
                    if let ownerPID {
                        let targetLabel = ownerAppName ?? "PID \(ownerPID)"
                        Button(l.text("切换到 \(targetLabel)", "Switch to \(targetLabel)")) {
                            model.onActivateProcess(ownerPID)
                        }
                        .buttonStyle(HTButtonStyle(primary: true))
                    }
                    if showGoToShortcutsButton {
                        Button(l.text("查看快捷键设置", "Shortcut Settings")) {
                            model.settingsPage = .shortcuts
                        }
                        .buttonStyle(HTButtonStyle())
                    }
                }
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(Color.orange.opacity(0.35))
                .allowsHitTesting(false)
        }
    }

    private var titleText: String {
        switch issue {
        case .translocatedOrDiskImage:
            return l.text(
                "HeyType 未从“应用程序”目录运行，macOS 快捷键授权无法正常持久生效",
                "HeyType is not running from /Applications — macOS shortcut permissions cannot persist"
            )
        case .eventTapCreationFailed(let inputMonitoringAllowed):
            return inputMonitoringAllowed
                ? l.text(
                    "全局快捷键监听未能启动（系统辅助功能授权缓存已失效）",
                    "Global shortcut listener failed to start (stale macOS Accessibility grant)"
                )
                : l.text(
                    "全局快捷键监听未能启动（缺少“输入监控”权限或辅助功能记录已失效）",
                    "Global shortcut listener failed to start (Input Monitoring missing or stale Accessibility grant)"
                )
        case .secureInputLocked(let ownerPID, let ownerAppName):
            if let ownerAppName, !ownerAppName.isEmpty {
                return l.text(
                    "系统「安全键盘输入」正被「\(ownerAppName)」占用，所有全局快捷键已被 macOS 暂停",
                    "macOS Secure Keyboard Entry is locked by “\(ownerAppName)” — global shortcuts are paused"
                )
            } else if let ownerPID {
                return l.text(
                    "系统「安全键盘输入」正被进程 PID \(ownerPID) 占用，所有全局快捷键已被 macOS 暂停",
                    "macOS Secure Keyboard Entry is locked by PID \(ownerPID) — global shortcuts are paused"
                )
            } else {
                return l.text(
                    "系统「安全键盘输入（Secure Input）」处于激活状态，所有全局快捷键已被 macOS 暂停",
                    "macOS Secure Keyboard Entry is active — global shortcuts are temporarily paused"
                )
            }
        }
    }

    private var detailText: String {
        switch issue {
        case .translocatedOrDiskImage(let bundlePath):
            return l.text(
                "当前运行路径为 \(bundlePath)（磁盘镜像或 Gatekeeper 临时隔离沙盒）。请先退出 HeyType，将 HeyType.app 拖入「应用程序（/Applications）」后再打开；随后在「系统设置 → 隐私与安全性 → 辅助功能」中选中 HeyType 点左下角「−」移除并重新添加。",
                "Currently running from \(bundlePath). Quit HeyType, move HeyType.app into /Applications, relaunch it, then remove (\"−\") and re-add HeyType in System Settings → Privacy & Security → Accessibility."
            )
        case .eventTapCreationFailed(let inputMonitoringAllowed):
            if !inputMonitoringAllowed {
                return l.text(
                    "当前所有快捷键（Fn、Fn + Space 等）均无法唤醒，请按两步修复：① 点击「开启输入监控权限」并在系统设置中打开 HeyType 开关；② 点击「打开辅助功能设置」，选中 HeyType 点左下角「−」彻底移除（只关开关再开无效），再点「+」重新添加 /Applications/HeyType.app，最后重启 HeyType。",
                    "All global shortcuts are currently inactive. To fix: 1) Click 'Allow Input Monitoring' and enable HeyType; 2) Open Accessibility Settings, select HeyType and click '−' to remove the stale entry (toggling off/on is not enough), click '+' to re-add /Applications/HeyType.app, then restart HeyType."
                )
            }
            return l.text(
                "虽然“辅助功能”开关看似已开启，但 macOS 拒绝为当前应用建立全局按键监听（新装或覆盖安装后常见）。请点击「打开辅助功能设置」，选中 HeyType 点左下角「−」彻底移除（注意：只关开关再开无效），再点「+」重新选择 /Applications/HeyType.app 添加，完成后点「重新启动监听」或重启 HeyType。",
                "Although Accessibility appears enabled, macOS refused to create the global key listener. Open Accessibility Settings, select HeyType and click '−' to remove the stale entry (toggling off/on is not enough), click '+' to re-add /Applications/HeyType.app, then click 'Retry Listener' or restart HeyType."
            )
        case .secureInputLocked(_, let ownerAppName):
            let appHint = ownerAppName.map { "「\($0)」" } ?? l.text("对应应用", "the app holding focus")
            return l.text(
                "macOS 在安全输入锁定期间会禁止向任何应用派发全局快捷键（点击 HeyType 首页按钮仍可正常录音）。常见于终端 / iTerm2 勾选了“安全键盘输入（Secure Keyboard Entry）”、1Password 等密码框未释放焦点，或企业 VPN / 网银安全控件常驻。请在\(appHint)中关闭安全输入、移出密码输入框或退出该窗口，快捷键会自动恢复。",
                "While Secure Input is active, macOS blocks global shortcuts for all apps (clicking actions on HeyType Home still works). Common causes include Terminal/iTerm2 'Secure Keyboard Entry', password manager popups, or VPN/banking login controls. Disable Secure Input or leave the password field in \(appHint) and shortcuts will resume automatically."
            )
        }
    }
}

/// Live listener health bar & 5-second interactive key-signal self-test in Settings -> Shortcuts.
@MainActor
struct ShortcutHealthAndProbeCard: View {
    @ObservedObject var model: PreferencesModel

    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        if let issue = model.shortcutBlockingIssue {
            ShortcutBlockingIssueBanner(model: model, issue: issue, showGoToShortcutsButton: false)
                .onDisappear { model.onStopShortcutSignalProbe() }
        } else if model.accessibilityAllowed {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    Circle()
                        .fill(model.shortcutTapHealthy ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.shortcutTapHealthy
                             ? l.text("全局快捷键监听已就绪", "Global shortcut listener is active")
                             : l.text("正在初始化全局快捷键监听…", "Starting global shortcut listener…"))
                            .font(.system(size: 13, weight: .semibold))
                        Text(l.text(
                            "若按 Fn / Fn + Space 仍无反应，可点右侧按钮实测按键信号（排查外接机械键盘 Fn 键不发往系统的问题）。",
                            "If pressing Fn or Fn + Space does nothing, test whether your keyboard sends Fn signals to macOS."
                        ))
                        .font(.caption)
                        .foregroundStyle(HTTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(model.shortcutSignalProbeActive
                           ? l.text("停止检测", "Stop Test")
                           : l.text("按键无反应？点此自检", "Test Key Signal")) {
                        model.onToggleShortcutSignalProbe()
                    }
                    .buttonStyle(HTButtonStyle(primary: model.shortcutSignalProbeActive))
                }

                if model.shortcutSignalProbeActive {
                    Text(l.text(
                        "正在检测（5 秒）：请现在按下你想测试的快捷键（如单按 Fn，或按住 Fn + Space）…",
                        "Listening (5 s): Press the shortcut you want to test now (e.g. Fn or Fn + Space)…"
                    ))
                    .font(.callout)
                    .foregroundStyle(HTTheme.accent)
                    .fixedSize(horizontal: false, vertical: true)
                } else if let msg = model.shortcutSignalProbeMessage {
                    Text(msg)
                        .font(.callout)
                        .foregroundStyle(model.shortcutSignalProbeIsWarning ? Color.orange : HTTheme.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .background(HTTheme.rail.opacity(0.65), in: RoundedRectangle(cornerRadius: 11))
            .overlay {
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(HTTheme.line)
                    .allowsHitTesting(false)
            }
            .onDisappear { model.onStopShortcutSignalProbe() }
        }
    }
}
