import Foundation
import Testing

@testable import Syllivra

/// Properties for `CaptionDisplayLifecycle` (B24, I23). The reference model
/// keeps the full history of clear events, so "blocked for two further
/// sentences" is stated independently of the code's set filtering.
@Suite struct CaptionDisplayLifecyclePropertyTests {
    private enum Op: CustomStringConvertible {
        case clear, close, advance
        var description: String { switch self { case .clear: "clear"; case .close: "close"; case .advance: "advance" } }
    }

    private struct Model {
        var id = 0
        var closed = false
        var clears: [Int] = []          // ids that were current when a clear happened

        /// Returns the advance result for `.advance`.
        mutating func apply(_ op: Op) -> Bool? {
            switch op {
            case .clear: clears.append(id); closed = true; return nil
            case .close: closed = true; return nil
            case .advance:
                guard closed else { return false }
                closed = false; id += 1
                return true
            }
        }
        /// A cleared id stays blocked while it is within the two most recent sentences.
        func isCleared(_ x: Int) -> Bool { clears.contains(x) && x >= id - 2 }
    }

    private static func step(_ op: Op, _ life: inout CaptionDisplayLifecycle, _ model: inout Model) throws {
        let expected = model.apply(op)
        switch op {
        case .clear: life.clearCurrentSentence()
        case .close: life.closeSentence()
        case .advance:
            let result = life.advanceIfNeeded()
            try require(result == expected, "advanceIfNeeded returned \(result), expected \(String(describing: expected))")
        }
        try require(life.sentenceID == model.id && life.sentenceClosed == model.closed, "id/closed \(life.sentenceID)/\(life.sentenceClosed) != \(model.id)/\(model.closed) after \(op)")
        try require(life.clearedSentenceIDs.count <= 3 && life.clearedSentenceIDs.allSatisfy { ($0 >= life.sentenceID - 2) && $0 <= life.sentenceID },
                    "cleared ids \(life.clearedSentenceIDs.sorted()) outside [id-2, id] for id \(life.sentenceID)")
        for x in max(-1, model.id - 5)...(model.id + 1) {
            try require(life.isCleared(x) == model.isCleared(x), "isCleared(\(x)) = \(life.isCleared(x)), model \(model.isCleared(x)) after \(op)")
        }
    }

    @Test("random op sequences agree with the model: ids advance only after a close, cleared ids stay blocked for two further sentences (B24, I23)")
    func modelBased() {
        Property.check("CaptionDisplayLifecycle model", maxSize: 60) { random, size in
            var life = CaptionDisplayLifecycle()
            var model = Model()
            var ops: [Op] = []
            do {
                for _ in 0..<(size * 3) {
                    let op = random.element(of: [Op.clear, .close, .advance, .advance])
                    ops.append(op)
                    try Self.step(op, &life, &model)
                }
            } catch { throw PropertyFailure("\(error) | \(ops)") }
        }
    }

    @Test("clearing is idempotent: a second clear changes nothing (B24)")
    func clearIsIdempotent() {
        Property.check("CaptionDisplayLifecycle idempotent clear") { random, size in
            var life = CaptionDisplayLifecycle()
            for _ in 0..<(size * 2) {
                switch random.int(in: 0...2) {
                case 0: life.closeSentence()
                case 1: life.advanceIfNeeded()
                default: break
                }
            }
            var once = life
            once.clearCurrentSentence()
            var twice = once
            twice.clearCurrentSentence()
            try require(once == twice, "second clear changed the value")
        }
    }

    @Test("a manual clear ends in isCleared(current) until the NEXT advance, and closes the sentence so that advance happens (B24)")
    func clearHidesUntilNextAdvance() {
        Property.check("CaptionDisplayLifecycle clear then advance") { random, size in
            var life = CaptionDisplayLifecycle()
            for _ in 0..<random.int(in: 0...size) { life.closeSentence(); life.advanceIfNeeded() }
            let current = life.sentenceID
            life.clearCurrentSentence()
            try require(life.isCleared(current) && life.sentenceClosed, "clear did not hide the current sentence")
            try require(life.advanceIfNeeded() && life.sentenceID == current + 1, "advance after clear did not move on")
            try require(!life.isCleared(life.sentenceID), "the new sentence inherited the clear")
            try require(life.isCleared(current), "the late translation of the cleared id is no longer blocked")
        }
    }

    @Test("advanceIfNeeded without a close is a no-op returning false (B24)")
    func advanceWithoutCloseIsNoOp() {
        var life = CaptionDisplayLifecycle()
        let before = life
        let moved = life.advanceIfNeeded()
        #expect(!moved)
        #expect(life == before)
        life.closeSentence()
        life.closeSentence()      // double close still advances once
        let first = life.advanceIfNeeded()
        let second = life.advanceIfNeeded()
        #expect(first && !second)
        #expect(life.sentenceID == 1)
    }

    /// Checked for all op sequences up to length 10 over {clear, close, advance}.
    @Test("checked for all op sequences up to length 10 over clear, close, advance")
    func exhaustive() {
        var explored = 0
        var failure: String?
        func recurse(_ life: CaptionDisplayLifecycle, _ model: Model, _ depth: Int, _ path: [Op]) {
            if failure != nil || depth == 0 { return }
            for op in [Op.clear, .close, .advance] {
                var l = life, m = model
                explored += 1
                do { try Self.step(op, &l, &m) } catch { failure = "\(error) | \(path + [op])"; return }
                recurse(l, m, depth - 1, path + [op])
            }
        }
        recurse(CaptionDisplayLifecycle(), Model(), 10, [])
        #expect(failure == nil, "\(failure ?? "")")
        #expect(explored == (59_049 * 3 - 3) / 2, "explored \(explored)")
    }
}
