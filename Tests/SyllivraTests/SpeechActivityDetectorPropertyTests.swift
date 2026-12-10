import Foundation
import Testing

@testable import Syllivra

/// Properties for `SpeechActivityDetector` (B21, B22, I26, I27, I28). Pause
/// scenarios use a constant loud burst after one soft buffer that sets the
/// floor, so the expected buffer index of every event can be computed exactly.
@Suite struct SpeechActivityDetectorPropertyTests {
    private static let soft: Float = 0.035
    private static let loud: Float = 0.08

    private static func randomConfiguration(_ random: inout SeededRandom) -> SpeechActivityDetector.Configuration {
        var c = SpeechActivityDetector.Configuration()
        c.onsetMultiplier = random.float(in: 1...4)
        c.offsetMultiplier = random.float(in: 1...Float(c.onsetMultiplier))
        c.minimumSpeechMs = random.element(of: [-5, 0, 1, 50, 100, 300])
        c.preRollMs = random.element(of: [-100, 0, 100, 200, 400])
        c.postRollMs = random.element(of: [-1, 0, 100, 400, 800])
        c.holdMs = random.element(of: [-10, 0, 1, 300, 750, 2000, random.int(in: 1...2000)])
        c.absoluteThreshold = random.element(of: [0, 0.0056, 0.02])
        c.bucketSeconds = random.element(of: [0, 0.01, 0.5, 6])
        return c
    }

    private static func frameCounts(_ c: SpeechActivityDetector.Configuration, rate: Float) -> (minSpeech: Int, end: Int) {
        // Exact integer arithmetic: floor(ms x rate / 1000), at least one frame.
        let r = Int(rate)
        let minSpeech = max(1, c.minimumSpeechMs * r / 1000)
        let post = max(1, c.postRollMs * r / 1000)
        let hold = max(1, c.holdMs * r / 1000)
        return (minSpeech, max(post, hold))
    }

    private static let rates: [Float] = [8_000, 16_000, 44_100, 48_000, 96_000]

    // MARK: Structure over arbitrary streams

    @Test("arbitrary buffer streams: events alternate, ranges are sane, rejected buffers change nothing, sample clock is the sum of accepted frames (B21, I26)")
    func structuralInvariants() {
        var starts = 0, gaps = 0
        Property.check("SpeechActivityDetector structure", maxSize: 80) { random, size in
            let config = Self.randomConfiguration(&random)
            var detector = SpeechActivityDetector(configuration: config)
            var accepted = 0
            var speaking = false
            var lastStart: Int?
            let levels: [Float] = [0, 0.001, 0.0095, 0.035, 0.08, 0.5, 1, 4]
            for _ in 0..<(size * 4) {
                let rate = random.bool(0.1) ? random.element(of: [0, -1, .nan, .infinity, 2e18, 1e30, 1e9]) : random.element(of: Self.rates)
                let rms: Float = random.bool(0.1) ? random.element(of: [.nan, .infinity, -.infinity, -1, -0.0]) : random.element(of: levels)
                let frames = random.element(of: [-3, 0, 1, 7, Int(rate.isFinite && rate > 0 && rate < 1e6 ? rate / 50 : 960), random.int(in: 1...5_000), 1 << 30])
                let valid = frames > 0 && rate > 0 && rate <= 1e9 && rms.isFinite
                let floorBefore = detector.noiseFloor.bitPattern
                let thresholdBefore = detector.currentThreshold.bitPattern
                let speakingBefore = detector.isSpeaking
                let event = detector.process(rms: rms, frames: frames, sampleRate: rate)
                if !valid {
                    try require(event == nil, "rejected buffer produced \(String(describing: event))")
                    try require(detector.observedSampleCount == accepted, "rejected buffer advanced the clock")
                    try require(detector.noiseFloor.bitPattern == floorBefore && detector.currentThreshold.bitPattern == thresholdBefore
                                && detector.isSpeaking == speakingBefore, "rejected buffer changed state")
                    continue
                }
                accepted += frames
                try require(detector.observedSampleCount == accepted, "observedSampleCount \(detector.observedSampleCount) != Σ frames \(accepted)")
                try require(detector.noiseFloor >= 0 && detector.noiseFloor <= max(0, rms), "floor \(detector.noiseFloor) outside 0...\(rms)")
                try require(detector.currentThreshold >= config.absoluteThreshold, "threshold below absolute floor")
                let counts = Self.frameCounts(config, rate: rate)
                switch event {
                case .speechStarted(let range)?:
                    try require(!speaking, "speechStarted while already speaking")
                    try require(range.lowerBound >= 0 && range.upperBound == accepted && range.count >= min(accepted, counts.minSpeech),
                                "bad speechStarted range \(range) at clock \(accepted)")
                    try require(detector.isSpeaking, "not speaking after speechStarted")
                    try require(rms >= detector.currentThreshold, "onset below the offset threshold (hysteresis inverted)")
                    speaking = true; lastStart = range.lowerBound; starts += 1
                case .gap(let range)?:
                    try require(speaking, "gap without speech")
                    try require(range.lowerBound == lastStart && range.upperBound == accepted && range.count >= counts.end,
                                "bad gap range \(range), start \(String(describing: lastStart)), end frames \(counts.end)")
                    try require(!detector.isSpeaking, "still speaking after gap")
                    try require(rms <= detector.currentThreshold, "gap fired on a buffer above the offset threshold")
                    speaking = false; lastStart = nil; gaps += 1
                case nil:
                    try require(detector.isSpeaking == speaking, "speaking flag changed without an event")
                }
            }
        }
        if Property.replaySeed == nil { #expect(starts > 0 && gaps > 0, "stream generator never produced events (starts \(starts), gaps \(gaps))") }
    }

    @Test("reset returns to a state indistinguishable from a fresh detector (B21)")
    func resetIsFresh() {
        Property.check("SpeechActivityDetector reset", maxSize: 60) { random, size in
            let config = Self.randomConfiguration(&random)
            let stream: [(Float, Int)] = random.array(count: 1...(size * 3)) { r in
                (r.element(of: [0, 0.0095, 0.035, 0.08, 0.5]), r.element(of: [480, 960, 4_800]))
            }
            var fresh = SpeechActivityDetector(configuration: config)
            var reused = SpeechActivityDetector(configuration: config)
            for _ in 0..<random.int(in: 0...40) {
                _ = reused.process(rms: random.element(of: [0, 0.035, 0.08, 0.5]), frames: 960, sampleRate: 48_000)
            }
            reused.reset()
            for (rms, frames) in stream {
                let a = fresh.process(rms: rms, frames: frames, sampleRate: 48_000)
                let b = reused.process(rms: rms, frames: frames, sampleRate: 48_000)
                try require(a == b, "event differs after reset: \(String(describing: a)) vs \(String(describing: b))")
                try require(fresh.noiseFloor.bitPattern == reused.noiseFloor.bitPattern
                            && fresh.observedSampleCount == reused.observedSampleCount
                            && fresh.isSpeaking == reused.isSpeaking, "state differs after reset")
            }
        }
    }

    @Test("a buffer with NaN or infinite rms is ignored entirely (I30 at the detector)")
    func nonFiniteRmsIsIgnored() {
        Property.check("SpeechActivityDetector non-finite rms", maxSize: 60) { random, size in
            let stream: [(Float, Int)] = random.array(count: 1...(size * 2)) { r in
                (r.element(of: [0, 0.0095, 0.035, 0.08]), r.element(of: [480, 960, 4_800]))
            }
            var clean = SpeechActivityDetector()
            var noisy = SpeechActivityDetector()
            for (rms, frames) in stream {
                if random.bool(0.4) {
                    let bad = random.element(of: [Float.nan, .infinity, -.infinity])
                    try require(noisy.process(rms: bad, frames: frames, sampleRate: 48_000) == nil, "non-finite rms produced an event")
                }
                let a = clean.process(rms: rms, frames: frames, sampleRate: 48_000)
                let b = noisy.process(rms: rms, frames: frames, sampleRate: 48_000)
                try require(a == b && clean.observedSampleCount == noisy.observedSampleCount
                            && clean.noiseFloor.bitPattern == noisy.noiseFloor.bitPattern, "non-finite buffer leaked into state")
            }
        }
    }

    // MARK: Pauses (B22)

    private struct Plan {
        var bursts: [Int]      // loud buffers per burst
        var pauses: [Int]      // silent buffers after each burst
    }

    @Test("a pause shorter than max(hold, post-roll) produces no gap, a longer one exactly one, at the exact buffer (B22)")
    func pauseThreshold() {
        var firedPauses = 0, quietPauses = 0
        Property.check("SpeechActivityDetector pause threshold", maxSize: 40) { random, size in
            var config = SpeechActivityDetector.Configuration()
            config.holdMs = random.element(of: [1, 100, 300, 400, 750, random.int(in: 1...1000)])
            config.postRollMs = random.element(of: [0, 100, 400, 600])
            config.minimumSpeechMs = random.element(of: [1, 50, 100, 200])
            config.preRollMs = random.element(of: [0, 200, 400])
            let rate = random.element(of: Self.rates)
            let f = random.element(of: [1, 7, Int(rate) / 100, Int(rate) / 50, Int(rate) / 10].filter { $0 > 0 })
            let counts = Self.frameCounts(config, rate: rate)
            let silence: Float = random.element(of: [0, 0.0001, 0.0095, 0.02, 0.03])
            // Total scenario stays under one 6 s bucket so the floor never rises into the loud level.
            let budget = Int(rate * 5)
            var plan = Plan(bursts: [], pauses: [])
            var used = f
            for _ in 0..<random.int(in: 1...3) {
                let burst = max(1, Int((Double(counts.minSpeech) / Double(f)).rounded(.up))) + random.int(in: 0...3)
                let wanted = random.element(of: [counts.end / 2, counts.end - f, counts.end, counts.end + f, counts.end * 2, random.int(in: 0...(counts.end * 2))])
                let pause = max(1, Int((Double(max(wanted, 1)) / Double(f)).rounded(.up)))
                if used + (burst + pause) * f > budget { break }
                used += (burst + pause) * f
                plan.bursts.append(burst); plan.pauses.append(pause)
            }
            guard !plan.bursts.isEmpty else { return }

            var detector = SpeechActivityDetector(configuration: config)
            var events: [(String, Int, Range<Int>)] = []   // kind, clock, range
            var clock = 0
            func feed(_ rms: Float) {
                clock += f
                switch detector.process(rms: rms, frames: f, sampleRate: rate) {
                case .speechStarted(let r)?: events.append(("start", clock, r))
                case .gap(let r)?: events.append(("gap", clock, r))
                case nil: break
                }
            }
            feed(Self.soft)
            var expected: [(String, Int)] = []
            var speaking = false
            for (burst, pause) in zip(plan.bursts, plan.pauses) {
                let burstStart = clock
                for i in 1...burst {
                    feed(Self.loud)
                    if !speaking, i * f >= counts.minSpeech { speaking = true; expected.append(("start", burstStart + i * f)) }
                }
                let pauseStart = clock
                for j in 1...pause {
                    feed(silence)
                    if speaking, j * f >= counts.end, !(expected.last?.0 == "gap" && expected.last!.1 > pauseStart) {
                        expected.append(("gap", pauseStart + j * f)); speaking = false
                    }
                }
            }
            firedPauses += expected.filter { $0.0 == "gap" }.count
            quietPauses += plan.pauses.count - expected.filter { $0.0 == "gap" }.count
            let got = events.map { ($0.0, $0.1) }
            try require(got.count == expected.count && zip(got, expected).allSatisfy { $0 == $1 },
                        "events \(got) != expected \(expected) | f \(f) rate \(rate) end \(counts.end) min \(counts.minSpeech) plan \(plan)")
            // Gap ranges start where the matching speech started and end at the firing buffer.
            for (index, event) in events.enumerated() where event.0 == "gap" {
                let start = events[..<index].last { $0.0 == "start" }!
                try require(event.2.lowerBound == start.2.lowerBound && event.2.upperBound == event.1, "gap range \(event.2) does not span its speech \(start.2)")
            }
        }
        if Property.replaySeed == nil { #expect(firedPauses > 0 && quietPauses > 0, "scenarios covered only one side (fired \(firedPauses), quiet \(quietPauses))") }
    }

    @Test("the noise floor forgets pre-roll silence once two 6 s buckets have passed (B21)")
    func floorForgets() {
        Property.check("SpeechActivityDetector floor forgets", maxSize: 20) { random, _ in
            var detector = SpeechActivityDetector()
            let rate: Float = 48_000
            let quiet = random.float(in: 0...0.01)
            let level = random.float(in: 0.02...0.3)
            let f = 4_800
            for _ in 0..<random.int(in: 1...20) { _ = detector.process(rms: quiet, frames: f, sampleRate: rate) }
            try require(detector.noiseFloor == quiet, "floor did not track the quiet pre-roll")
            for _ in 0..<130 { _ = detector.process(rms: level, frames: f, sampleRate: rate) }   // ≥ 13 s
            try require(detector.noiseFloor == level, "floor \(detector.noiseFloor) still remembers pre-roll \(quiet), expected \(level)")
        }
    }

    // MARK: Hold range (I28)

    private static func quietMsUntilGap(holdMs: Int, postRollMs: Int = 400, bufferMs: Int = 10) -> Int? {
        var config = SpeechActivityDetector.Configuration()
        config.holdMs = holdMs
        config.postRollMs = postRollMs
        var detector = SpeechActivityDetector(configuration: config)
        let frames = 48 * bufferMs
        _ = detector.process(rms: soft, frames: frames, sampleRate: 48_000)
        for _ in 0..<12 { _ = detector.process(rms: loud, frames: frames, sampleRate: 48_000) }
        for step in 1...(3_000 / bufferMs) {
            if case .gap? = detector.process(rms: 0.0095, frames: frames, sampleRate: 48_000) { return step * bufferMs }
        }
        return nil
    }

    /// Checked for all inputs in `SpeechGapPropertyTests.holdSweep`, with 10 ms buffers.
    @Test("every hold in SpeechGapPropertyTests.holdSweep gives a distinct pause length: gap fires after hold rounded up to the buffer (I28)")
    func everySelectableHoldIsDistinguishable() {
        var previous = 0
        for hold in SpeechGapPropertyTests.holdSweep {
            let fired = Self.quietMsUntilGap(holdMs: hold)
            let expected = (hold + 9) / 10 * 10
            #expect(fired == expected, "hold \(hold) ms fired after \(String(describing: fired)) ms, expected \(expected)")
            #expect((fired ?? 0) >= previous, "gap latency not monotone at hold \(hold)")
            previous = fired ?? 0
        }
        #expect(SpeechGapPropertyTests.holdSweep.lowerBound >= SpeechActivityDetector.Configuration().postRollMs,
                "range allows holds below the post-roll, which are indistinguishable")
    }

    @Test("holds shorter than the post-roll all fire at the post-roll (pins I28 behaviour)")
    func shortHoldsCollapseToPostRoll() {
        for hold in [1, 100, 300, 350, 399, 400] {
            #expect(Self.quietMsUntilGap(holdMs: hold) == 400, "hold \(hold)")
        }
        #expect(Self.quietMsUntilGap(holdMs: 401) == 410)
    }

    // MARK: Sample rate robustness (I27)

    @Test("non-finite or absurd sample rates are ignored instead of trapping (I27)")
    func absurdSampleRates() {
        var detector = SpeechActivityDetector()
        for rate: Float in [.infinity, 2e18, 1e30, .greatestFiniteMagnitude, .nan, -.infinity, 0, -1] {
            #expect(detector.process(rms: 0.1, frames: 1, sampleRate: rate) == nil)
            #expect(detector.observedSampleCount == 0)
        }
        // A real rate still works afterwards.
        _ = detector.process(rms: 0.1, frames: 480, sampleRate: 48_000)
        #expect(detector.observedSampleCount == 480)
    }
}
