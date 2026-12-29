import DictationContracts
import Foundation
import HeyTypeCloud

struct DictionaryCapacity {
    let count: Int
    var totalCount: Int?
    var providerLimit: Int = DictionaryVocabulary.capacity
    var serviceRoute: ServiceRoute = .byok
    var offlineEngine: OfflineEngine = .apple
    var provider: ProviderID = .openAI
    var remaining: Int { DictionaryVocabulary.remainingSlots(count: count, limit: providerLimit) }
    var isFull: Bool { remaining == 0 }
    var isOverProviderLimit: Bool { count > providerLimit }

    private static func number(_ value: Int) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US")))
    }

    static let maximum = number(DictionaryVocabulary.capacity)
    static let transcribe = number(DictionaryVocabulary.transcribeLimit)
    static let qwenHotwords = number(DictionaryVocabulary.qwenHotwordLimit)

    static func effectiveLimit(for settings: DictationSettings, cloudLimit: Int? = nil) -> Int {
        DictionaryVocabulary.effectiveLimit(
            route: settings.serviceRoute,
            provider: settings.provider,
            cloudLimit: cloudLimit
        )
    }

    static func current(count: Int, totalCount: Int? = nil, settings: DictationSettings, cloudLimit: Int? = nil) -> Self {
        Self(
            count: count,
            totalCount: totalCount,
            providerLimit: effectiveLimit(for: settings, cloudLimit: cloudLimit),
            serviceRoute: settings.serviceRoute,
            offlineEngine: settings.offlineEngine,
            provider: settings.provider
        )
    }

    var limitText: String { Self.number(providerLimit) }

    var counter: String {
        if let totalCount, totalCount > count {
            return "\(Self.number(count)) / \(limitText) (\(Self.number(totalCount)))"
        }
        return "\(Self.number(count)) / \(limitText)"
    }

    func serviceName(_ l: InterfaceLanguage) -> String {
        if serviceRoute == .cloud {
            return l.text("HeyType 云端", "HeyType Cloud")
        }
        if serviceRoute == .offline {
            return offlineEngine == .zipformer
                ? l.text("Zipformer 中英离线", "Zipformer Offline")
                : l.text("Apple 本机离线", "Apple On-Device")
        }
        switch provider {
        case .google: return "Google"
        case .qwen: return "Qwen"
        case .openAI: return "OpenAI"
        }
    }

    func serviceHeader(_ l: InterfaceLanguage) -> String {
        if serviceRoute == .cloud {
            return l.text("当前服务：HeyType 云端", "Current service: HeyType Cloud")
        }
        if serviceRoute == .offline {
            return offlineEngine == .zipformer
                ? l.text("当前服务：Zipformer 中英离线", "Current service: Zipformer Offline")
                : l.text("当前服务：Apple 本机离线", "Current service: Apple On-Device")
        }
        let name = serviceName(l)
        return l.text("当前服务：自定义 Key · \(name)", "Current service: Own Key · \(name)")
    }

    func infoLines(_ l: InterfaceLanguage) -> [String] {
        let name = serviceName(l)
        let activeText = Self.number(count)
        let disabledNote: String
        if let totalCount, totalCount > count {
            let disabled = Self.number(totalCount - count)
            disabledNote = l.text("；另有 \(disabled) 条未启用", "; \(disabled) disabled")
        } else {
            disabledNote = ""
        }

        let limitLine: String
        if serviceRoute == .offline {
            let injected = Self.number(DictionaryVocabulary.appleOfflineInjectedLimit)
            limitLine = l.text(
                "词条上限：本机词典最多保存 \(limitText) 个词条（离线语音识别每次优先向系统识别器注入最近 \(injected) 条并对全部启用词条执行专名大小写纠偏；当前 \(activeText) 条\(disabledNote)）。",
                "Term limit: up to \(limitText) terms stored locally (Apple on-device speech prioritizes the newest \(injected) terms for acoustic hints and normalizes casing across all active terms; \(activeText) active\(disabledNote))."
            )
        } else if serviceRoute == .byok && provider == .google {
            limitLine = l.text(
                "词条上限：Google 最多支持 \(limitText) 个词条（逐字转写与第一段流式 ASR 受接口限制最多注入最近 1,000 条；手动添加、导入与自动学习共用，当前 \(activeText) 条\(disabledNote)）。",
                "Term limit: Google supports up to \(limitText) terms (up to the newest 1,000 in Verbatim and Stage-1 streaming ASR; shared across manual, imported, and auto-learned, \(activeText) active\(disabledNote))."
            )
        } else if serviceRoute == .byok && provider == .qwen {
            limitLine = l.text(
                "词条上限：Qwen 最多支持 \(limitText) 个词条（逐字转写与第一段流式 ASR 受接口限制最多注入最近 2,000 条有效热词；手动添加、导入与自动学习共用，当前 \(activeText) 条\(disabledNote)）。",
                "Term limit: Qwen supports up to \(limitText) terms (up to the newest 2,000 eligible hotwords in Verbatim and Stage-1 streaming ASR; shared across manual, imported, and auto-learned, \(activeText) active\(disabledNote))."
            )
        } else if serviceRoute == .byok && provider == .openAI {
            limitLine = l.text(
                "词条上限：OpenAI 最多支持 \(limitText) 个词条（逐字转写与第一段流式转写受接口限制最多参考最近 998 条；手动添加、导入与自动学习共用，当前 \(activeText) 条\(disabledNote)）。",
                "Term limit: OpenAI supports up to \(limitText) terms (up to the newest 998 in Verbatim and Stage-1 streaming transcription; shared across manual, imported, and auto-learned, \(activeText) active\(disabledNote))."
            )
        } else {
            limitLine = l.text(
                "词条上限：\(name) 最多支持 \(limitText) 个词条（手动添加、导入与自动学习共用，当前 \(activeText) 条\(disabledNote)）。",
                "Term limit: \(name) supports up to \(limitText) terms (shared across manual, imported, and auto-learned, \(activeText) active\(disabledNote))."
            )
        }

        let overflowLine = l.text(
            "超出规则：达到 \(limitText) 条上限后不能继续新增；若从上限更高的服务切换过来导致词条超过 \(limitText) 条，已有词条不会丢失，识别时只使用最近添加的 \(limitText) 个词条（删除至 \(limitText) 条以下后可继续新增）。",
            "When exceeded: new terms cannot be added once \(limitText) is reached. If switching from a higher-limit service leaves more than \(limitText) terms, existing terms are kept and only the \(limitText) most recently added terms are used until you remove terms below \(limitText)."
        )
        return [limitLine, overflowLine]
    }

    func explanation(_ l: InterfaceLanguage) -> String {
        ([serviceHeader(l)] + infoLines(l)).joined(separator: "\n")
    }

    func notice(_ l: InterfaceLanguage) -> String? {
        if let totalCount, totalCount > DictionaryVocabulary.capacity {
            let disabled = max(0, totalCount - count)
            var text = l.text("词典共有 \(Self.number(totalCount)) 个词条，当前已启用 \(Self.number(count)) 条（\(Self.number(disabled)) 条未启用，以灰色显示，可切换启用）。",
                              "\(Self.number(totalCount)) terms stored: \(Self.number(count)) active and \(Self.number(disabled)) disabled (shown in gray; toggleable).")
            if count > providerLimit {
                text += l.text("已超过 \(serviceName(l)) 支持的 \(limitText) 条上限，只使用最近添加的 \(limitText) 个词条，且不能再新增。",
                               " Exceeds \(serviceName(l))'s \(limitText)-term limit; only the \(limitText) most recently added terms are used and new terms cannot be added.")
            }
            return text
        }
        if count > providerLimit {
            return l.text("当前词条总数（\(Self.number(count))）已超过 \(serviceName(l)) 支持的 \(limitText) 条上限，只使用最近添加的 \(limitText) 个词条，且不能再新增（删除至 \(limitText) 条以下后可继续添加）。",
                          "Your \(Self.number(count)) terms exceed \(serviceName(l))'s \(limitText)-term limit. Only the \(limitText) most recently added terms will be used, and new terms cannot be added until you reduce below \(limitText).")
        }
        guard isFull else { return nil }
        return TermEditor.Issue.full.message(l)
    }
}

/// A preview owns the exact set of additions, not just the size of the import.
/// An incoming automatic correction may change that set before confirmation.
struct DictionaryImport {
    let rows: [String]
    private let snapshot: [String]
    private let limit: Int
    private(set) var additions: [String] = []
    private(set) var duplicates = 0
    private(set) var invalid = 0
    private(set) var overflow = 0

    init(_ rows: [String], current: [String], activeCount: Int? = nil, limit: Int = DictionaryVocabulary.capacity) {
        self.rows = rows
        self.limit = limit
        snapshot = current
        let slots = DictionaryVocabulary.remainingSlots(count: activeCount ?? current.count, limit: limit)
        var seen = Set(current.compactMap(DictionaryVocabulary.term).map(DictionaryVocabulary.matchKey))
        for raw in rows {
            guard let term = DictionaryVocabulary.term(raw) else { invalid += 1; continue }
            guard seen.insert(DictionaryVocabulary.matchKey(term)).inserted else { duplicates += 1; continue }
            if additions.count < slots { additions.append(term) }
            else { overflow += 1 }
        }
    }

    init(_ rows: [String], store: DictionaryStore, limit: Int = DictionaryVocabulary.capacity) {
        let entries = store.entries
        self.init(rows, current: entries.map(\.term), activeCount: entries.filter(\.enabled).count, limit: limit)
    }

    /// Called synchronously against the latest main-actor settings, with no await
    /// between checking the snapshot and publishing the result.
    func apply(to settings: inout DictationSettings, allowPartial: Bool = false, now: Date = Date()) -> Bool {
        guard snapshot == settings.vocabulary, overflow == 0 || allowPartial else { return false }
        settings.vocabulary.append(contentsOf: additions)
        for term in additions {
            settings.termSources[term] = WordFilter.manual.rawValue
            settings.recordTermSave(term, at: now)
        }
        return true
    }

    /// Applies imported terms to `DictionaryStore` with source `.imported` (projected as `"manual"` for 0.6.x compatibility, design 6.4).
    func apply(to store: DictionaryStore, allowPartial: Bool = false, now: Date = Date()) -> Bool {
        guard snapshot == store.entries.map(\.term), overflow == 0 || allowPartial else { return false }
        for term in additions {
            _ = store.add(term, source: .imported, at: now, limit: limit)
        }
        return true
    }

    func summary(_ l: InterfaceLanguage) -> String {
        l.text("已导入 \(additions.count) 条，重复 \(duplicates) 条，无效 \(invalid) 条，超额 \(overflow) 条。",
               "Imported \(additions.count). Duplicates \(duplicates), invalid \(invalid), over limit \(overflow).")
    }
}
