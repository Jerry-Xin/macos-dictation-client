import DictationContracts
import Foundation
import HeyTypeCloud

struct DictionaryCapacity {
    let count: Int
    var totalCount: Int?
    var providerLimit: Int = DictionaryVocabulary.capacity
    var serviceRoute: ServiceRoute = .byok
    var provider: ProviderID = .openAI
    var remaining: Int { DictionaryVocabulary.remainingSlots(count: count) }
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
        let name = serviceName(l)
        return l.text("当前服务：自定义 Key · \(name)", "Current service: Own Key · \(name)")
    }

    func infoLines(_ l: InterfaceLanguage) -> [String] {
        let name = serviceName(l)
        let activeText = Self.number(count)
        let limitLine: String
        if serviceRoute == .byok && provider == .openAI {
            limitLine = l.text(
                "词条上限：OpenAI 最多支持 \(limitText) 个词条（逐字转写模式受接口限制最多参考最近 998 条；当前已启用 \(activeText) 条）。",
                "Term limit: OpenAI supports up to \(limitText) terms (up to the newest 998 in Verbatim mode; \(activeText) currently active)."
            )
        } else {
            limitLine = l.text(
                "词条上限：\(name) 每次最多支持 \(limitText) 个词条（当前已启用 \(activeText) 条）。",
                "Term limit: \(name) supports up to \(limitText) terms per request (\(activeText) currently active)."
            )
        }

        let overflowLine: String
        if providerLimit < DictionaryVocabulary.capacity {
            overflowLine = l.text(
                "超出规则：词条数超过 \(limitText) 条时不会删除已有词条，识别时将自动只使用最近添加的 \(limitText) 个词条。",
                "When exceeded: existing terms are preserved; recognition automatically uses only the \(limitText) most recently added terms."
            )
        } else {
            overflowLine = l.text(
                "超出规则：达到 \(Self.maximum) 条上限后需删除或停用部分词条才能继续添加；若切换至上限更低的服务，已有词条仍完整保留，自动只使用最近添加的对应数量词条。",
                "When exceeded: remove or disable terms at \(Self.maximum) to add more; switching to a lower-limit service preserves all terms and uses only the newest matching limit."
            )
        }

        let storageLine: String
        if let totalCount, totalCount > count {
            let disabled = totalCount - count
            storageLine = l.text(
                "词典总容量：最多同时启用 \(Self.maximum) 条（手动、导入与自动学习共用）；当前共保存 \(Self.number(totalCount)) 条，其中 \(Self.number(disabled)) 条未启用（灰色显示）。",
                "Storage capacity: up to \(Self.maximum) active terms (shared across manual, imported, and auto-learned); \(Self.number(totalCount)) stored, \(Self.number(disabled)) disabled in gray."
            )
        } else {
            storageLine = l.text(
                "词典总容量：最多可保存 \(Self.maximum) 个词条（手动添加、导入与自动学习共用容量）。",
                "Storage capacity: up to \(Self.maximum) terms can be stored (shared across manual, imported, and auto-learned terms)."
            )
        }
        return [limitLine, overflowLine, storageLine]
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
                text += l.text("当前服务只使用最近添加的 \(limitText) 个词条。",
                               " Only the \(limitText) most recently added terms will be used.")
            }
            return text
        }
        if count > DictionaryVocabulary.capacity {
            return l.text("已保留全部 \(Self.number(count)) 个旧词条，当前服务只使用最近添加的 \(limitText) 个词条。删除至 \(Self.maximum) 条以下可继续添加。",
                          "All \(Self.number(count)) terms are preserved. Only the newest \(limitText) are used. Reduce the total below \(Self.maximum) to add more.")
        }
        if isFull {
            if count > providerLimit {
                return l.text("词典已满（\(Self.maximum) 条），且已超过当前服务支持的最大值（\(limitText)），只使用最近添加的 \(limitText) 个词条。删除部分词条后可继续添加。",
                              "Dictionary full (\(Self.maximum) terms) and exceeds the \(limitText)-term provider limit; only the \(limitText) most recently added terms will be used. Remove some terms before adding more.")
            }
            return TermEditor.Issue.full.message(l)
        }
        if count > providerLimit {
            return l.text("当前词条总数（\(Self.number(count))）已超过当前服务支持的最大值（\(limitText)），只使用最近添加的 \(limitText) 个词条。",
                          "Your \(Self.number(count)) terms exceed the \(limitText)-term limit for the current service; only the \(limitText) most recently added terms will be used.")
        }
        return nil
    }
}

/// A preview owns the exact set of additions, not just the size of the import.
/// An incoming automatic correction may change that set before confirmation.
struct DictionaryImport {
    let rows: [String]
    private let snapshot: [String]
    private(set) var additions: [String] = []
    private(set) var duplicates = 0
    private(set) var invalid = 0
    private(set) var overflow = 0

    init(_ rows: [String], current: [String], activeCount: Int? = nil) {
        self.rows = rows
        snapshot = current
        let slots = DictionaryVocabulary.remainingSlots(count: activeCount ?? current.count)
        var seen = Set(current.compactMap(DictionaryVocabulary.term).map(DictionaryVocabulary.matchKey))
        for raw in rows {
            guard let term = DictionaryVocabulary.term(raw) else { invalid += 1; continue }
            guard seen.insert(DictionaryVocabulary.matchKey(term)).inserted else { duplicates += 1; continue }
            if additions.count < slots { additions.append(term) }
            else { overflow += 1 }
        }
    }

    init(_ rows: [String], store: DictionaryStore) {
        let entries = store.entries
        self.init(rows, current: entries.map(\.term), activeCount: entries.filter(\.enabled).count)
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
            _ = store.add(term, source: .imported, at: now)
        }
        return true
    }

    func summary(_ l: InterfaceLanguage) -> String {
        l.text("已导入 \(additions.count) 条，重复 \(duplicates) 条，无效 \(invalid) 条，超额 \(overflow) 条。",
               "Imported \(additions.count). Duplicates \(duplicates), invalid \(invalid), over limit \(overflow).")
    }
}
