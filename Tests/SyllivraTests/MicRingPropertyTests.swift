import Foundation
import Testing

@testable import Syllivra

/// Model-based properties for `MicRing` and `MicMix` (B50, I31, I32). The model
/// is a `[Float]` queue; mixing is `clamp(dst + src, -1, 1)` per slot.
@Suite struct MicRingPropertyTests {
    private enum Op: CustomStringConvertible {
        case push([Float])
        case mix(count: Int, dst: [Float])

        var description: String {
            switch self {
            case .push(let v): "push(\(v.count))"
            case .mix(let c, _): "mix(count: \(c))"
            }
        }
    }

    private static func clamp(_ x: Float) -> Float { min(1, max(-1, x)) }

    /// Applies `op` to ring and model; compares queue state and mix output.
    private static func apply(_ op: Op, _ ring: inout MicRing, _ model: inout [Float]) throws {
        switch op {
        case .push(let values):
            ring.push(values)
            model += values
            if model.count > ring.capacity { model.removeFirst(model.count - ring.capacity) }
        case .mix(let count, let dst):
            var buffer = dst + [0]   // one spare slot so count 0 still has a valid base address
            let take = min(count, model.count)
            let expected = (0..<count).map { clamp(dst[$0] + ($0 < take ? model[$0] : 0)) }
            buffer.withUnsafeMutableBufferPointer { ring.mix(into: $0.baseAddress!, count: count) }
            for i in 0..<count {
                try require(buffer[i] == expected[i] && buffer[i] >= -1 && buffer[i] <= 1,
                            "slot \(i): got \(buffer[i]), expected \(expected[i])")
            }
            try require(buffer[count] == 0, "mix wrote past count")
            model.removeFirst(take)
        }
        try require(ring.samples == model, "queue \(ring.samples.count) samples != model \(model.count) after \(op)")
        try require(ring.samples.count <= ring.capacity, "count exceeds capacity after \(op)")
    }

    @Test("random push/mix sequences agree with the queue model: bounded, newest kept, FIFO, output in [-1, 1] (B50, I31)")
    func modelBased() {
        Property.check("MicRing model") { random, size in
            let capacity = random.element(of: [0, 1, 2, 3, 8, random.int(in: 0...48)])
            var ring = MicRing(capacity: capacity)
            var model: [Float] = []
            // Finite values only, up to the largest finite magnitude: sums may overflow to inf, which must clip to 1.
            func value(_ r: inout SeededRandom) -> Float {
                r.bool(0.1) ? r.element(of: [Float.greatestFiniteMagnitude, -.greatestFiniteMagnitude, 1, -1, 0, -0.0, 0.5])
                            : r.float(in: -1.5...1.5)
            }
            for _ in 0..<(size * 2) {
                if random.bool(0.5) {
                    try Self.apply(.push(random.array(count: 0...(size + 4)) { value(&$0) }), &ring, &model)
                } else {
                    let count = random.element(of: [0, 1, 2, random.int(in: 0...(size + 6))])
                    let dst = (0..<count).map { _ in value(&random) }
                    try Self.apply(.mix(count: count, dst: dst), &ring, &model)
                }
            }
        }
    }

    @Test("overflow keeps exactly the newest `capacity` samples of everything pushed (B50)")
    func newestKept() {
        Property.check("MicRing newest kept") { random, size in
            let capacity = random.int(in: 0...20)
            var ring = MicRing(capacity: capacity)
            var all: [Float] = []
            var next: Float = 0
            for _ in 0..<(size + 2) {
                let chunk = (0..<random.int(in: 0...(capacity + 10))).map { _ in next += 1; return next }
                ring.push(chunk)
                all += chunk
                try require(ring.samples == Array(all.suffix(capacity)), "retained samples are not the newest \(capacity)")
            }
        }
    }

    @Test("mixing consumes exactly min(count, queued) and only those, in arrival order (B50)")
    func consumesMinimum() {
        Property.check("MicRing consumption") { random, size in
            var ring = MicRing(capacity: 64)
            let queued = random.int(in: 0...30)
            ring.push((0..<queued).map { Float($0 + 1) / 100 })
            let count = random.int(in: 0...(size + 10))
            var dst = [Float](repeating: 0, count: count + 1)
            dst.withUnsafeMutableBufferPointer { ring.mix(into: $0.baseAddress!, count: count) }
            let consumed = min(count, queued)
            try require(ring.samples.count == queued - consumed, "left \(ring.samples.count), expected \(queued - consumed)")
            try require(ring.samples == (consumed..<queued).map { Float($0 + 1) / 100 }, "remaining samples are not the tail")
            for i in 0..<consumed { try require(dst[i] == Float(i + 1) / 100, "slot \(i) did not receive sample \(i)") }
            for i in consumed..<count { try require(dst[i] == 0, "underrun slot \(i) was not left silent") }
        }
    }

    /// Checked for all op sequences up to length 5 over capacity 0...3.
    @Test("checked for all op sequences up to length 5 over capacity 0...3")
    func exhaustive() {
        var failure: String?
        var explored = 0
        func step(_ ring: MicRing, _ model: [Float], _ counter: Float, _ depth: Int, _ path: [String]) {
            if failure != nil || depth == 0 { return }
            for kind in 0..<6 {
                var r = ring, m = model, c = counter
                var op: Op
                switch kind {
                case 0, 1, 2:
                    let n = [1, 2, 4][kind]
                    op = .push((0..<n).map { _ in c += 0.01; return c })
                default:
                    let count = [0, 1, 3][kind - 3]
                    op = .mix(count: count, dst: (0..<count).map { _ in 0.25 })
                }
                explored += 1
                do { try Self.apply(op, &r, &m) } catch { failure = "\(error) | \(path + ["\(op)"])"; return }
                step(r, m, c, depth - 1, path + ["\(op)"])
            }
        }
        for capacity in 0...3 { step(MicRing(capacity: capacity), [], 0, 5, []) }
        #expect(failure == nil, "\(failure ?? "")")
        #expect(explored == 4 * (6 + 36 + 216 + 1296 + 7776), "explored \(explored)")
    }

    @Test("infinite sums clip to full scale; NaN input is not sanitised (finding, pins actual behaviour)")
    func nonFiniteInput() {
        var ring = MicRing(capacity: 8)
        ring.push([.infinity, -.infinity, .nan, 0.5])
        var dst: [Float] = [0, 0, 0, 0.9]
        dst.withUnsafeMutableBufferPointer { ring.mix(into: $0.baseAddress!, count: 4) }
        #expect(dst[0] == 1 && dst[1] == -1)
        #expect(dst[2].isNaN)       // the clip lets NaN through; microphone samples are finite in practice
        #expect(dst[3] == 1)
    }

    @Test("MicMix.shouldStart is requested && current for every input (I32)")
    func shouldStartTruthTable() {
        for requested in [false, true] {
            for current in [false, true] {
                #expect(MicMix.shouldStart(requested: requested, current: current) == (requested && current))
            }
        }
    }
}
