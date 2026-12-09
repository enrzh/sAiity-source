import Foundation
import Testing

@testable import Syllivra

/// Model-based properties for `SegmentCache` (B49, I04, I05, I06) and the pure
/// parts of `TranscriptRetention` (I07).
@Suite(.serialized) struct SegmentCachePropertyTests {
    private struct Item {
        let path: String
        let stamp: SegmentCache.Stamp
        let cost: Int
        let first: Int
        let count: Int
    }

    private enum Op: CustomStringConvertible {
        case store(path: String, stamp: Int, texts: [(String, String?)], evictExisting: Bool, tag: Int)
        case invalidatePath(String)
        case invalidateAll

        var description: String {
            switch self {
            case .store(let p, let s, let t, let e, let tag):
                "store(\(p), stamp \(s), \(t.count) segs, bytes \(t.reduce(0) { $0 + $1.0.utf8.count + ($1.1?.utf8.count ?? 0) + 64 }), evictExisting \(e), tag \(tag))"
            case .invalidatePath(let p): "invalidate(path: \(p))"
            case .invalidateAll: "invalidate()"
            }
        }
    }

    private static func stamp(_ n: Int) -> SegmentCache.Stamp {
        .init(modified: Date(timeIntervalSince1970: Double(n)), size: n)
    }

    private static func segments(_ texts: [(String, String?)], tag: Int) -> [Segment] {
        texts.enumerated().map { index, pair in
            Segment(i: tag * 1000 + index, t0: 0, t1: 1, text: pair.0, loc: "en", tr: pair.1, trLoc: nil, words: nil)
        }
    }

    /// The byte cost the cache is documented to charge: UTF-8 length of text and
    /// translation plus 64 per segment.
    private static func cost(_ texts: [(String, String?)]) -> Int {
        texts.reduce(0) { $0 + $1.0.utf8.count + ($1.1?.utf8.count ?? 0) + 64 }
    }

    /// Reference semantics: oldest-first eviction by write time, a re-store
    /// replaces, an entry larger than the whole budget is not kept and does not
    /// disturb others, `evictExisting: false` refuses what does not fit.
    private struct Model {
        let maxBytes: Int
        var items: [Item] = []
        var bytes: Int { items.reduce(0) { $0 + $1.cost } }

        mutating func apply(_ op: Op) {
            switch op {
            case .store(let path, let stampN, let texts, let evictExisting, let tag):
                let c = SegmentCachePropertyTests.cost(texts)
                items.removeAll { $0.path == path }
                guard c <= maxBytes, evictExisting || c <= maxBytes - bytes else { return }
                items.append(Item(path: path, stamp: SegmentCachePropertyTests.stamp(stampN), cost: c,
                                  first: tag * 1000, count: texts.count))
                while bytes > maxBytes { items.removeFirst() }
            case .invalidatePath(let p): items.removeAll { $0.path == p }
            case .invalidateAll: items.removeAll()
            }
        }
    }

    private static func apply(_ op: Op, _ cache: SegmentCache) {
        switch op {
        case .store(let path, let stampN, let texts, let evictExisting, let tag):
            cache.store(segments(texts, tag: tag), for: path, stamp: stamp(stampN), evictExisting: evictExisting)
        case .invalidatePath(let p): cache.invalidate(path: p)
        case .invalidateAll: cache.invalidate()
        }
    }

    private static func check(_ cache: SegmentCache, _ model: Model, paths: [String], maxBytes: Int,
                              after op: Op) throws {
        var servedBytes = 0
        for path in paths {
            let expected = model.items.first { $0.path == path }
            if let item = expected {
                let hit = cache.value(for: path, stamp: item.stamp)
                try require(hit != nil, "\(path) should be cached after \(op)")
                try require(hit?.count == item.count && hit?.first?.i == item.first || item.count == 0,
                            "\(path) served the wrong entry after \(op)")
                servedBytes += item.cost
                let wrong = SegmentCache.Stamp(modified: item.stamp.modified, size: item.stamp.size + 1)
                try require(cache.value(for: path, stamp: wrong) == nil, "\(path) served for a mismatched stamp")
            } else {
                // Any stamp must miss; probe the stamps the generator uses.
                for s in 0...3 {
                    try require(cache.value(for: path, stamp: stamp(s)) == nil, "\(path) should not be cached after \(op)")
                }
            }
        }
        try require(servedBytes <= max(0, maxBytes), "served cost \(servedBytes) exceeds budget \(maxBytes) after \(op)")
    }

    private static let alphabet: [Character] = ["a", "b", "é", "日", "😀", " "]

    private static func randomTexts(_ random: inout SeededRandom, size: Int) -> [(String, String?)] {
        random.array(count: 0...3) { r in
            let text = r.string(from: alphabet, length: 0...(size + 3))
            let tr: String? = r.bool(0.4) ? r.string(from: alphabet, length: 0...(size + 3)) : nil
            return (text, tr)
        }
    }

    @Test("random store/invalidate sequences agree with an oldest-first model; served bytes never exceed the budget (B49, I05, I06)")
    func modelBased() {
        Property.check("SegmentCache model", maxSize: 50) { random, size in
            let maxBytes = random.element(of: [Int.min, -1, 0, 63, 64, 65, 200, 500, random.int(in: 0...800), Int.max])
            let cache = SegmentCache(maxBytes: maxBytes)
            var model = Model(maxBytes: maxBytes)
            let paths = (0..<random.int(in: 1...5)).map { "p\($0)" }
            for index in 0..<(size * 2) {
                let op: Op
                switch random.int(in: 0...9) {
                case 0: op = .invalidatePath(random.element(of: paths))
                case 1: op = random.bool(0.3) ? .invalidateAll : .invalidatePath(random.element(of: paths))
                default:
                    op = .store(path: random.element(of: paths), stamp: random.int(in: 0...3),
                                texts: Self.randomTexts(&random, size: size),
                                evictExisting: random.bool(0.7), tag: index)
                }
                Self.apply(op, cache)
                model.apply(op)
                try Self.check(cache, model, paths: paths, maxBytes: maxBytes, after: op)
            }
        }
    }

    @Test("an entry larger than the whole budget is not kept and does not flush the others (B49 oversized)")
    func oversizedEntryLeavesOthersAlone() {
        Property.check("SegmentCache oversized") { random, size in
            let small = random.int(in: 0...20)
            let budget = 2 * (small + 64) + random.int(in: 0...30)
            let cache = SegmentCache(maxBytes: budget)
            let a = [Segment(i: 1, t0: 0, t1: 1, text: String(repeating: "x", count: small), loc: "en", tr: nil, trLoc: nil, words: nil)]
            let b = [Segment(i: 2, t0: 0, t1: 1, text: String(repeating: "y", count: small), loc: "en", tr: nil, trLoc: nil, words: nil)]
            let huge = [Segment(i: 3, t0: 0, t1: 1, text: String(repeating: "z", count: budget + size), loc: "en", tr: nil, trLoc: nil, words: nil)]
            cache.store(a, for: "a", stamp: Self.stamp(1))
            cache.store(b, for: "b", stamp: Self.stamp(1))
            cache.store(huge, for: "huge", stamp: Self.stamp(1), evictExisting: random.bool())
            try require(cache.value(for: "a", stamp: Self.stamp(1)) != nil, "oversized store evicted a")
            try require(cache.value(for: "b", stamp: Self.stamp(1)) != nil, "oversized store evicted b")
            try require(cache.value(for: "huge", stamp: Self.stamp(1)) == nil, "oversized entry was kept")
        }
    }

    @Test("re-storing a path with an oversized entry drops the stale one (stamp mismatch cannot hit)")
    func oversizedReplacementDropsStale() {
        let cache = SegmentCache(maxBytes: 100)
        let small = [Segment(i: 1, t0: 0, t1: 1, text: "a", loc: "en", tr: nil, trLoc: nil, words: nil)]
        let huge = [Segment(i: 2, t0: 0, t1: 1, text: String(repeating: "a", count: 500), loc: "en", tr: nil, trLoc: nil, words: nil)]
        cache.store(small, for: "p", stamp: Self.stamp(1))
        cache.store(huge, for: "p", stamp: Self.stamp(2))
        #expect(cache.value(for: "p", stamp: Self.stamp(1)) == nil)
        #expect(cache.value(for: "p", stamp: Self.stamp(2)) == nil)
    }

    @Test("eviction is oldest-write-first: a read does not refresh (I04, pins actual behaviour)")
    func readDoesNotRefresh() {
        let one = [Segment(i: 0, t0: 0, t1: 1, text: String(repeating: "a", count: 10), loc: "en", tr: nil, trLoc: nil, words: nil)]
        let cache = SegmentCache(maxBytes: 2 * 74)
        cache.store(one, for: "a", stamp: Self.stamp(1))
        cache.store(one, for: "b", stamp: Self.stamp(1))
        _ = cache.value(for: "a", stamp: Self.stamp(1))
        cache.store(one, for: "c", stamp: Self.stamp(1))
        #expect(cache.value(for: "a", stamp: Self.stamp(1)) == nil)
        #expect(cache.value(for: "b", stamp: Self.stamp(1)) != nil)
        #expect(cache.value(for: "c", stamp: Self.stamp(1)) != nil)
    }

    @Test("a store from a cancelled task stores nothing")
    func cancelledStoreIsIgnored() async {
        let cache = SegmentCache(maxBytes: 1 << 20)
        let seg = [Segment(i: 0, t0: 0, t1: 1, text: "a", loc: "en", tr: nil, trLoc: nil, words: nil)]
        let stamp = Self.stamp(1)
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            cache.store(seg, for: "p", stamp: stamp)
        }
        task.cancel()
        await task.value
        #expect(cache.value(for: "p", stamp: stamp) == nil)
    }

    /// Checked for all op sequences up to length 4 over 3 paths, 2 entry sizes
    /// (cost 64 and 164) and budgets {0, 164, 300}.
    @Test("checked for all op sequences up to length 4 over 3 paths, 2 sizes and budgets 0, 164, 300")
    func exhaustive() {
        let paths = ["a", "b", "c"]
        let sizes = [0, 100]
        var ops: [Op] = []
        for p in paths { for s in sizes { for e in [true, false] {
            ops.append(.store(path: p, stamp: 1, texts: [(String(repeating: "x", count: s), nil)], evictExisting: e, tag: 0))
        } } }
        ops += paths.map { .invalidatePath($0) } + [.invalidateAll]
        var failure: String?
        var explored = 0
        func step(_ cache: SegmentCache, _ model: Model, _ budget: Int, _ ops: [Op], _ history: [Op], _ depth: Int) {
            if failure != nil || depth == 0 { return }
            for template in ops {
                var op = template
                if case .store(let p, let s, let t, let e, _) = template { op = .store(path: p, stamp: s, texts: t, evictExisting: e, tag: history.count + 1) }
                // The cache is a class: replay the history onto a fresh one instead of copying.
                let replay = SegmentCache(maxBytes: budget)
                var m = Model(maxBytes: budget)
                for h in history + [op] { Self.apply(h, replay); m.apply(h) }
                explored += 1
                do { try Self.check(replay, m, paths: paths, maxBytes: budget, after: op) } catch {
                    failure = "\(error) | history \(history + [op]) | budget \(budget)"; return
                }
                step(replay, m, budget, ops, history + [op], depth - 1)
            }
        }
        for budget in [0, 164, 300] {
            step(SegmentCache(maxBytes: budget), Model(maxBytes: budget), budget, ops, [], 4)
        }
        #expect(failure == nil, "\(failure ?? "")")
        #expect(explored == 3 * (16 + 256 + 4096 + 65536), "explored \(explored)")
    }

    // MARK: TranscriptRetention (pure parts)

    @Test("retention choices start with 'keep everything' (0) and are strictly increasing; labels name the days")
    func retentionChoices() {
        #expect(TranscriptRetention.choices.first == 0)
        #expect(zip(TranscriptRetention.choices, TranscriptRetention.choices.dropFirst()).allSatisfy { $0 < $1 })
        for days in TranscriptRetention.choices.dropFirst() {
            #expect(TranscriptRetention.label(days).contains("\(days)"))
        }
        #expect(!TranscriptRetention.label(0).contains("0"))
    }

    /// Runs on a private preferences suite, where nothing has stored a
    /// retention period, so the check never depends on the user's setting.
    @MainActor
    @Test("sweep with the stored days <= 0 deletes nothing and fails nothing (I07)")
    func sweepNeverActsOnNonPositiveDays() async {
        await withIsolatedPreferences { _ in
            guard TranscriptRetention.days <= 0 else { return }
            let result = await TranscriptRetention.sweep()
            #expect(result.deleted == 0 && result.failed == 0, "swept \(result) with days \(TranscriptRetention.days)")
        }
    }
}
