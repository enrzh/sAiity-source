import Foundation
import Testing

@testable import Syllivra

/// Properties for the `SpeechGapDetector` wrapper (B22, I28, I29): it is a
/// frame-count facade over `SpeechActivityDetector` with a 48 kHz millisecond
/// conversion for the hold.
@Suite struct SpeechGapDetectorPropertyTests {
    private static func mirroredConfiguration(holdFrames: Int) -> SpeechActivityDetector.Configuration {
        var c = SpeechActivityDetector.Configuration()
        // Exact integer arithmetic where it cannot overflow.
        let (product, overflow) = holdFrames.multipliedReportingOverflow(by: 1000)
        c.holdMs = max(1, overflow ? Int(Double(holdFrames) * 1000 / 48_000) : product / 48_000)
        return c
    }

    @Test("process/processEvent/state mirror a SpeechActivityDetector with the converted hold on random streams (B22)")
    func mirrorsActivityDetector() {
        var gaps = 0
        Property.check("SpeechGapDetector mirror", maxSize: 80) { random, size in
            let hold = random.element(of: [Int.min, -1, 0, 1, 47, 48, 960, 4_800, 14_400, 19_200, 36_000, random.int(in: 0...100_000)])
            var wrapper = SpeechGapDetector(holdFrames: hold)
            var asBool = SpeechGapDetector(holdFrames: hold)
            var model = SpeechActivityDetector(configuration: Self.mirroredConfiguration(holdFrames: hold))
            // Runs of one level, so pauses long enough to fire occur.
            for _ in 0..<(size / 4 + 2) {
                let rms = random.element(of: [0, 0.0095, 0.035, 0.08, 0.5, Float.nan])
                let frames = random.element(of: [1, 480, 960, 4_800])
                for _ in 0..<random.int(in: 1...(size * 3)) {
                    let event = wrapper.processEvent(rms: rms, frames: frames, sampleRate: 48_000)
                    let expected = model.process(rms: rms, frames: frames, sampleRate: 48_000)
                    try require(event == expected, "event \(String(describing: event)) != model \(String(describing: expected))")
                    let flag = asBool.process(rms: rms, frames: frames, sampleRate: 48_000)
                    var isGap = false
                    if case .gap? = expected { isGap = true; gaps += 1 }
                    try require(flag == isGap, "process() returned \(flag), model gap \(isGap)")
                    try require(wrapper.isSpeaking == model.isSpeaking && wrapper.observedSampleCount == model.observedSampleCount
                                && wrapper.noiseFloor.bitPattern == model.noiseFloor.bitPattern
                                && wrapper.currentThreshold.bitPattern == model.currentThreshold.bitPattern, "state differs from model")
                }
            }
            wrapper.reset(); model.reset()
            try require(wrapper.observedSampleCount == 0 && !wrapper.isSpeaking && wrapper.noiseFloor == model.noiseFloor, "reset differs")
        }
        if Property.replaySeed == nil { #expect(gaps > 0, "generator never produced a gap") }
    }

    /// Checked for every holdFrames in 48...1_000_000.
    @Test("holdFrames round trip never gains and loses 0...47 frames (under 1 ms), for all n in 48...1_000_000 (I29, B22)")
    func roundTripExhaustive() {
        var detector = SpeechGapDetector(holdFrames: 1)
        var worst = 0
        for n in 48...1_000_000 {
            detector.holdFrames = n
            let back = detector.holdFrames
            let loss = n - back
            if !(0...47).contains(loss) {
                Issue.record("holdFrames \(n) came back as \(back) (loss \(loss))")
                return
            }
            worst = max(worst, loss)
        }
        #expect(worst == 47, "worst loss \(worst)")
    }

    @Test("holdFrames below one millisecond, zero and negative values read back as exactly 1 ms (48 frames) (I29)")
    func floorIsOneMillisecond() {
        for n in [Int.min, -48_000, -1, 0, 1, 47] {
            var d = SpeechGapDetector(holdFrames: n)
            #expect(d.holdFrames == 48, "init \(n)")
            d.holdFrames = n
            #expect(d.holdFrames == 48, "set \(n)")
        }
    }

    @Test("holdFrames is monotone nondecreasing in the value set, and a set of 48_001 reads back 48_000 (I29 pin)")
    func monotone() {
        Property.check("SpeechGapDetector holdFrames monotone") { random, size in
            let a = random.int(in: -1_000...2_000_000), b = random.int(in: -1_000...2_000_000)
            var da = SpeechGapDetector(holdFrames: 1), db = SpeechGapDetector(holdFrames: 1)
            da.holdFrames = min(a, b); db.holdFrames = max(a, b)
            try require(da.holdFrames <= db.holdFrames, "get(\(min(a, b))) = \(da.holdFrames) > get(\(max(a, b))) = \(db.holdFrames)")
        }
        var d = SpeechGapDetector(holdFrames: 1)
        d.holdFrames = 48_001
        #expect(d.holdFrames == 48_000)
    }

    @Test("the gap latency follows the converted hold: quiet frames until the gap equal max(post-roll, hold) rounded up to the buffer (I28 through the wrapper)")
    func latencyThroughWrapper() {
        Property.check("SpeechGapDetector latency", maxSize: 10) { random, _ in
            let hold = random.int(in: 1_000...90_000)
            var d = SpeechGapDetector(holdFrames: hold)
            let f = random.element(of: [48, 480, 960])
            _ = d.process(rms: 0.035, frames: f, sampleRate: 48_000)
            for _ in 0..<(24_000 / f) { _ = d.process(rms: 0.08, frames: f, sampleRate: 48_000) }
            let end = max(19_200, max(1, hold * 1000 / 48_000) * 48)
            let expectedBuffers = (end + f - 1) / f
            var fired: Int?
            for step in 1...(200_000 / f) where fired == nil {
                if d.process(rms: 0.0095, frames: f, sampleRate: 48_000) { fired = step }
            }
            try require(fired == expectedBuffers, "hold \(hold) frames, buffer \(f): fired at buffer \(String(describing: fired)), expected \(expectedBuffers)")
        }
    }

    @Test("the exposed constants equal the activity detector's defaults")
    func constants() {
        let c = SpeechActivityDetector.Configuration()
        #expect(SpeechGapDetector.absoluteThreshold == c.absoluteThreshold)
        #expect(SpeechGapDetector.headroom == c.offsetMultiplier)
        #expect(SpeechGapDetector.bucketSeconds == c.bucketSeconds)
    }
}
