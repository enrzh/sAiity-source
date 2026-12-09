import Foundation
import Testing

@testable import Syllivra

/// Model-based properties for `BoundedCache` (I03, I04). The model is an array
/// of (key, value) pairs in write order: eviction is FIFO by last write, and a
/// read does not refresh. Code and comment used to claim LRU (I04).
@Suite struct BoundedCachePropertyTests {
    private enum Op: CustomStringConvertible {
        case set(Int, Int)
        case remove(Int)
        case get(Int)
        case removeAll(Bool)

        var description: String {
            switch self {
            case .set(let k, let v): "set(\(k)=\(v))"
            case .remove(let k): "remove(\(k))"
            case .get(let k): "get(\(k))"
            case .removeAll(let keep): "removeAll(\(keep))"
            }
        }
    }

    private struct Model {
        let capacity: Int
        var pairs: [(key: Int, value: Int)] = []

        mutating func apply(_ op: Op) {
            switch op {
            case .set(let k, let v):
                pairs.removeAll { $0.key == k }
                pairs.append((k, v))
                while pairs.count > capacity { pairs.removeFirst() }
            case .remove(let k): pairs.removeAll { $0.key == k }
            case .get: break
            case .removeAll: pairs.removeAll()
            }
        }
        func value(_ k: Int) -> Int? { pairs.first { $0.key == k }?.value }
    }

    private static func check(_ cache: inout BoundedCache<Int, Int>, _ model: Model, keys: ClosedRange<Int>,
                              after op: Op) throws {
        try require(cache.count == model.pairs.count, "count \(cache.count) != model \(model.pairs.count) after \(op)")
        try require(cache.count <= cache.capacity, "count \(cache.count) exceeds capacity \(cache.capacity)")
        for k in keys {
            try require(cache[k] == model.value(k), "value for key \(k) is \(String(describing: cache[k])), model \(String(describing: model.value(k))) after \(op)")
        }
    }

    private static func apply(_ op: Op, _ cache: inout BoundedCache<Int, Int>) {
        switch op {
        case .set(let k, let v): cache[k] = v
        case .remove(let k): cache[k] = nil
        case .get(let k): _ = cache[k]
        case .removeAll(let keep): cache.removeAll(keepingCapacity: keep)
        }
    }

    @Test("capacity is clamped to at least 1 for any requested capacity (I03)")
    func capacityClamp() {
        for requested in [Int.min, -1, 0, 1, 2, 1000, Int.max] {
            let cache = BoundedCache<Int, Int>(capacity: requested)
            #expect(cache.capacity == max(1, requested))
        }
    }

    @Test("random op sequences agree with a FIFO model and never exceed capacity (I03, I04)")
    func modelBased() {
        Property.check("BoundedCache model") { random, size in
            let requested = random.element(of: [Int.min, -3, 0, 1, 2, 3, 5, random.int(in: 1...20)])
            var cache = BoundedCache<Int, Int>(capacity: requested)
            var model = Model(capacity: max(1, requested))
            let keys = 0...random.int(in: 0...(size / 2 + 1))
            for _ in 0..<(size * 3) {
                let op: Op
                switch random.int(in: 0...7) {
                case 0, 1, 2, 3: op = .set(random.int(in: keys), random.int(in: -100...100))
                case 4: op = .remove(random.int(in: keys))
                case 5, 6: op = .get(random.int(in: keys))
                default: op = .removeAll(random.bool())
                }
                Self.apply(op, &cache)
                model.apply(op)
                try Self.check(&cache, model, keys: keys, after: op)
            }
        }
    }

    @Test("a read does not refresh recency: eviction is FIFO by last write (I04, pins actual behaviour)")
    func readDoesNotRefresh() {
        var c = BoundedCache<String, Int>(capacity: 2)
        c["a"] = 1; c["b"] = 2
        _ = c["a"]
        c["c"] = 3
        #expect(c["a"] == nil && c["b"] == 2 && c["c"] == 3)
    }

    @Test("overwriting a key moves it to the newest position (I04)")
    func overwriteRefreshes() {
        var c = BoundedCache<String, Int>(capacity: 2)
        c["a"] = 1; c["b"] = 2
        c["a"] = 10
        c["c"] = 3
        #expect(c["a"] == 10 && c["b"] == nil && c["c"] == 3)
    }

    /// Checked for all op sequences up to length 5 over capacity 0...3 and keys 0...2.
    @Test("checked for all op sequences up to length 5 over capacity 0...3 and keys 0...2")
    func exhaustive() throws {
        let ops: [Op] = (0...2).flatMap { [Op.set($0, 0), .remove($0), .get($0)] } + [.removeAll(true), .removeAll(false)]
        var explored = 0
        var failure: String?
        func step(_ cache: BoundedCache<Int, Int>, _ model: Model, _ counter: Int, _ depth: Int, _ path: [Op]) {
            if failure != nil { return }
            explored += 1
            guard depth > 0 else { return }
            for template in ops {
                var op = template
                if case .set(let k, _) = template { op = .set(k, counter + 1) }
                var c = cache, m = model
                Self.apply(op, &c)
                m.apply(op)
                do { try Self.check(&c, m, keys: 0...2, after: op) } catch {
                    failure = "\(error) | path \(path + [op])"; return
                }
                step(c, m, counter + 1, depth - 1, path + [op])
            }
        }
        for capacity in 0...3 {
            step(BoundedCache<Int, Int>(capacity: capacity), Model(capacity: max(1, capacity)), 0, 5, [])
        }
        #expect(failure == nil, "\(failure ?? "")")
        #expect(explored == 4 * (1 + 11 + 121 + 1331 + 14641 + 161051), "explored \(explored)")
    }
}
