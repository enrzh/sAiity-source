import Foundation
import Testing

@testable import Syllivra

/// Model-based properties for `FloatRingBuffer` (B14, I01, I02). The model is a
/// plain `[Float]`; samples are compared by bit pattern so NaN and -0 count.
@Suite struct FloatRingBufferPropertyTests {
    private enum Op: CustomStringConvertible {
        case append([Float])
        case appendPointer([Float])
        case dropFirst(Int)
        case drain(upTo: Int)
        case drainAll
        case removeAll(keepingCapacity: Bool)
        case ordered

        var description: String {
            switch self {
            case .append(let v): "append(\(v.count))"
            case .appendPointer(let v): "appendPtr(\(v.count))"
            case .dropFirst(let n): "dropFirst(\(n))"
            case .drain(let n): "drain(upTo: \(n))"
            case .drainAll: "drainAll"
            case .removeAll(let k): "removeAll(\(k))"
            case .ordered: "ordered"
            }
        }
    }

    private static let specialFloats: [Float] = [
        .nan, .infinity, -.infinity, 0, -0.0, .greatestFiniteMagnitude,
        -.greatestFiniteMagnitude, .leastNormalMagnitude, .leastNonzeroMagnitude, 1, -1,
    ]

    private static func sample(_ random: inout SeededRandom) -> Float {
        random.bool(0.2) ? random.element(of: specialFloats) : random.float(in: -1...1)
    }

    private static func bits(_ values: [Float]) -> [UInt32] { values.map(\.bitPattern) }

    /// Applies `op` to both the buffer and the model and compares everything observable.
    private static func apply(_ op: Op, to buffer: inout FloatRingBuffer, model: inout [Float]) throws {
        switch op {
        case .append(let values):
            buffer.append(contentsOf: values)
            model += values
        case .appendPointer(let values):
            values.withUnsafeBufferPointer { buffer.append($0) }
            model += values
        case .dropFirst(let n):
            buffer.dropFirst(n)
            if n > 0 { model.removeFirst(min(n, model.count)) }
        case .drain(let limit):
            var out: [Float] = [42]
            buffer.drain(upTo: limit, into: &out)
            let take = limit > 0 ? min(limit, model.count) : 0
            try require(bits(out) == bits(Array(model.prefix(take))),
                        "drain(upTo: \(limit)) returned \(out.count) samples, model expects \(take)")
            model.removeFirst(take)
        case .drainAll:
            var out: [Float] = [42]
            buffer.drain(into: &out)
            try require(bits(out) == bits(model), "drain(into:) returned \(out.count) samples, model has \(model.count)")
            model.removeAll()
        case .removeAll(let keep):
            buffer.removeAll(keepingCapacity: keep)
            model.removeAll()
        case .ordered:
            break
        }
        try require(buffer.count == model.count, "count \(buffer.count) != model \(model.count) after \(op)")
        try require(buffer.isEmpty == model.isEmpty, "isEmpty disagrees after \(op)")
        try require(bits(buffer.ordered()) == bits(model), "ordered() differs from model after \(op)")
    }

    @Test("random op sequences agree with a [Float] model, including wraparound and growth while wrapped (B14)")
    func modelBased() {
        Property.check("FloatRingBuffer model", maxSize: 60) { random, size in
            let capacity = random.element(of: [-5, 0, 1, 2, 3, 7, 8, 16, random.int(in: 0...64)])
            var buffer = FloatRingBuffer(capacity: capacity)
            var model: [Float] = []
            var trace: [Op] = []
            do {
                for _ in 0..<(size * 2) {
                    let amount = random.element(of: [-3, 0, 1, 2, 3, random.int(in: 0...size + 5), Int.max, Int.min])
                    let op: Op
                    switch random.int(in: 0...9) {
                    case 0, 1, 2:
                        op = .append(random.array(count: 0...(size + 4)) { Self.sample(&$0) })
                    case 3:
                        op = .appendPointer(random.array(count: 0...(size + 4)) { Self.sample(&$0) })
                    case 4, 5: op = .dropFirst(amount)
                    case 6, 7: op = .drain(upTo: amount)
                    case 8: op = random.bool(0.3) ? .drainAll : .removeAll(keepingCapacity: random.bool())
                    default: op = .ordered
                    }
                    trace.append(op)
                    try Self.apply(op, to: &buffer, model: &model)
                }
            } catch {
                throw PropertyFailure("\(error) | capacity \(capacity), trace \(trace)")
            }
        }
    }

    @Test("append that wraps and then forces growth keeps FIFO order (B14 growth while wrapped)")
    func growthWhileWrapped() {
        Property.check("FloatRingBuffer growth while wrapped") { random, size in
            let capacity = random.int(in: 1...12)
            var buffer = FloatRingBuffer(capacity: capacity)
            var model: [Float] = []
            var next: Float = 0
            func values(_ n: Int) -> [Float] { (0..<n).map { _ in next += 1; return next } }
            // Fill, drop a prefix so head > 0, wrap with a second append, then overflow capacity.
            let fill = values(capacity)
            buffer.append(contentsOf: fill); model += fill
            let drop = random.int(in: 1...capacity)
            buffer.dropFirst(drop); model.removeFirst(min(drop, model.count))
            let wrap = values(random.int(in: 1...drop))
            buffer.append(contentsOf: wrap); model += wrap
            let grow = values(random.int(in: capacity...(capacity * 3 + size)))
            buffer.append(contentsOf: grow); model += grow
            try require(buffer.ordered() == model, "order lost after growth: capacity \(capacity), drop \(drop)")
            var out: [Float] = []
            buffer.drain(into: &out)
            try require(out == model && buffer.isEmpty, "drain after growth differs")
        }
    }

    @Test("a drain loop in arbitrary slice sizes reproduces everything appended, in order (I02)")
    func drainSlicesReassemble() {
        Property.check("FloatRingBuffer drain slices") { random, size in
            var buffer = FloatRingBuffer(capacity: random.int(in: 0...8))
            var appended: [Float] = []
            var drained: [Float] = []
            var next: Float = 0
            for _ in 0..<(size * 2) {
                if random.bool(0.6) {
                    let chunk = (0..<random.int(in: 0...size)).map { _ in next += 1; return next }
                    buffer.append(contentsOf: chunk); appended += chunk
                } else {
                    var out: [Float] = []
                    buffer.drain(upTo: random.int(in: -1...size), into: &out)
                    drained += out
                }
            }
            var rest: [Float] = []
            buffer.drain(into: &rest)
            drained += rest
            try require(drained == appended, "drained \(drained.count) samples, appended \(appended.count)")
        }
    }

    /// Checked for all op sequences up to length 5 over capacity 0...3.
    @Test("checked for all op sequences up to length 5 over capacity 0...3")
    func exhaustiveSequences() throws {
        let alphabet: [(String, Int)] = [
            ("append1", 1), ("append3", 3), ("drop1", 1), ("drop2", 2), ("drop5", 5),
            ("drain2", 2), ("drain0", 0), ("drainAll", -1), ("removeKeep", 0), ("removeFree", 0),
        ]
        var sequences = 0
        var failure: String?

        func step(_ buffer: FloatRingBuffer, _ model: [Float], _ counter: Float, _ depth: Int, _ path: [String]) {
            if failure != nil { return }
            sequences += 1
            guard depth > 0 else { return }
            for (name, arg) in alphabet {
                var b = buffer
                var m = model
                var c = counter
                var out: [Float] = []
                switch name {
                case "append1", "append3":
                    let v = (0..<arg).map { _ in c += 1; return c }
                    b.append(contentsOf: v); m += v
                case "drop1", "drop2", "drop5":
                    b.dropFirst(arg); m.removeFirst(min(arg, m.count))
                case "drain2", "drain0":
                    b.drain(upTo: arg, into: &out)
                    let take = min(arg, m.count)
                    if out != Array(m.prefix(take)) { failure = "drain mismatch after \(path + [name])"; return }
                    m.removeFirst(take)
                case "drainAll":
                    b.drain(into: &out)
                    if out != m { failure = "drainAll mismatch after \(path + [name])"; return }
                    m.removeAll()
                case "removeKeep": b.removeAll(keepingCapacity: true); m.removeAll()
                default: b.removeAll(keepingCapacity: false); m.removeAll()
                }
                if b.count != m.count || b.ordered() != m {
                    failure = "state mismatch after \(path + [name]): \(b.ordered()) vs \(m)"
                    return
                }
                step(b, m, c, depth - 1, path + [name])
            }
        }
        for capacity in 0...3 {
            step(FloatRingBuffer(capacity: capacity), [], 0, 5, [])
        }
        #expect(failure == nil, "\(failure ?? "")")
        #expect(sequences == 4 * 111_111, "explored \(sequences) sequences")
    }
}
