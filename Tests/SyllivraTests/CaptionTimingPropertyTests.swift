import Foundation
import Testing

@testable import Syllivra

@Suite("Caption timing and endpoint properties")
struct CaptionTimingPropertyTests {
    private static func anyDouble(_ r: inout SeededRandom) -> Double {
        switch r.int(in: 0...9) {
        case 0: return r.element(of: [.nan, .infinity, -.infinity, -0.0, .greatestFiniteMagnitude,
                                      -.greatestFiniteMagnitude, .leastNonzeroMagnitude])
        case 1: return r.double(in: -1e6...0)
        case 2: return r.double(in: 0...1e9)
        default: return r.double(in: 0...7_200)
        }
    }

    private static func text(_ r: inout SeededRandom) -> String {
        r.words(from: CaptionGen.english + CaptionGen.chinese, count: 0...60)
    }

    @Test("B13/I12 range is total: finite, 0 ≤ start ≤ end, at most 12 s, end on the audio clock")
    func b13Total() {
        Property.check("B13 total") { r, _ in
            let audioEnd = Self.anyDouble(&r), previousEnd = Self.anyDouble(&r)
            let text = Self.text(&r)
            let range = CaptionTiming.range(for: text, audioEnd: audioEnd, previousEnd: previousEnd)
            let detail = "audioEnd \(audioEnd) previousEnd \(previousEnd) -> \(range)"
            try require(range.start.isFinite && range.end.isFinite, "non-finite: \(detail)")
            try require(0 <= range.start && range.start <= range.end, "order: \(detail)")
            try require(range.end - range.start <= 12, "too long: \(detail)")
            let previous = previousEnd.isFinite ? max(0, previousEnd) : 0
            if audioEnd.isFinite {
                try require(range.end == max(0, audioEnd), "end off the audio clock: \(detail)")
            } else {
                try require(range.end == previous, "non-finite clock: \(detail)")
            }
            try require(range.start >= min(previous, range.end), "start before previous end: \(detail)")
        }
    }

    @Test("B13 chained ranges on a nondecreasing clock are monotone and non-overlapping")
    func b13Chained() {
        Property.check("B13 chained", maxSize: 80) { r, size in
            var clock = r.bool(0.2) ? 0 : r.double(in: 0...100)
            var previousEnd = r.bool(0.2) ? Self.anyDouble(&r) : 0
            var lastEnd = -Double.infinity
            for _ in 0..<size {
                clock += r.bool(0.2) ? 0 : r.double(in: 0...5)
                let range = CaptionTiming.range(for: Self.text(&r), audioEnd: clock, previousEnd: previousEnd)
                if lastEnd.isFinite {
                    try require(range.start >= lastEnd, "overlap: \(range) after \(lastEnd)")
                    try require(range.end >= lastEnd, "end went back: \(range) after \(lastEnd)")
                }
                try require(range.start <= range.end, "inverted \(range)")
                lastEnd = range.end
                previousEnd = range.end
            }
        }
    }

    @Test("I13 endpoint policy: empty waits, a sentence end finalizes, short unpunctuated text waits")
    func i13EndpointPolicy() {
        Property.check("I13 endpoint policy") { r, _ in
            let text = r.bool(0.1) ? "" : r.string(from: Array("ab c。"), length: 1...150)
            let terminator = r.bool()
            let decision = CaptionEndpointPolicy.decide(
                text: text, age: r.double(in: 0...10), repeatedPartials: r.int(in: 0...6),
                hasSentenceTerminator: terminator, maximumAge: 3.5, minimumCharacters: 28,
                maximumCharacters: 110)
            if text.isEmpty { try require(decision == .wait, "empty finalized") }
            else if terminator { try require(decision == .finalize, "terminator waited") }
            else if text.count < 28 { try require(decision == .wait, "short text finalized") }
            else if text.count >= 110 { try require(decision == .finalize, "long text waited") }
        }
    }
}
