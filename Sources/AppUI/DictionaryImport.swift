import DictationContracts
import Foundation

struct DictionaryCapacity {
    let count: Int
    var remaining: Int { DictionaryVocabulary.remainingSlots(count: count) }
    var isFull: Bool { remaining == 0 }

    private static func number(_ value: Int) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US")))
    }

    static let maximum = number(DictionaryVocabulary.capacity)
    static let transcribe = number(DictionaryVocabulary.transcribeLimit)
    var counter: String { "\(Self.number(count)) / \(Self.maximum)" }

    func explanation(_ l: InterfaceLanguage) -> String {
        l.text("本机最多保存 \(Self.maximum) 个词条，手动添加和自动学习共用容量。",
               "The \(Self.maximum)-term limit includes both manually added and automatically learned terms.")
    }

    func notice(_ l: InterfaceLanguage) -> String? {
        guard isFull else { return nil }
        if count > DictionaryVocabulary.capacity {
            return l.text("已保留全部 \(Self.number(count)) 个旧词条，仅启用最近添加的 \(Self.maximum) 条。删除至上限以下可继续添加。",
                          "All \(Self.number(count)) terms are preserved. Only the newest \(Self.maximum) are active. Reduce the total below the limit to add more.")
        }
        return TermEditor.Issue.full.message(l)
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

    init(_ rows: [String], current: [String]) {
        self.rows = rows
        snapshot = current
        let slots = DictionaryVocabulary.remainingSlots(count: current.count)
        var seen = Set(current.compactMap(DictionaryVocabulary.term).map(DictionaryVocabulary.matchKey))
        for raw in rows {
            guard let term = DictionaryVocabulary.term(raw) else { invalid += 1; continue }
            guard seen.insert(DictionaryVocabulary.matchKey(term)).inserted else { duplicates += 1; continue }
            if additions.count < slots { additions.append(term) }
            else { overflow += 1 }
        }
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

    func summary(_ l: InterfaceLanguage) -> String {
        l.text("已导入 \(additions.count) 条，重复 \(duplicates) 条，无效 \(invalid) 条，超额 \(overflow) 条。",
               "Imported \(additions.count). Duplicates \(duplicates), invalid \(invalid), over limit \(overflow).")
    }
}
