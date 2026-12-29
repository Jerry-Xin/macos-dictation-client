import AppKit
import DictationContracts
import Foundation
import HeyTypeCloud
import MacIntegration
import SwiftUI

enum AccountDeletionConfirmation {
    static func keyword(_ language: InterfaceLanguage) -> String {
        language.text("删除", "DELETE")
    }

    static func matches(_ input: String, language: InterfaceLanguage) -> Bool {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == keyword(language) || trimmed == "删除"
    }
}

extension ConsentKind {
    func title(_ l: InterfaceLanguage) -> String {
        switch self {
        case .privacy: l.text("隐私说明与用户协议", "Privacy Notice & Terms")
        case .cloudAudio: l.text("云端语音处理说明", "Cloud Audio Processing")
        case .historySync: l.text("历史记录同步说明", "History Sync Notice")
        }
    }

    func summary(_ l: InterfaceLanguage) -> String {
        switch self {
        case .privacy:
            l.text("登录 HeyType 账号与同步服务所需的基础隐私说明。",
                   "Required to sign in and use HeyType account services.")
        case .cloudAudio:
            l.text("录音会发送到 HeyType 服务器和模型供应商处理，处理后不保存。",
                   "Audio is sent to HeyType and the model provider for processing and is never stored.")
        case .historySync:
            l.text("上传文字、时间、应用名、来源设备与模型信息（不含录音）；关闭即删除云端副本。",
                   "Uploads text, timestamps, app name, source device and model info (never audio); turning off deletes cloud copies.")
        }
    }
}

@MainActor struct AccountPage: View {
    @ObservedObject var model: PreferencesModel
    @ObservedObject private var cloud: CloudAccountModel
    @State private var emailDraft = ""
    @State private var codeDraft = ""
    @State private var showUsageDetails = true
    @State private var confirmSignOut = false
    @State private var showDeleteSheet = false
    @State private var confirmDisableHistorySync = false
    @State private var withdrawingConsent: ConsentKind?
    @State private var renamingDevice: CloudDevice?
    @State private var deviceNameDraft = ""
    @State private var removingDevice: CloudDevice?
    @State private var pairingCodeDraft = ""
    @State private var recoveryImportDraft = ""
    @State private var showRecoverySecret = false
    @State private var showImportRecovery = false

    init(model: PreferencesModel) {
        self.model = model
        self.cloud = model.cloud
    }

    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        if let account = cloud.account {
            signedInBody(account)
        } else {
            signedOutBody
        }
    }

    // MARK: - Signed Out

    @ViewBuilder private var signedOutBody: some View {
        HTSettingsGroup(l.text("登录 HeyType（可选）", "Sign in to HeyType (Optional)")) {
            Text(l.text(
                "不登录也可继续使用自己的 API Key、本机词典和本机历史。登录受邀账号后可使用以下能力：",
                "You can keep using your own API keys, local dictionary and local history without signing in. Signing in with an invited email unlocks:"
            ))
            .foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 10) {
                benefitRow(
                    icon: "cloud",
                    title: l.text("HeyType 云端模型", "HeyType Cloud models"),
                    detail: l.text("无需分别配置供应商 API Key，即可使用智能听写、翻译、选区改写、语音提问与词典学习。",
                                   "Use smart dictation, translation, selection rewriting, voice Q&A and learning without managing provider keys.")
                )
                benefitRow(
                    icon: "arrow.triangle.2.circlepath",
                    title: l.text("多设备词典与历史同步", "Dictionary & history sync across devices"),
                    detail: l.text("跨 Mac 与 iOS 自动合并个人词典，按设备开关同步历史记录；录音文件始终只保存在本机。",
                                   "Merge your personal dictionary across Mac and iOS, and optionally sync history per device. Recordings always stay on the recording device.")
                )
            }
            .padding(12)
            .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 12))
        }

        HTSettingsGroup(l.text("邮箱验证码登录", "Email verification code")) {
            switch cloud.signInStage {
            case .email:
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        BorderedEntry(prompt: l.text("输入受邀邮箱地址", "Enter invited email address"),
                                      text: $emailDraft, symbol: "envelope", autofocus: true)
                            .onSubmit(requestCode)
                        Button(cloud.signInBusy ? l.text("发送中…", "Sending…") : l.text("获取验证码", "Send Code"),
                               action: requestCode)
                            .buttonStyle(HTButtonStyle(primary: true))
                            .disabled(cloud.signInBusy || !isPlausibleEmail(emailDraft))
                    }
                    if let error = cloud.signInError {
                        Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
            case .code(let email):
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = cloud.resendRemainingSeconds(at: context.date)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(l.text("验证码已发送至 \(email)", "Code sent to \(email)"))
                                .foregroundStyle(HTTheme.muted)
                            Spacer()
                            Button(l.text("更换邮箱", "Change email")) {
                                cloud.signInStage = .email
                                cloud.signInError = nil
                                codeDraft = ""
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(HTTheme.accent)
                        }
                        HStack(spacing: 8) {
                            BorderedEntry(prompt: l.text("6 位验证码", "6-digit code"),
                                          text: $codeDraft, symbol: "number", autofocus: true)
                                .frame(maxWidth: 200)
                                .onSubmit { verifyCode(for: email) }
                            Button(cloud.signInBusy ? l.text("验证中…", "Verifying…") : l.text("登录", "Sign In")) {
                                verifyCode(for: email)
                            }
                            .buttonStyle(HTButtonStyle(primary: true))
                            .disabled(cloud.signInBusy || codeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            Button(remaining > 0
                                   ? l.text("\(remaining) 秒后重发", "Resend in \(remaining)s")
                                   : l.text("重新发送", "Resend")) {
                                cloud.onStartSignIn(email)
                            }
                            .disabled(cloud.signInBusy || remaining > 0)
                        }
                        if let error = cloud.signInError {
                            Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            debugServerBanner
        }

        temporaryPairingSection
    }

    // MARK: - Temporary 6-Digit Pairing (P2-4, Unauthenticated Desktop Claimer)

    @ViewBuilder private var temporaryPairingSection: some View {
        HTSettingsGroup(l.text("临时跨端剪贴板匹配（免登录 · 24 小时有效）", "Temporary Clipboard Pairing (No Sign-In · 24h)")) {
            Text(l.text(
                "在陌生或公用 Mac 上无需登录完整账号：打开已登录 HeyType 的手机端生成 6 位匹配码，核对 6 位校验短语（SAS）后即可建立端到端加密的临时剪贴板通道，断开即销毁全部密钥与令牌。",
                "Use E2EE clipboard relay without signing in on this Mac: generate a 6-digit code on your signed-in phone, verify the 6-digit SAS code, and disconnect anytime to wipe all temporary keys."
            ))
            .foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

            switch cloud.pairingState {
            case .idle, .failed:
                HStack(spacing: 8) {
                    BorderedEntry(
                        prompt: l.text("输入手机上的 6 位匹配码", "Enter 6-digit pairing code"),
                        text: $pairingCodeDraft,
                        symbol: "link.badge.plus"
                    )
                    .frame(maxWidth: 230)
                    .onSubmit { submitPairingCode() }

                    Button(l.text("发起临时连接", "Connect")) {
                        submitPairingCode()
                    }
                    .buttonStyle(HTButtonStyle(primary: true))
                    .disabled(pairingCodeDraft.filter(\.isNumber).count != 6 || model.settings.pureOfflineMode)
                }
                if case .failed(let msg) = cloud.pairingState {
                    Text(msg).font(.callout).foregroundStyle(.red)
                }
            case .claiming:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(l.text("正在建立安全握手…", "Establishing X25519 handshake…"))
                        .foregroundStyle(HTTheme.muted)
                    Spacer()
                    Button(l.text("取消", "Cancel")) { cloud.onCancelPairing() }
                }
            case .awaitingApproval(let sas):
                VStack(alignment: .leading, spacing: 8) {
                    if let sas {
                        HStack(spacing: 12) {
                            Text(l.text("请在手机端核对校验码：", "Verify SAS on your phone:"))
                                .foregroundStyle(HTTheme.muted)
                            Text(sas)
                                .font(.system(size: 22, weight: .bold, design: .monospaced))
                                .foregroundStyle(HTTheme.accent)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 4)
                                .background(HTTheme.mint, in: RoundedRectangle(cornerRadius: 8))
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(l.text("正在等待手机端响应随机数…", "Waiting for phone nonce…"))
                                .foregroundStyle(HTTheme.muted)
                        }
                    }
                    HStack {
                        Text(l.text("确认两边数字完全一致后，在手机上点击「允许连接」。",
                                    "Confirm the digits match on both devices, then tap Approve on your phone."))
                            .font(.caption)
                            .foregroundStyle(HTTheme.muted)
                        Spacer()
                        Button(l.text("取消", "Cancel")) { cloud.onCancelPairing() }
                    }
                }
            case .active(let label, let expiresAt):
                HStack(spacing: 10) {
                    Image(systemName: "lock.laptopcomputer")
                        .foregroundStyle(HTTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l.text("已建立临时加密剪贴板（\(label)）", "Temporary E2EE clipboard active (\(label))"))
                            .font(.system(size: 13, weight: .semibold))
                        Text(l.text("权限范围：仅剪贴板（clipboard_only）· 到期时间 \(CloudDate.text(expiresAt, l))",
                                    "Scope: clipboard_only · Expires \(CloudDate.text(expiresAt, l))"))
                            .font(.caption)
                            .foregroundStyle(HTTheme.muted)
                    }
                    Spacer()
                    Button(l.text("断开并清除密钥", "Disconnect & Wipe"), role: .destructive) {
                        cloud.onDisconnectTemporaryPairing()
                    }
                    .foregroundStyle(.red)
                }
                .padding(10)
                .background(HTTheme.mint, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func submitPairingCode() {
        let digits = pairingCodeDraft.filter(\.isNumber)
        guard digits.count == 6 else { return }
        cloud.onClaimPairingCode(digits)
    }

    // MARK: - Signed In

    @ViewBuilder private func signedInBody(_ account: AccountSummary) -> some View {
        if cloud.upgradeRequired {
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.circle.fill").foregroundStyle(.orange)
                Text(DictationError.upgradeRequired.description(in: l))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(l.text("检查更新…", "Check for updates…")) {
                    model.settingsPage = .version
                    model.onCheckUpdates()
                }
            }
            .padding(12)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        }

        HTSettingsGroup(l.text("当前账号", "Signed-in account")) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.email).font(.system(size: 15, weight: .semibold)).textSelection(.enabled)
                    if let line = cloud.usageLine(l) {
                        Text(line).font(.callout).foregroundStyle(HTTheme.muted)
                    }
                }
                Spacer()
                Button(l.text("我的用量…", "My Usage…")) {
                    cloud.showUsageSheet = true
                    cloud.onLoadUsage(cloud.usagePeriod)
                }
                Button {
                    cloud.onRefresh()
                } label: {
                    Label(l.text("刷新", "Refresh"), systemImage: "arrow.clockwise")
                }
            }

            if let usage = cloud.usage {
                ProgressView(value: min(1.0, usage.percentValue / 100.0))
                    .tint(usage.percentValue >= 90 ? .orange : HTTheme.accent)
                DisclosureGroup(l.text("本周用量明细", "Weekly usage details"), isExpanded: $showUsageDetails) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(cloud.usageDetails(l), id: \.self) { line in
                            Text(line).font(.callout).foregroundStyle(HTTheme.muted).monospacedDigit()
                        }
                    }
                    .padding(.top, 6)
                }
            }
            debugServerBanner
        }

        HTSettingsGroup(l.text("多设备同步", "Sync")) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(l.text("词典同步", "Dictionary sync")).font(.headline)
                    Text(l.text("在登录此账号的设备间合并个人词条与学习记录。",
                                "Merge personal terms and learned words across devices on this account."))
                        .font(.callout).foregroundStyle(HTTheme.muted)
                }
                Spacer()
                if !cloud.featureAvailable(.dictionarySync) {
                    unavailableBadge
                } else {
                    Toggle("", isOn: Binding(
                        get: { cloud.dictionarySyncWanted },
                        set: { cloud.onSetDictionarySync($0) }
                    ))
                    .labelsHidden()
                }
            }

            Divider()

            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(l.text("此 Mac 的历史同步", "History sync on this Mac")).font(.headline)
                    Text(l.text("按设备独立开关，默认关闭。仅同步文字、时间、应用名与模型信息，不含录音。",
                                "Per-device switch, off by default. Syncs text, timestamps, app name and model info — never audio."))
                        .font(.callout).foregroundStyle(HTTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if !cloud.featureAvailable(.historySync) {
                    unavailableBadge
                } else {
                    Toggle("", isOn: Binding(
                        get: { cloud.historySyncOn },
                        set: { wantOn in
                            if wantOn {
                                cloud.onSetHistorySync(true, false)
                            } else {
                                confirmDisableHistorySync = true
                            }
                        }
                    ))
                    .labelsHidden()
                }
            }

            Divider()

            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(l.text("常用语同步", "Snippets sync")).font(.headline)
                    Text(l.text("跨设备同步快捷触发短语（当前共 \(model.snippetEntries.count) 条）。",
                                "Sync quick trigger snippets across devices (\(model.snippetEntries.count) saved)."))
                        .font(.callout).foregroundStyle(HTTheme.muted)
                }
                Spacer()
                Button(l.text("管理常用语…", "Manage…")) {
                    model.settingsPage = .personalization
                }
                .controlSize(.small)
                if !cloud.featureAvailable(.snippetsSync) {
                    unavailableBadge
                } else {
                    Toggle("", isOn: Binding(
                        get: { model.settings.snippetsSyncEnabled },
                        set: { cloud.onSetSnippetsSync($0) }
                    ))
                    .labelsHidden()
                }
            }
        }

        clipboardRelaySection

        HTSettingsGroup(l.text("已登录设备", "Devices")) {
            if cloud.activeDevices.isEmpty {
                Text(l.text("正在获取设备列表…", "Loading devices…")).foregroundStyle(HTTheme.muted)
            } else {
                ForEach(cloud.activeDevices) { device in
                    let isCurrent = cloud.isCurrentDevice(device)
                    HStack(spacing: 10) {
                        Image(systemName: device.platform == "ios" ? "iphone" : "laptopcomputer")
                            .frame(width: 20)
                            .foregroundStyle(HTTheme.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(device.name).font(.system(size: 13, weight: .medium))
                                if isCurrent {
                                    Text(l.text("当前设备", "This Mac"))
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(HTTheme.accent)
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(HTTheme.mint, in: Capsule())
                                }
                            }
                            Text(deviceSubtitle(device))
                                .font(.caption).foregroundStyle(HTTheme.muted)
                        }
                        Spacer()
                        Button(l.text("改名…", "Rename…")) {
                            deviceNameDraft = device.name
                            renamingDevice = device
                        }
                        if !isCurrent {
                            Button(l.text("移除…", "Remove…"), role: .destructive) {
                                removingDevice = device
                            }
                            .foregroundStyle(.red)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }

        HTSettingsGroup(l.text("隐私说明与已同意项", "Privacy & consents")) {
            ForEach(ConsentKind.allCases, id: \.self) { kind in
                let accepted = account.consentVersion(kind)
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(kind.title(l)).font(.system(size: 13, weight: .medium))
                            if let accepted {
                                Text(l.text("已同意 \(accepted)", "Accepted \(accepted)"))
                                    .font(.caption)
                                    .foregroundStyle(HTTheme.accent)
                            } else {
                                Text(l.text("未同意", "Not granted"))
                                    .font(.caption)
                                    .foregroundStyle(HTTheme.muted)
                            }
                        }
                        Text(kind.summary(l)).font(.caption).foregroundStyle(HTTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(l.text("查看", "View")) { cloud.onInspectLegal(kind) }
                    if accepted != nil {
                        Button(l.text("撤回…", "Withdraw…")) { withdrawingConsent = kind }
                    }
                }
                .padding(.vertical, 3)
            }
        }

        HTSettingsGroup(l.text("账号操作", "Account actions")) {
            HStack(spacing: 12) {
                Button(l.text("退出登录…", "Sign Out…")) { confirmSignOut = true }
                Spacer()
                Button(l.text("删除账号…", "Delete Account…"), role: .destructive) {
                    showDeleteSheet = true
                }
                .foregroundStyle(.red)
            }
        }
        // Alerts & sheets for AccountPage
        .alert(l.text("关闭此 Mac 的历史同步？", "Turn off history sync on this Mac?"),
               isPresented: $confirmDisableHistorySync) {
            Button(l.text("关闭并清除其他设备副本", "Turn Off & Clear Other Devices' Copies"), role: .destructive) {
                cloud.onSetHistorySync(false, true)
            }
            Button(l.text("关闭但保留本机副本", "Turn Off & Keep Local Copies")) {
                cloud.onSetHistorySync(false, false)
            }
            Button(l.text("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(l.text("关闭后服务端将删除这台 Mac 上传的全部云端历史，并停止同步。本机原有的录音和历史不受影响。",
                        "Turning off deletes all cloud history uploaded from this Mac and stops syncing. This Mac's own recordings and history remain untouched."))
        }
        .alert(l.text("退出 HeyType 账号？", "Sign out of HeyType?"), isPresented: $confirmSignOut) {
            Button(l.text("退出并保留在本机", "Sign Out & Keep on This Mac")) {
                cloud.onSignOut(false)
            }
            Button(l.text("退出并删除此账号同步来的数据", "Sign Out & Remove Synced Copies"), role: .destructive) {
                cloud.onSignOut(true)
            }
            Button(l.text("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(l.text("已合并的本机词典会保留。你可以选择保留或删除其他设备同步到本机的历史副本。",
                        "Your merged dictionary stays on this Mac. Choose whether to keep or remove history copies synced from other devices."))
        }
        .alert(l.text("撤回此项同意？", "Withdraw consent?"),
               isPresented: Binding(get: { withdrawingConsent != nil }, set: { if !$0 { withdrawingConsent = nil } }),
               presenting: withdrawingConsent) { kind in
            Button(l.text("撤回同意", "Withdraw"), role: .destructive) {
                cloud.onWithdrawConsent(kind)
            }
            Button(l.text("取消", "Cancel"), role: .cancel) {}
        } message: { kind in
            switch kind {
            case .privacy:
                Text(l.text("撤回隐私说明同意将立即在这台 Mac 上退出登录。",
                            "Withdrawing the privacy agreement will sign out of HeyType on this Mac immediately."))
            case .cloudAudio:
                Text(l.text("撤回后将切回使用自己的 API Key，再次使用 HeyType 云端时需重新同意。",
                            "HeyType will switch back to your own API key until you accept cloud audio processing again."))
            case .historySync:
                Text(l.text("撤回后将关闭历史同步，删除这台 Mac 在云端的历史并清除本机中其他设备的历史副本。",
                            "This turns off history sync, deletes this Mac's cloud history, and clears other devices' copies on this Mac."))
            }
        }
        .alert(l.text("移除设备？", "Remove device?"),
               isPresented: Binding(get: { removingDevice != nil }, set: { if !$0 { removingDevice = nil } }),
               presenting: removingDevice) { device in
            Button(l.text("移除并删除该设备的云端历史", "Remove & Delete Its Cloud History"), role: .destructive) {
                cloud.onRemoveDevice(device.id, true)
            }
            Button(l.text("仅移除设备", "Remove Device Only")) {
                cloud.onRemoveDevice(device.id, false)
            }
            Button(l.text("取消", "Cancel"), role: .cancel) {}
        } message: { device in
            Text(l.text("移除「\(device.name)」后，该设备上的登录会话将立即失效。",
                        "Removing “\(device.name)” revokes its sign-in session immediately."))
        }
        .sheet(item: $renamingDevice) { device in
            DeviceRenameSheet(
                currentName: device.name,
                draft: $deviceNameDraft,
                language: l,
                onCancel: { renamingDevice = nil },
                onSave: { newName in
                    renamingDevice = nil
                    cloud.onRenameDevice(device.id, newName)
                }
            )
        }
        .sheet(isPresented: $showDeleteSheet) {
            DeleteAccountSheet(
                email: account.email,
                language: l,
                onCancel: { showDeleteSheet = false },
                onConfirm: {
                    showDeleteSheet = false
                    cloud.onDeleteAccount()
                }
            )
        }
    }

    // MARK: - Helpers

    @ViewBuilder private var clipboardRelaySection: some View {
        HTSettingsGroup(l.text("端到端加密跨端剪贴板", "End-to-End Encrypted Clipboard Relay")) {
            if !cloud.featureAvailable(.clipboardRelay) {
                HStack {
                    Text(l.text("服务端尚未对此账号开启跨端剪贴板功能。", "Clipboard relay is not enabled on the server yet."))
                        .foregroundStyle(HTTheme.muted)
                    Spacer()
                    unavailableBadge
                }
            } else {
                Toggle(
                    l.text("开启跨设备剪贴板接力（AES-256-GCM 端到端加密，服务端零明文）",
                           "Enable E2EE Clipboard Relay across devices (AES-256-GCM)"),
                    isOn: $model.settings.clipboardRelayEnabled
                )
                Toggle(
                    l.text("同时同步截图与复制的图片（PNG / JPEG ≤ 10 MB）",
                           "Also relay screenshots & copied images (PNG / JPEG ≤ 10 MB)"),
                    isOn: $model.settings.clipboardRelayImages
                )
                .disabled(!model.settings.clipboardRelayEnabled)

                if cloud.clipboardKeyMismatch {
                    HStack(spacing: 8) {
                        Image(systemName: "key.slash.fill").foregroundStyle(.orange)
                        Text(l.text("检测到远端剪贴板密钥不一致，无法解密。请导入另一台设备的 55 位恢复码。",
                                    "Remote clipboard key mismatch. Import the 55-character recovery code from your other device."))
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(
                            cloud.hasClipboardKey
                                ? l.text("本机已配置端到端加密主密钥", "E2EE master key configured on this Mac")
                                : l.text("尚未生成或导入加密主密钥", "No E2EE master key configured yet"),
                            systemImage: cloud.hasClipboardKey ? "checkmark.shield.fill" : "key"
                        )
                        .foregroundStyle(cloud.hasClipboardKey ? HTTheme.accent : HTTheme.muted)

                        Spacer()

                        if !cloud.hasClipboardKey {
                            Button(l.text("生成新主密钥", "Generate Key")) {
                                cloud.onGenerateClipboardKey()
                                showRecoverySecret = true
                            }
                            .buttonStyle(HTButtonStyle(primary: true))
                            .controlSize(.small)
                        } else {
                            Button(showRecoverySecret
                                   ? l.text("隐藏恢复码", "Hide Recovery Code")
                                   : l.text("查看恢复码 / 配对串", "Show Recovery Code")) {
                                showRecoverySecret.toggle()
                            }
                            .controlSize(.small)
                        }

                        Button(l.text("导入恢复码…", "Import Code…")) {
                            showImportRecovery.toggle()
                            recoveryImportDraft = ""
                        }
                        .controlSize(.small)
                    }

                    if showRecoverySecret, let code = cloud.clipboardRecoveryCode {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(l.text("55 位恢复码（在其他设备输入以共享剪贴板主密钥）：",
                                        "55-character recovery code (enter on your other devices):"))
                                .font(.caption)
                                .foregroundStyle(HTTheme.muted)
                            Text(code)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 8))
                            if let qr = cloud.clipboardQRString {
                                HStack {
                                    Text(l.text("扫码载荷已就绪（\(qr.prefix(24))…）", "QR URI ready (\(qr.prefix(24))…)"))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(HTTheme.muted)
                                    Spacer()
                                    Button(l.text("复制恢复码", "Copy Recovery Code")) {
                                        MacClipboardPauseGate.shared.beginPause()
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(code, forType: .string)
                                        MacClipboardPauseGate.shared.endPause(currentChangeCount: NSPasteboard.general.changeCount)
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                    }

                    if showImportRecovery {
                        HStack(spacing: 8) {
                            BorderedEntry(
                                prompt: l.text("粘贴 55 位恢复码或 heytype-clip:v1: 串", "Paste 55-char recovery code or heytype-clip:v1: URI"),
                                text: $recoveryImportDraft,
                                symbol: "key.horizontal"
                            )
                            Button(l.text("确认导入", "Import")) {
                                if cloud.onImportClipboardKey(recoveryImportDraft) {
                                    showImportRecovery = false
                                    recoveryImportDraft = ""
                                }
                            }
                            .buttonStyle(HTButtonStyle(primary: true))
                            .controlSize(.small)
                        }
                    }

                    if let msg = cloud.clipboardStatusMessage {
                        Text(msg).font(.caption).foregroundStyle(HTTheme.muted)
                    }
                }
            }
        }
    }

    private var unavailableBadge: some View {
        Text(l.text("暂不可用", "Unavailable"))
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(HTTheme.muted)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(HTTheme.rail, in: Capsule())
    }

    @ViewBuilder private var debugServerBanner: some View {
        if !cloud.serverDescription.isEmpty {
            Text(l.text("自定义服务器：\(cloud.serverDescription)",
                        "Custom API server: \(cloud.serverDescription)"))
                .font(.caption.monospaced())
                .foregroundStyle(HTTheme.muted)
        }
    }

    private func benefitRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(HTTheme.accent)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(HTTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func deviceSubtitle(_ device: CloudDevice) -> String {
        var parts: [String] = []
        if let model = device.model, !model.isEmpty { parts.append(model) }
        if device.historySync == true { parts.append(l.text("已开启历史同步", "History sync on")) }
        if let seen = device.lastSeenAt {
            parts.append(l.text("最近活跃 \(CloudDate.text(Date(cloudMillis: seen), l))",
                                "Active \(CloudDate.text(Date(cloudMillis: seen), l))"))
        }
        return parts.isEmpty ? (device.platform ?? "Mac") : parts.joined(separator: " · ")
    }

    private func isPlausibleEmail(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let at = s.firstIndex(of: "@") else { return false }
        return at > s.startIndex && s[s.index(after: at)...].contains(".")
    }

    private func requestCode() {
        let clean = emailDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPlausibleEmail(clean), !cloud.signInBusy else { return }
        codeDraft = ""
        cloud.onStartSignIn(clean)
    }

    private func verifyCode(for email: String) {
        let code = codeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, !cloud.signInBusy else { return }
        cloud.onVerify(email, code)
    }
}

// MARK: - Device Rename Sheet

@MainActor private struct DeviceRenameSheet: View {
    let currentName: String
    @Binding var draft: String
    let language: InterfaceLanguage
    let onCancel: () -> Void
    let onSave: (String) -> Void

    var body: some View {
        let trimmed = String(draft.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        VStack(alignment: .leading, spacing: 14) {
            Text(language.text("修改设备名称", "Rename device"))
                .font(.system(size: 19, weight: .semibold))
            BorderedEntry(prompt: currentName, text: $draft, symbol: "laptopcomputer", autofocus: true)
                .onSubmit { if !trimmed.isEmpty { onSave(trimmed) } }
            Text(language.text("最多 40 个字符，修改后会同步到其他设备。",
                               "Up to 40 characters. Synced across your account."))
                .font(.caption).foregroundStyle(HTTheme.muted)
            HStack {
                Spacer()
                Button(language.text("取消", "Cancel"), action: onCancel)
                    .buttonStyle(HTButtonStyle()).keyboardShortcut(.cancelAction)
                Button(language.text("保存", "Save")) { onSave(trimmed) }
                    .buttonStyle(HTButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 360)
        .background(HTTheme.paper)
    }
}

// MARK: - Secondary Confirmation for Account Deletion (design 5.3)

@MainActor private struct DeleteAccountSheet: View {
    let email: String
    let language: InterfaceLanguage
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @State private var confirmation = ""

    var body: some View {
        let keyword = AccountDeletionConfirmation.keyword(language)
        let allowed = AccountDeletionConfirmation.matches(confirmation, language: language)
        VStack(alignment: .leading, spacing: 14) {
            Text(language.text("永久删除 HeyType 账号？", "Permanently delete HeyType account?"))
                .font(.system(size: 19, weight: .bold))
            Text(language.text(
                "将永久删除账号 \(email) 在云端的词典、同步历史、设备记录与用量配额，且所有设备立即退出登录。本机已有的录音和本地词典不会删除。",
                "This permanently deletes cloud dictionary, synced history, devices and quota for \(email), and signs out all devices. Recordings and local dictionary on this Mac stay intact."
            ))
            .font(.callout)
            .foregroundStyle(HTTheme.muted)
            .fixedSize(horizontal: false, vertical: true)

            Text(language.text("请输入「\(keyword)」以确认操作：",
                               "Type “\(keyword)” to confirm:"))
                .font(.system(size: 13, weight: .medium))
            BorderedEntry(prompt: keyword, text: $confirmation, autofocus: true)
            HStack {
                Spacer()
                Button(language.text("取消", "Cancel"), action: onCancel)
                    .buttonStyle(HTButtonStyle()).keyboardShortcut(.cancelAction)
                Button(language.text("永久删除账号", "Delete Account"), role: .destructive, action: onConfirm)
                    .buttonStyle(HTButtonStyle(primary: true))
                    .disabled(!allowed)
            }
        }
        .padding(24)
        .frame(width: 420)
        .background(HTTheme.paper)
    }
}

// MARK: - Server-Fetched Legal Consent Sheet (design 5.4)

@MainActor struct LegalConsentSheet: View {
    @ObservedObject var model: PreferencesModel
    let prompt: CloudAccountModel.ConsentPrompt
    let readOnly: Bool
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(prompt.text?.title ?? prompt.kind.title(l))
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                if let version = prompt.text?.version {
                    Text(l.text("版本 \(version)", "v\(version)"))
                        .font(.caption.monospaced())
                        .foregroundStyle(HTTheme.muted)
                }
            }

            if prompt.failed {
                VStack(spacing: 12) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 28))
                        .foregroundStyle(.orange)
                    Text(l.text("无法加载隐私说明，请检查网络后重试。",
                                "Unable to load the privacy notice. Check your network connection and try again."))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(HTTheme.ink)
                }
                .frame(maxWidth: .infinity, minHeight: 220)
                .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 12))
            } else if let text = prompt.text {
                ScrollView {
                    MarkdownDocumentView(markdown: text.contentMarkdown)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .frame(minHeight: 240, maxHeight: 340)
                .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 12))
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(l.text("正在从服务端加载说明…", "Loading notice from server…"))
                        .font(.callout).foregroundStyle(HTTheme.muted)
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            }

            HStack {
                if prompt.failed && !readOnly {
                    Button(l.text("重试", "Retry")) { model.cloud.onRetryConsentText() }
                        .buttonStyle(HTButtonStyle())
                }
                Spacer()
                if readOnly {
                    Button(l.text("关闭", "Close")) { model.cloud.viewingLegal = nil }
                        .buttonStyle(HTButtonStyle(primary: true))
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button(prompt.kind == .privacy
                           ? l.text("不同意并退出", "Decline & Sign Out")
                           : l.text("暂不同意", "Not Now")) {
                        model.cloud.onAnswerConsent(false)
                    }
                    .buttonStyle(HTButtonStyle())
                    .disabled(prompt.busy)

                    Button(prompt.busy ? l.text("提交中…", "Submitting…") : l.text("同意并继续", "Agree & Continue")) {
                        model.cloud.onAnswerConsent(true)
                    }
                    .buttonStyle(HTButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(prompt.text == nil || prompt.failed || prompt.busy)
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(HTTheme.paper)
        .interactiveDismissDisabled(!readOnly)
    }
}

struct MarkdownDocumentView: View {
    let markdown: String

    private struct Block: Identifiable {
        let id = UUID()
        let headingLevel: Int
        let bullet: Bool
        let content: String
    }

    private var blocks: [Block] {
        var output: [Block] = []
        var paragraph: [String] = []
        func flush() {
            guard !paragraph.isEmpty else { return }
            output.append(Block(headingLevel: 0, bullet: false, content: paragraph.joined(separator: " ")))
            paragraph.removeAll()
        }
        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                flush()
                continue
            }
            if line.hasPrefix("### ") {
                flush()
                output.append(Block(headingLevel: 3, bullet: false, content: String(line.dropFirst(4))))
            } else if line.hasPrefix("## ") {
                flush()
                output.append(Block(headingLevel: 2, bullet: false, content: String(line.dropFirst(3))))
            } else if line.hasPrefix("# ") {
                flush()
                output.append(Block(headingLevel: 1, bullet: false, content: String(line.dropFirst(2))))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                flush()
                output.append(Block(headingLevel: 0, bullet: true, content: String(line.dropFirst(2))))
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return output
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                if block.headingLevel > 0 {
                    inlineText(block.content)
                        .font(.system(size: block.headingLevel == 1 ? 17 : block.headingLevel == 2 ? 15 : 14,
                                      weight: .semibold))
                        .padding(.top, 4)
                } else if block.bullet {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("•").foregroundStyle(HTTheme.muted)
                        inlineText(block.content).font(.system(size: 13)).lineSpacing(3)
                    }
                } else {
                    inlineText(block.content).font(.system(size: 13)).lineSpacing(4)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inlineText(_ value: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: value,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(value)
    }
}

// MARK: - First-Login Merge Wizard (design 5.5)

@MainActor struct FirstLoginMergeWizardSheet: View {
    @ObservedObject var model: PreferencesModel
    @State private var syncDictionary = true
    @State private var syncHistory = false
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        let localTermCount = model.dictionaryEntries.count
        let dictAvailable = model.cloud.featureAvailable(.dictionarySync)
        let histAvailable = model.cloud.featureAvailable(.historySync)

        VStack(alignment: .leading, spacing: 16) {
            Text(l.text("设置这台 Mac 的云端同步", "Set up sync on this Mac"))
                .font(.system(size: 20, weight: .bold))
            Text(l.text("登录前在本机产生的词条与历史记录，在开启同步后会归属到当前设备。",
                        "Words and history created on this Mac before sign-in will be attributed to this Mac when synced."))
                .font(.callout)
                .foregroundStyle(HTTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 14) {
                Toggle(isOn: Binding(
                    get: { dictAvailable && syncDictionary },
                    set: { syncDictionary = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(l.text("同步词典（将本机 \(localTermCount) 个词条与云端合并）",
                                    "Sync dictionary (merge \(localTermCount) local terms with cloud)"))
                            .font(.system(size: 14, weight: .medium))
                        if !dictAvailable {
                            Text(l.text("暂不可用", "Currently unavailable")).font(.caption).foregroundStyle(HTTheme.muted)
                        }
                    }
                }
                .disabled(!dictAvailable)

                Toggle(isOn: Binding(
                    get: { histAvailable && syncHistory },
                    set: { syncHistory = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(l.text("同步本机历史", "Sync history on this Mac"))
                            .font(.system(size: 14, weight: .medium))
                        if !histAvailable {
                            Text(l.text("暂不可用", "Currently unavailable")).font(.caption).foregroundStyle(HTTheme.muted)
                        }
                    }
                }
                .disabled(!histAvailable)

                if syncHistory && histAvailable {
                    Text(l.text(
                        "开启历史同步会上传文字、时间、应用名、来源设备与模型信息（绝不包含录音文件）。下一步将展示完整历史同步说明并单独征得你的同意；你可随时在账号页关闭并删除云端副本。",
                        "History sync uploads text, timestamps, app name, source device and model info (never audio recordings). You will review and accept a separate History Sync notice on the next step, and can turn it off anytime to delete cloud copies."
                    ))
                    .font(.caption)
                    .foregroundStyle(HTTheme.muted)
                    .padding(10)
                    .background(HTTheme.paper, in: RoundedRectangle(cornerRadius: 8))
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 12))

            HStack {
                Spacer()
                Button(l.text("完成", "Continue")) {
                    model.cloud.onFinishWizard(dictAvailable && syncDictionary, histAvailable && syncHistory)
                }
                .buttonStyle(HTButtonStyle(primary: true))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 470)
        .background(HTTheme.paper)
        .interactiveDismissDisabled(true)
    }
}

// MARK: - P1 My Usage Sheet (`GET /v1/me/usage`, numbers only — never model names or cost, design 4.6)

@MainActor struct UsageReportSheet: View {
    @ObservedObject var model: PreferencesModel
    @ObservedObject private var cloud: CloudAccountModel

    init(model: PreferencesModel) {
        self.model = model
        self.cloud = model.cloud
    }

    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(l.text("我的用量", "My Usage")).font(.system(size: 20, weight: .bold))
                Spacer()
                Picker(l.text("统计周期", "Period"), selection: Binding(
                    get: { cloud.usagePeriod },
                    set: { cloud.onLoadUsage($0) }
                )) {
                    Text(l.text("按日", "Day")).tag(UsagePeriod.day)
                    Text(l.text("按周", "Week")).tag(UsagePeriod.week)
                    Text(l.text("按月", "Month")).tag(UsagePeriod.month)
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
                Button { cloud.showUsageSheet = false } label: {
                    Image(systemName: "xmark").frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }

            Text(l.text("按服务端记录的实际输入与输出 Token 及音频时长汇总。",
                        "Actual input/output tokens and audio seconds recorded by HeyType Cloud."))
                .font(.callout).foregroundStyle(HTTheme.muted)

            if cloud.usageLoading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 240)
            } else if let error = cloud.usageError {
                VStack(spacing: 10) {
                    Text(error).foregroundStyle(.red)
                    Button(l.text("重试", "Retry")) { cloud.onLoadUsage(cloud.usagePeriod) }
                        .buttonStyle(HTButtonStyle())
                }
                .frame(maxWidth: .infinity, minHeight: 240)
            } else if let items = cloud.usageReport?.activeItems, !items.isEmpty {
                usageBarChart(items)
                usageTable(items)
            } else {
                ContentUnavailableView(
                    l.text("暂无用量记录", "No usage yet"),
                    systemImage: "chart.bar"
                )
                .frame(maxWidth: .infinity, minHeight: 220)
            }
        }
        .padding(24)
        .frame(width: 680, height: 480)
        .background(HTTheme.paper)
    }

    private func usageBarChart(_ items: [UsageItem]) -> some View {
        let recent = Array(items.suffix(10))
        let peak = max(1, recent.map(\.totalTokens).max() ?? 1)
        return HStack(alignment: .bottom, spacing: 12) {
            ForEach(recent, id: \.period) { item in
                VStack(spacing: 6) {
                    Spacer(minLength: 0)
                    RoundedRectangle(cornerRadius: 5)
                        .fill(HTTheme.accent)
                        .frame(maxWidth: 42)
                        .frame(height: max(6, CGFloat(item.totalTokens) / CGFloat(peak) * 84))
                        .help("\(item.period): \(num(item.totalTokens)) tokens")
                    Text(shortPeriod(item.period))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(HTTheme.muted)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 116)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(HTTheme.rail, in: RoundedRectangle(cornerRadius: 10))
    }

    private func usageTable(_ items: [UsageItem]) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(l.text("周期", "Period")).frame(width: 108, alignment: .leading)
                    Spacer(minLength: 8)
                    Text(l.text("请求数", "Requests")).frame(width: 64, alignment: .trailing)
                    Text(l.text("输入 Token", "Input")).frame(width: 92, alignment: .trailing)
                    Text(l.text("输出 Token", "Output")).frame(width: 92, alignment: .trailing)
                    Text(l.text("合计 Token", "Total")).frame(width: 98, alignment: .trailing)
                    Text(l.text("音频（秒）", "Audio (s)")).frame(width: 74, alignment: .trailing)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(HTTheme.muted)
                .padding(.vertical, 8).padding(.horizontal, 12)
                Divider()
                ForEach(Array(items.reversed()), id: \.period) { item in
                    HStack(spacing: 8) {
                        Text(item.period).frame(width: 108, alignment: .leading)
                        Spacer(minLength: 8)
                        Text(num(item.requests)).frame(width: 64, alignment: .trailing)
                        Text(num(item.inputTokens)).frame(width: 92, alignment: .trailing)
                        Text(num(item.outputTokens)).frame(width: 92, alignment: .trailing)
                        Text(num(item.totalTokens)).fontWeight(.medium).frame(width: 98, alignment: .trailing)
                        Text(num(item.audioSeconds)).frame(width: 74, alignment: .trailing)
                    }
                    .font(.system(size: 12).monospacedDigit())
                    .padding(.vertical, 7).padding(.horizontal, 12)
                    Divider()
                }
            }
        }
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(HTTheme.line) }
    }

    private func num(_ value: Int64) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US")))
    }

    private func shortPeriod(_ value: String) -> String {
        let parts = value.split(separator: "-")
        if parts.count == 3 { return "\(parts[1])-\(parts[2])" }
        if parts.count == 2, parts[1].hasPrefix("W") { return String(parts[1]) }
        return value
    }
}
