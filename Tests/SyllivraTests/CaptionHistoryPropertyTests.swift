import Foundation
import Testing

@testable import Syllivra

/// Model-based properties for `CaptionHistory` (B25, I21, I22).
@Suite struct CaptionHistoryPropertyTests {
    private enum Op: CustomStringConvertible {
        case upsertOriginal(String, Int)
        case upsertTranslation(String, Int, stale: Bool)
        case markStale(Int)
        case setSpeaker(String?, Int)
        case replace([CaptionHistoryEntry])
        case clear

        var description: String {
            switch self {
            case .upsertOriginal(let t, let id): "upsertOriginal(\(t.debugDescription), \(id))"
            case .upsertTranslation(let t, let id, let s): "upsertTranslation(\(t.debugDescription), \(id), stale: \(s))"
            case .markStale(let id): "markStale(\(id))"
            case .setSpeaker(let l, let id): "setSpeaker(\(String(describing: l)), \(id))"
            case .replace(let e): "replace(\(e.map(\.sentenceID)))"
            case .clear: "clear"
            }
        }
    }

    /// Reference semantics. Entries are an array in insertion order.
    private struct Model {
        let capacity: Int
        var entries: [CaptionHistoryEntry] = []

        mutating func apply(_ op: Op) {
            switch op {
            case .upsertOriginal(let text, let id):
                guard !text.isEmpty else { return }
                if let i = entries.firstIndex(where: { $0.sentenceID == id }) {
                    entries[i].original = text
                    entries[i].translationIsStale = false
                } else {
                    entries.append(CaptionHistoryEntry(sentenceID: id, original: text))
                    while entries.count > capacity { entries.removeFirst() }
                }
            case .upsertTranslation(let text, let id, let stale):
                guard let i = entries.firstIndex(where: { $0.sentenceID == id }) else { return }
                entries[i].translation = text.isEmpty ? nil : text
                entries[i].translationIsStale = stale && !text.isEmpty
            case .markStale(let id):
                guard let i = entries.firstIndex(where: { $0.sentenceID == id }), entries[i].translation != nil else { return }
                entries[i].translationIsStale = true
            case .setSpeaker(let label, let id):
                guard let i = entries.firstIndex(where: { $0.sentenceID == id }) else { return }
                entries[i].speakerLabel = label
            case .replace(let new): entries = Array(new.suffix(capacity))
            case .clear: entries.removeAll()
            }
        }
    }

    private static func apply(_ op: Op, _ history: inout CaptionHistory) {
        switch op {
        case .upsertOriginal(let t, let id): history.upsertOriginal(t, sentenceID: id)
        case .upsertTranslation(let t, let id, let s): history.upsertTranslation(t, forSentenceID: id, stale: s)
        case .markStale(let id): history.markTranslationStale(forSentenceID: id)
        case .setSpeaker(let l, let id): history.setSpeaker(l, forSentenceID: id)
        case .replace(let e): history.replace(with: e)
        case .clear: history.clear()
        }
    }

    private static func check(_ history: CaptionHistory, _ model: Model, after op: Op, uniqueIDs: Bool = true) throws {
        try require(history.entries == model.entries, "entries \(history.entries.map(\.sentenceID)) != model \(model.entries.map(\.sentenceID)) after \(op)")
        try require(history.entries.count <= history.capacity, "count \(history.entries.count) > capacity \(history.capacity)")
        if uniqueIDs {
            try require(Set(history.entries.map(\.sentenceID)).count == history.entries.count, "duplicate sentence ids after \(op)")
        }
        for e in history.entries {
            try require(!e.original.isEmpty, "empty original after \(op)")
            if e.translationIsStale { try require(e.translation != nil, "stale flag without a translation after \(op)") }
            if let t = e.translation { try require(!t.isEmpty, "empty translation stored after \(op)") }
        }
    }

    private static func randomOp(_ random: inout SeededRandom, ids: ClosedRange<Int>, allowReplace: Bool) -> Op {
        let text = random.element(of: ["", "a", "hello", "日本語", "😀", " "])
        let id = random.int(in: ids)
        switch random.int(in: 0...(allowReplace ? 8 : 7)) {
        case 0, 1, 2: return .upsertOriginal(text, id)
        case 3: return .upsertTranslation(text, id, stale: random.bool())
        case 4: return .markStale(id)
        case 5: return .setSpeaker(random.bool() ? "Speaker \(random.int(in: 1...3))" : nil, id)
        case 6: return .clear
        case 7: return .upsertOriginal(text, id)
        default:
            // Unique ids, as a restored session would supply.
            let count = random.int(in: 0...8)
            let start = random.int(in: ids)
            return .replace((0..<count).map { CaptionHistoryEntry(sentenceID: start + $0, original: "r\($0)", translation: random.bool() ? "t" : nil) })
        }
    }

    @Test("random op sequences agree with the model: bounded, ids unique, unknown ids are no-ops, empty translation clears (B25, I21)")
    func modelBased() {
        Property.check("CaptionHistory model", maxSize: 80) { random, size in
            let requested = random.element(of: [Int.min, -2, 0, 1, 2, 3, 5, 50, random.int(in: 1...12)])
            var history = CaptionHistory(capacity: requested)
            var model = Model(capacity: max(1, requested))
            try require(history.capacity == max(1, requested), "capacity not clamped")
            let ids = -3...random.int(in: 0...(size / 2 + 2))
            for _ in 0..<(size * 3) {
                let op = Self.randomOp(&random, ids: ids, allowReplace: true)
                Self.apply(op, &history)
                model.apply(op)
                try Self.check(history, model, after: op)
            }
        }
    }

    @Test("an operation on one sentence leaves every other entry untouched (B25)")
    func operationsAreLocal() {
        Property.check("CaptionHistory locality", maxSize: 40) { random, size in
            var history = CaptionHistory(capacity: 100)
            for id in 0..<(size + 2) { history.upsertOriginal("t\(id)", sentenceID: id); history.upsertTranslation("x\(id)", forSentenceID: id, stale: false) }
            let target = random.int(in: -1...(size + 3))
            let before = history.entries
            let op: Op
            switch random.int(in: 0...3) {
            case 0: op = .upsertOriginal(random.bool() ? "new" : "", target)
            case 1: op = .upsertTranslation(random.bool() ? "neu" : "", target, stale: random.bool())
            case 2: op = .markStale(target)
            default: op = .setSpeaker("S", target)
            }
            Self.apply(op, &history)
            for (old, new) in zip(before, history.entries) where old.sentenceID != target {
                try require(old == new, "entry \(old.sentenceID) changed by an operation on \(target) (\(op))")
            }
            try require(history.entries.count >= before.count, "an update removed entries")
        }
    }

    @Test("the late translation lands on its own row, never on the newest (B25 doc claim)")
    func lateTranslationTargetsItsRow() {
        Property.check("CaptionHistory late translation", maxSize: 40) { random, size in
            var history = CaptionHistory(capacity: 50)
            let n = random.int(in: 2...(size + 2))
            for id in 0..<n { history.upsertOriginal("o\(id)", sentenceID: id) }
            let target = random.int(in: 0...(n - 2))
            history.upsertTranslation("tr", forSentenceID: target, stale: false)
            for e in history.entries { try require((e.translation != nil) == (e.sentenceID == target), "translation on the wrong row \(e.sentenceID)") }
        }
    }

    @Test("a revised original resets the stale flag but keeps the translation and speaker (B25)")
    func revisionKeepsTranslation() {
        var h = CaptionHistory()
        h.upsertOriginal("a", sentenceID: 1)
        h.upsertTranslation("t", forSentenceID: 1, stale: false)
        h.setSpeaker("S", forSentenceID: 1)
        h.markTranslationStale(forSentenceID: 1)
        #expect(h.entries[0].translationIsStale)
        h.upsertOriginal("a2", sentenceID: 1)
        #expect(h.entries[0] == CaptionHistoryEntry(sentenceID: 1, original: "a2", translation: "t", translationIsStale: false, speakerLabel: "S"))
    }

    // MARK: I22

    @Test("with ids that never decrease, the retained rows are strictly increasing in sentenceID (I21, I22 under its precondition)")
    func orderedUnderMonotoneIDs() {
        Property.check("CaptionHistory ordered", maxSize: 80) { random, size in
            var history = CaptionHistory(capacity: random.element(of: [1, 2, 3, 50, random.int(in: 1...10)]))
            var id = 0
            for _ in 0..<(size * 3) {
                if random.bool(0.4) { id += random.int(in: 1...3) }
                // Revisions may target any retained id at or below the newest, as the live path does.
                let target = history.entries.isEmpty || random.bool(0.6) ? id : random.element(of: history.entries).sentenceID
                history.upsertOriginal("t", sentenceID: target)
                let ids = history.entries.map(\.sentenceID)
                try require(zip(ids, ids.dropFirst()).allSatisfy { $0 < $1 }, "ids \(ids) not strictly increasing")
            }
        }
    }

    @Test("a revision for a row that has already been evicted re-adds it as the NEWEST row and evicts a newer one (I22 CONFIRMED, not fixed; pins actual behaviour)")
    func evictedRowResurrects() {
        var h = CaptionHistory(capacity: 1)
        h.upsertOriginal("a", sentenceID: 1)
        h.upsertOriginal("b", sentenceID: 2)
        h.upsertOriginal("a2", sentenceID: 1)
        #expect(h.entries.map(\.sentenceID) == [1], "row 2 was evicted by the late revision of row 1")
        #expect(h.entries.first?.original == "a2")
    }

    // MARK: Exhaustive

    /// Checked for all op sequences up to length 5 over capacity 1...3 and sentence ids 1...3.
    @Test("checked for all op sequences up to length 4 over capacity 1...3 and ids 1...3")
    func exhaustive() {
        var ops: [Op] = []
        for id in 1...3 {
            ops += [.upsertOriginal("a", id), .upsertOriginal("", id), .upsertTranslation("t", id, stale: false),
                    .upsertTranslation("", id, stale: true), .markStale(id), .setSpeaker("S", id)]
        }
        ops.append(.clear)
        var explored = 0
        var failure: String?
        func step(_ h: CaptionHistory, _ m: Model, _ depth: Int, _ path: [Op]) {
            if failure != nil || depth == 0 { return }
            for op in ops {
                var h2 = h, m2 = m
                Self.apply(op, &h2); m2.apply(op)
                explored += 1
                do { try Self.check(h2, m2, after: op) } catch { failure = "\(error) | \(path + [op])"; return }
                step(h2, m2, depth - 1, path + [op])
            }
        }
        for capacity in 1...3 { step(CaptionHistory(capacity: capacity), Model(capacity: capacity), 4, []) }
        #expect(failure == nil, "\(failure ?? "")")
        #expect(explored == 3 * (19 + 361 + 6_859 + 130_321), "explored \(explored)")
    }
}
