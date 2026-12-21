import DictationContracts
import Foundation
import HeyTypeCloud

struct DictionaryCapacity {
    let count: Int
    var totalCount: Int?
    var providerLimit: Int = DictionaryVocabulary.capacity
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

    var limitText: String { Self.number(providerLimit) }

    var counter: String {
        if let totalCount, totalCount > count {
            return "\(Self.number(count)) / \(limitText) (\(Self.number(totalCount)))"
        }
        return "\(Self.number(count)) / \(limitText)"
    }

    func explanation(_ l: InterfaceLanguage) -> String {
        if let totalCount, totalCount > count {
            let disabled = totalCount - count
            return l.text("当前服务最多支持 \(limitText) 个词条（词典最多同时启用 \(Self.maximum) 条；当前共有 \(Self.number(totalCount)) 条，其中 \(Self.number(disabled)) 条未启用，灰色显示）。",
                          "The current service supports up to \(limitText) terms (up to \(Self.maximum) terms can be active; \(Self.number(totalCount)) stored, \(Self.number(disabled)) disabled in gray).")
        }
        if providerLimit < DictionaryVocabulary.capacity {
            return l.text("当前服务每次最多使用最近添加的 \(limitText) 个词条（本机词典最多可保存 \(Self.maximum) 个词条，手动添加和自动学习共用容量）。",
                          "The current service uses up to the \(limitText) most recently added terms (your dictionary can store up to \(Self.maximum) terms, shared between manual and learned entries).")
        }
        return l.text("本机最多保存 \(Self.maximum) 个词条，手动添加和自动学习共用容量。",
                      "The \(Self.maximum)-term limit includes both manually added and automatically learned terms.")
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
