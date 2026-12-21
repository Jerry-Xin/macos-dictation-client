import AppKit
import DictationContracts
import HeyTypeCloud
import SwiftUI

public enum HistoryPresentation {
    public static func serviceTitle(for attempt: HistoryAttempt?, fallback: ProviderID, language l: InterfaceLanguage) -> String {
        switch attempt?.route {
        case .cloud: l.text("HeyType 云端", "HeyType Cloud")
        case .offline:
            attempt?.models.contains(where: { $0.hasPrefix("zipformer") }) == true
                ? l.text("Zipformer 中英离线", "Zipformer Offline")
                : l.text("Apple 本机离线", "Apple On-Device")
        case .byok, nil: (attempt?.provider ?? fallback).title
        }
    }

    public static func displayedModels(for attempt: HistoryAttempt) -> [String] {
        attempt.route == .cloud ? [] : attempt.models
    }

    public static func attemptDescription(index: Int, attempt: HistoryAttempt, language l: InterfaceLanguage) -> String {
        let label = index == 0 ? l.text("首次", "First") : l.text("重试 \(index)", "Retry \(index)")
        let service = serviceTitle(for: attempt, fallback: attempt.provider, language: l)
        return ([label, service, attempt.mode.title(in: l)] + displayedModels(for: attempt)).joined(separator: " · ")
    }

    public static func displayedCorrectionModel(_ submission: HistorySubmission?) -> String? {
        guard let model = submission?.correctionModel, !model.isEmpty, model != CloudSpeechProvider.learnModel else {
            return nil
        }
        return model
    }
    static func difference(_ original: String, _ final: String) -> String? {
        guard original != final else { return nil }
        let left = Array(original), right = Array(final)
        var head = 0, tail = 0
        while head < min(left.count, right.count), left[head] == right[head] { head += 1 }
        while tail + head < min(left.count, right.count), left[left.count - 1 - tail] == right[right.count - 1 - tail] { tail += 1 }
        func word(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_") }
        // Include word boundaries, e.g. Cloud → Claude, instead of just the changed letters.
        if head < left.count, head < right.count, word(left[head]), word(right[head]) {
            while head > 0, word(left[head - 1]) { head -= 1 }
        }
        if tail > 0, left.count > tail, right.count > tail, word(left[left.count-tail-1]), word(right[right.count-tail-1]) {
            while tail > 0, word(left[left.count - tail]) { tail -= 1 }
        }
        let a = String(left[head..<(left.count-tail)])
        let b = String(right[head..<(right.count-tail)])
        return "\(a.isEmpty ? "∅" : a) → \(b.isEmpty ? "∅" : b)"
    }

    static func selectedForExport(_ entry: HistoryEntry) -> Bool {
        entry.status == .success && entry.submission != nil && entry.hasAudio
    }
}

private func vocabularySummary(total: Int, used: Int, note: String?, language l: InterfaceLanguage) -> String {
    let reason: String = switch note {
    case "budget": l.text(" · 请求长度限制", " · Request size limit")
    case "format": l.text(" · 已跳过不兼容词条", " · Unsupported terms skipped")
    case "dedup": l.text(" · 已去重", " · Duplicates skipped")
    case "capacity": l.text(" · 按添加顺序取最近词条", " · Latest additions")
    default: ""
    }
    return l.text("\(used) 条（本机 \(total) 条）", "\(used) of \(total) local terms") + reason
}

struct HistoryDetails: View {
    let id: UUID
    @State private var combinedOriginal: String?
    @State private var confirmingLearning = false
    @ObservedObject var model: PreferencesModel
    @ObservedObject var player: HistoryPlayer
    @Environment(\.dismiss) private var dismiss
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(l.text("查看全部内容", "Transcript details")).font(.title2.bold())
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 26, height: 26) }
                    .keyboardShortcut(.cancelAction).buttonStyle(.plain).accessibilityLabel(l.text("关闭", "Close"))
            }
            if let e = model.history.first(where: { $0.id == id }) {
                let isRemote = e.isRemote(localDevice: model.cloud.localDevice)
                let deviceName = model.cloud.deviceName(e.deviceID, l)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !isRemote && e.hasAudio {
                            if player.current == e.id { PlaybackStrip(id: id, player: player, model: model) }
                            else {
                                Button { player.toggle(id, model: model) } label: {
                                    Label(l.text("播放录音", "Play recording"), systemImage: "play.fill")
                                }.buttonStyle(HTButtonStyle())
                            }
                        } else if isRemote {
                            Text(l.text("录音保存在 \(deviceName) 上", "Recording is stored on \(deviceName)"))
                                .foregroundStyle(HTTheme.muted)
                        } else {
                            Text(l.text("无可用录音", "No recording available")).foregroundStyle(HTTheme.muted)
                        }
                        block(l.text("原始识别", "Original result"), e.line(l), copy: !e.text.isEmpty)
                        if let transcript = e.original?.transcript, transcript != e.text {
                            block(l.text("转录中间稿", "Transcription step"), transcript)
                        }
                        submission(e)
                            .task(id: e.submission?.entryIDs) {
                                combinedOriginal = nil
                                guard let value = e.submission, value.original == nil, value.entryIDs.count > 1 else { return }
                                let group = try? await model.historyRecords(value.entryIDs)
                                if !Task.isCancelled { combinedOriginal = group?.map(\.text).joined() }
                            }
                        Divider()
                        metadata(e)
                        if e.attempts.count > 1 {
                            Divider()
                            Text(l.text("识别与重试记录", "Recognition attempts")).font(.headline)
                            ForEach(Array(e.attempts.enumerated()), id: \.element.id) { index, attempt in
                                let description = HistoryPresentation.attemptDescription(index: index, attempt: attempt, language: l)
                                block(description, attemptText(attempt), copy: !attempt.text.isEmpty)
                                termCount(attempt)
                            }
                        }
                    }.padding(.trailing, 12).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { Text(l.text("记录已删除或过期。", "Record expired or deleted.")) }
        }.padding(24).frame(width: 550, height: 480).background(HTTheme.paper)
    }

    private func attemptText(_ item: HistoryAttempt) -> String {
        if !item.text.isEmpty { return item.text }
        if let error = item.error { return error }
        return item.status == .silent ? l.text("音频无声", "Silent audio") : l.text("未识别到文字", "No transcript")
    }

    @ViewBuilder private func submission(_ entry: HistoryEntry) -> some View {
        if let value = entry.submission {
            let action = value.action == "search" ? l.text("搜索", "Search") :
                (value.action == "enter" ? l.text("回车提交", "Return") : l.text("发送", "Send"))
            let count = value.entryIDs.count
            let suffix = count > 1 ? l.text(" · 本次提交共 \(count) 段", " · \(count) recordings") : ""
            let original = value.original ?? (count == 1 ? entry.text : combinedOriginal)
            if count > 1, let original { block(l.text("合并原稿", "Combined original"), original) }
            if original == nil {
                block(l.text("最终使用", "Final text") + " · " + action + suffix, value.text)
            } else if let original, let difference = HistoryPresentation.difference(original, value.text) {
                block(l.text("最终使用", "Final text") + " · " + action + suffix, value.text)
                Text(difference).foregroundStyle(HTTheme.accent).textSelection(.enabled)
                    .padding(10).background(HTTheme.mint, in: RoundedRectangle(cornerRadius: 9))
            } else {
                block(l.text("最终使用", "Final text") + " · " + action + suffix,
                      l.text("与原始识别相同", "Unchanged"), copy: false)
            }
            if model.learningIDs.contains(entry.id) {
                HStack { ProgressView().controlSize(.small); Text(l.text("正在学习纠正…", "Learning correction…")) }
            } else if let route = value.learning {
                field(l.text("词典学习", "Learning"), learningTitle(route))
            }
            if let model = HistoryPresentation.displayedCorrectionModel(value) {
                field(l.text("纠错模型", "Correction model"), model)
            }
            if !entry.isRemote(localDevice: model.cloud.localDevice),
               entry.correctionPair(combined: combinedOriginal) != nil,
               model.settings.learnDictionaryCorrections, model.settings.saveFinalText,
               model.settings.historyRetention != .disabled {
                Button(l.text("重新学习纠正", "Retry dictionary learning")) { confirmingLearning = true }
                    .buttonStyle(HTButtonStyle())
                    .disabled(model.learningIDs.contains(entry.id))
                    .alert(l.text("重新学习纠正？", "Retry dictionary learning?"), isPresented: $confirmingLearning) {
                        Button(l.text("取消", "Cancel"), role: .cancel) {}
                        Button(l.text("重新学习", "Retry")) { model.onRelearn(entry.id) }
                    } message: {
                        if model.settings.serviceRoute == .offline {
                            Text(l.text("当前为本机离线模式，仅在这台 Mac 上对比原稿和终稿，不会发送网络请求或写回输入框。",
                                        "Offline mode is active. Both drafts are compared locally on this Mac without sending network requests or inserting text."))
                        } else if model.settings.serviceRoute == .cloud && model.cloud.signedIn && model.settings.followsProvider {
                            Text(l.text("使用 HeyType 云端对比原稿和终稿片段（各最多 512 字），不计入每周额度，不会发送录音或写回输入框。",
                                        "Compare original and final excerpts (up to 512 characters each) with HeyType Cloud. Does not count against weekly quota, send audio, or insert text."))
                        } else if let provider = model.settings.correction.engine.provider {
                            Text(l.text("使用 \(provider.title) 的 \(model.settings.correction.model) 对比原稿和终稿片段（各最多 512 字）。可能产生费用，不会发送录音或写回输入框。",
                                        "Compare original and final excerpts (up to 512 characters each) with \(model.settings.correction.model) from \(provider.title). API charges may apply. No audio or text insertion."))
                        } else {
                            Text(l.text("仅在这台 Mac 上对比原稿和终稿，不会写回输入框。",
                                        "Compare both drafts on this Mac without inserting any text."))
                        }
                    }
            }
        } else {
            Text(l.text("未确认最终内容", "Final text not confirmed")).foregroundStyle(HTTheme.muted)
        }
    }

    private func learningTitle(_ route: String) -> String {
        switch route {
        case "addedFallback": return l.text("云端请求失败，本地已添加词条", "Cloud request failed. Added on this Mac.")
        case "added": return l.text("已添加词条", "Added to dictionary")
        case "undone": return l.text("已撤销", "Undone")
        case "off": return l.text("未开启", "Off")
        case "unchanged": return l.text("无修改", "No edits")
        case "requestFailed": return l.text("云端请求失败，本地未识别出词条", "Cloud request failed. No local match.")
        case "missingKey": return l.text("缺少密钥，本地未识别出词条", "Missing API key. No local match.")
        case "duplicate": return l.text("词典中已有此词", "Already in dictionary")
        case "full": return l.text("词典已满", "Dictionary full")
        case "model": return l.text("未新增词条", "No new term")
        default: return l.text("本地处理，未新增词条", "Processed locally, no new term")
        }
    }

    @ViewBuilder private func termCount(_ attempt: HistoryAttempt) -> some View {
        if let count = attempt.vocabularySent, let total = attempt.vocabularyTotal {
            field(l.text("发送词条", "Terms sent"), vocabularySummary(total: total, used: count, note: attempt.vocabularyNote, language: l))
        }
    }

    @ViewBuilder private func metadata(_ e: HistoryEntry) -> some View {
        let result = e.original
        field(l.text("录音时间", "Recorded"), e.date.formatted(.dateTime.year().month().day().hour().minute().second().locale(Locale(identifier: l.usesChinese ? "zh_CN" : "en_US"))) + String(format: " · %.1f s", e.audioDuration))
        if e.deviceID != nil || model.cloud.signedIn {
            field(l.text("来源设备", "Device"), model.cloud.deviceName(e.deviceID, l))
        }
        if let app = e.appName { field(l.text("应用", "Application"), app) }
        field(l.text("听写模式", "Mode"), (result?.mode ?? e.mode).title(in: l))
        field(l.text("模型服务", "Provider"), HistoryPresentation.serviceTitle(for: result, fallback: e.provider, language: l))
        if let result {
            field(l.text("输入语言", "Input language"), result.language ?? l.text("自动识别", "Automatic"))
            if let target = result.target { field(l.text("翻译目标", "Translate to"), target) }
            if e.attempts.count == 1 { termCount(result) }
            let models = HistoryPresentation.displayedModels(for: result)
            if !models.isEmpty { field(l.text("听写模型", "Models"), models.joined(separator: " → ")) }
        }
        if let delivery = e.delivery {
            let status: String = switch delivery {
            case "inserted": l.text("已写入", "Inserted")
            case "pasteRequested": l.text("已请求粘贴", "Paste requested")
            case "previewRequired": l.text("未写入，可复制", "Not inserted, copy available")
            default: l.text("结果未确认", "Not confirmed")
            }
            field(l.text("写回", "Writeback"), status)
        }
    }
    private func field(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(HTTheme.muted).frame(width: 118, alignment: .leading)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func block(_ title: String, _ value: String, copy: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title).font(.callout.weight(.medium)).foregroundStyle(HTTheme.muted)
                Spacer()
                if copy {
                    Button { copyHistoryText(value) } label: { Image(systemName: "square.on.square") }
                        .buttonStyle(.plain).accessibilityLabel(l.text("复制", "Copy ") + title)
                }
            }
            Text(value).font(.system(size: 15)).lineSpacing(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct RetryView: View {
    let entry: HistoryEntry
    @ObservedObject var model: PreferencesModel
    @Environment(\.dismiss) private var dismiss
    @State private var routeChoice: ServiceRoute
    @State private var offlineEngineChoice: OfflineEngine
    @State private var provider: ProviderID
    @State private var verbatim = false
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    init(entry: HistoryEntry, model: PreferencesModel) {
        self.entry = entry
        self.model = model
        _provider = State(initialValue: entry.provider)
        let defaultCloud = model.cloud.signedIn && model.onRetryHistoryCloud != nil
            && (model.settings.serviceRoute == .cloud || entry.original?.route == .cloud)
        let defaultOffline = !defaultCloud && model.onRetryHistoryOffline != nil
            && (model.settings.serviceRoute == .offline || entry.original?.route == .offline)
        _routeChoice = State(initialValue: defaultCloud ? .cloud : (defaultOffline ? .offline : .byok))
        let defaultZipformer = model.zipformerState.isInstalled && model.onRetryHistoryZipformer != nil
            && (model.settings.offlineEngine == .zipformer
                || entry.original?.models.contains(where: { $0.hasPrefix("zipformer") }) == true)
        _offlineEngineChoice = State(initialValue: defaultZipformer ? .zipformer : .apple)
    }

    private var canOfferCloud: Bool {
        model.cloud.signedIn && model.onRetryHistoryCloud != nil
    }

    private var canOfferOffline: Bool {
        model.onRetryHistoryOffline != nil
    }

    private var usingCloud: Bool {
        canOfferCloud && routeChoice == .cloud
    }

    private var usingOffline: Bool {
        canOfferOffline && routeChoice == .offline
    }

    private var canOfferZipformerRetry: Bool {
        model.zipformerState.isInstalled && model.onRetryHistoryZipformer != nil
    }

    private var usingZipformerOffline: Bool {
        usingOffline && canOfferZipformerRetry && offlineEngineChoice == .zipformer
    }

    private var requestSummary: some View {
        let chosen: DictationMode = verbatim ? .verbatim : entry.mode
        let settings = model.settings
        return VStack(alignment: .leading, spacing: 4) {
            if usingCloud {
                Text([chosen.title(in: l), l.text("HeyType 云端", "HeyType Cloud")].joined(separator: " · "))
                Text(l.text("预计参考本机或云端词典（共 \(settings.vocabulary.count) 条启用词条）",
                            "Uses your dictionary (\(settings.vocabulary.count) active terms)"))
            } else if usingOffline {
                let engineTitle = usingZipformerOffline
                    ? l.text("Zipformer 中英离线", "Zipformer Offline")
                    : l.text("Apple 本机离线", "Apple On-Device")
                let termCap = usingZipformerOffline ? 256 : DictionaryVocabulary.appleOfflineInjectedLimit
                Text([chosen.title(in: l), engineTitle].joined(separator: " · "))
                Text(l.text("完全在设备本地识别，不连接网络、不消耗额度（参考最近 \(min(settings.vocabulary.count, termCap)) 条词典热词）",
                            "Processed locally on this Mac with zero network or quota usage"))
            } else {
                let route = SpeechRoute(provider: provider, mode: chosen, googleModel: settings.googleModel,
                                        googleAskModel: settings.googleAskModel,
                                        googleTranslationModel: settings.googleTranslationModel,
                                        googleRewriteModel: settings.googleRewriteModel,
                                        qwenModel: settings.qwenModel,
                                        qwenAskModel: settings.qwenAskModel,
                                        qwenTranslationModel: settings.qwenTranslationModel,
                                        qwenRewriteModel: settings.qwenRewriteModel,
                                        languageHint: entry.attempts.first?.language,
                                        qwenEndpoint: settings.qwenEndpoint)
                let planned = route.selection(settings.vocabulary)
                let name = [chosen.title(in: l), route.displayName].joined(separator: " · ")
                let count = vocabularySummary(total: settings.vocabulary.count, used: planned.words.count,
                                              note: planned.reason, language: l)
                Text(name)
                Text(l.text("预计参考 ", "Planned vocabulary · ") + count)
            }
        }.font(.callout).foregroundStyle(HTTheme.muted).fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        let isRemote = entry.isRemote(localDevice: model.cloud.localDevice)
        let needsContext = entry.requiresSelection || entry.mode == .rewrite
        let chosenMode: DictationMode = verbatim ? .verbatim : entry.mode
        let offlineModeOK = chosenMode == .dictate || chosenMode == .verbatim
        let available = !isRemote && (usingCloud ? !model.cloud.upgradeRequired
                                      : (usingOffline ? offlineModeOK : model.configuredProviders.contains(provider)))
        VStack(alignment: .leading, spacing: 16) {
            Text(l.text("重新识别录音", "Retry recording")).font(.title2.bold())
            if canOfferCloud || canOfferOffline {
                Picker(l.text("服务方式", "Service"), selection: $routeChoice) {
                    if canOfferCloud {
                        Text(l.text("HeyType 云端", "HeyType Cloud")).tag(ServiceRoute.cloud)
                    }
                    Text(l.text("自己的 API Key", "Own API Key")).tag(ServiceRoute.byok)
                    if canOfferOffline {
                        Text(l.text("本机离线", "On-Device")).tag(ServiceRoute.offline)
                    }
                }
                .pickerStyle(.segmented)
            }
            if usingOffline && canOfferZipformerRetry {
                Picker(l.text("离线引擎", "Offline engine"), selection: $offlineEngineChoice) {
                    Text(l.text("Apple 系统原生", "Apple Native")).tag(OfflineEngine.apple)
                    Text(l.text("Zipformer 中英双语", "Zipformer Bilingual")).tag(OfflineEngine.zipformer)
                }
                .pickerStyle(.segmented)
            }
            if !usingCloud && !usingOffline {
                Picker(l.text("模型服务", "Provider"), selection: $provider) {
                    ForEach(ProviderID.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented)
            }
            if needsContext {
                Text(l.text("原选区未保存。重试仅使用录音，不会读取当前选区。", "Original selection unavailable. Retry only the recording."))
                Toggle(l.text("仅逐字转写录音", "Transcribe audio only"), isOn: $verbatim)
            } else if entry.mode != .verbatim {
                Toggle(l.text("改用逐字转写", "Use verbatim mode"), isOn: $verbatim)
            }
            requestSummary
            if usingOffline && !offlineModeOK {
                Text(DictationError.offlineUnsupportedMode.description(in: l)).foregroundStyle(.orange)
            } else if !usingCloud && !usingOffline && !model.configuredProviders.contains(provider) {
                Text(l.text("请先配置 \(provider.title) 的 API Key。", "Configure a \(provider.title) key first.")).foregroundStyle(.orange)
            }
            let offlineTargetTitle = usingZipformerOffline
                ? l.text("Zipformer 中英双语离线引擎", "Zipformer Bilingual Offline")
                : l.text("Apple 系统原生离线引擎", "Apple On-Device Speech")
            let targetName = usingCloud ? l.text("HeyType 云端", "HeyType Cloud")
                : (usingOffline ? offlineTargetTitle : provider.title)
            Text(usingOffline
                 ? l.text("录音仅在本机通过 \(offlineTargetTitle) 识别，不上传任何服务器。保留原稿，不会粘贴到输入框。",
                          "Audio is processed locally on this Mac via \(offlineTargetTitle) and never uploaded. Keeps the original and never pastes.")
                 : l.text("检测到人声后才会发送到 \(targetName)，可能消耗额度或产生费用。保留原稿，不会粘贴到输入框。",
                          "Only audio with detected speech goes to \(targetName). Quota or API fees may apply. Keeps the original and never pastes."))
                .foregroundStyle(HTTheme.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(l.text("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(HTButtonStyle())
                Button(l.text("重试", "Retry")) {
                    let chosen: DictationMode = verbatim ? .verbatim : entry.mode
                    if usingCloud {
                        model.onRetryHistoryCloud?(entry.id, chosen)
                    } else if usingZipformerOffline {
                        model.onRetryHistoryZipformer?(entry.id, chosen)
                    } else if usingOffline {
                        model.onRetryHistoryOffline?(entry.id, chosen)
                    } else {
                        model.onRetryHistory(entry.id, provider, chosen)
                    }
                    dismiss()
                }.buttonStyle(HTButtonStyle(primary: true)).disabled(!available || (needsContext && !verbatim))
            }
        }.padding(24).frame(width: 405).background(HTTheme.paper)
    }
}

struct HistoryExportView: View {
    @ObservedObject var model: PreferencesModel
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<UUID>()
    @State private var entries = [HistoryEntry]()
    @State private var matches = [UUID]()
    @State private var filtering = false
    @State private var generation = UUID()
    private struct Preview: Hashable {
        let query: String
        let versions: [UUID]
    }
    @State private var query = ""
    @State private var working = false
    @State private var error: String?
    private var l: InterfaceLanguage { model.settings.interfaceLanguage }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(l.text("导出本地语料", "Export dataset")).font(.title2.bold())
            Text(l.text("默认勾选有录音且确认提交的记录。导出的 WAV 和 JSONL 未加密，独立于应用保留期限，请先排除敏感内容。",
                        "Confirmed recordings are preselected. Exported WAV and JSONL files are unencrypted and do not expire. Review for sensitive text."))
                .foregroundStyle(HTTheme.muted).fixedSize(horizontal: false, vertical: true)
            TextField(l.text("筛选原文或终稿", "Filter by original or final text"), text: $query).textFieldStyle(.roundedBorder)
            HStack {
                Button(l.text("选中筛选结果", "Select matches")) { selected = Set(matches) }.disabled(filtering)
                Button(l.text("清空选择", "Deselect all")) { selected.removeAll() }
                Spacer()
                Text(l.text("已选 \(selected.count) 条", "\(selected.count) selected")).foregroundStyle(HTTheme.muted)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(entries) { item in
                        Toggle(isOn: Binding(get: { selected.contains(item.id) }, set: {
                            if $0 { selected.insert(item.id) } else { selected.remove(item.id) }
                        })) {
                            VStack(alignment: .leading, spacing: 4) {
                                let service = HistoryPresentation.serviceTitle(for: item.original, fallback: item.provider, language: l)
                                Text(item.mode.title(in: l) + " · " + service + " · " + item.date.formatted()).font(.caption).foregroundStyle(HTTheme.muted)
                                Text(item.line(l)).fixedSize(horizontal: false, vertical: true)
                                if let final = item.submission?.text, final != item.text {
                                    Text(final).foregroundStyle(HTTheme.accent).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Divider()
                    }
                    if filtering {
                        ProgressView().controlSize(.small)
                    } else if entries.count < matches.count {
                        ProgressView().controlSize(.small).task(id: entries.count) { await nextPage(generation) }
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(l.text("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(HTButtonStyle())
                Button(l.text("导出…", "Export…")) { export() }
                    .buttonStyle(HTButtonStyle(primary: true)).disabled(selected.isEmpty)
            }
        }
        .disabled(working).padding(22).frame(width: 540, height: 482)
        .onAppear {
            let localDevice = model.cloud.localDevice
            selected = Set(model.historyIndex.filter {
                ($0.deviceID == nil || $0.deviceID == localDevice)
                    && $0.status == .success && $0.group != nil && $0.hasAudio
            }.map(\.id))
        }
        .task(id: Preview(query: query, versions: model.historyIndex.map(\.version))) {
            let token = UUID()
            generation = token
            filtering = true
            matches = []
            entries = []
            error = nil
            let localDevice = model.cloud.localDevice
            // Dataset exports contain recordings and are strictly local to this Mac (design 7.2).
            let ids = model.historyIndex.filter {
                $0.status != .processing && ($0.deviceID == nil || $0.deviceID == localDevice)
            }.map(\.id)
            selected.formIntersection(ids)
            defer { if token == generation { filtering = false } }
            do {
                if !query.isEmpty { try await Task.sleep(for: .milliseconds(200)) }
                let results = try await model.matchHistory(ids, query)
                guard !Task.isCancelled, token == generation else { return }
                matches = results
                await nextPage(token)
            } catch {
                if !Task.isCancelled && token == generation { self.error = l.text("查询失败。", "Search failed.") }
            }
        }
        .interactiveDismissDisabled(working)
    }
    private func nextPage(_ token: UUID) async {
        let first = entries.count
        let ids = Array(matches.dropFirst(first).prefix(HistoryController.pageSize))
        guard !ids.isEmpty else { return }
        do {
            let page = try await model.historyRecords(ids)
            guard !Task.isCancelled, token == generation, first == entries.count else { return }
            entries.append(contentsOf: page)
        } catch {
            guard !Task.isCancelled, token == generation else { return }
            self.error = l.text("无法载入预览。", "Could not load the preview.")
            matches = []
        }
    }

    private func export() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let folder = parent.appendingPathComponent("HeyType-\(UUID().uuidString.prefix(8))", isDirectory: true)
        working = true
        Task {
            do {
                try await model.exportData(Array(selected), folder)
                dismiss()
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            } catch { self.error = l.text("导出失败，请检查可用空间和所选记录。", "Export failed. Check storage and your selection.") }
            working = false
        }
    }
}
