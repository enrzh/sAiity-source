import Foundation
import Testing

@testable import Syllivra

/// Properties for `SpeechGap` (I28, I29), checked on the pure `frames(holdMs:at:)`.
@Suite struct SpeechGapPropertyTests {
    /// The holds the detector is exercised over: from its post-roll to 2 s.
    static let holdSweep = 400...2000

    /// Checked for every hold in holdSweep at 8, 16, 22.05, 44.1, 48, 88.2, 96 and 192 kHz.
    @Test("frames(holdMs:at:) equals floor(holdMs x rate / 1000) for every swept hold at common rates (I29)")
    func holdFramesIsExact() {
        var bad: [String] = []
        for rate in [8_000, 16_000, 22_050, 44_100, 48_000, 88_200, 96_000, 192_000] {
            for hold in Self.holdSweep {
                let got = SpeechGap.frames(holdMs: hold, at: Double(rate))
                let expected = hold * rate / 1000
                if got != expected { bad.append("\(hold) ms @ \(rate) Hz: \(got) != \(expected)") }
            }
        }
        #expect(bad.isEmpty, "\(bad.count) mismatches, first: \(bad.prefix(3))")
    }

    @Test("frames(holdMs:at:) is monotone in both the hold and the rate")
    func holdFramesMonotone() {
        Property.check("SpeechGap.frames monotone") { random, _ in
            let h1 = random.int(in: Self.holdSweep), h2 = random.int(in: Self.holdSweep)
            let r1 = random.double(in: 8_000...192_000), r2 = random.double(in: 8_000...192_000)
            let low = SpeechGap.frames(holdMs: min(h1, h2), at: min(r1, r2))
            let high = SpeechGap.frames(holdMs: max(h1, h2), at: max(r1, r2))
            try require(low <= high, "(\(min(h1, h2)) ms, \(min(r1, r2)) Hz) -> \(low) > (\(max(h1, h2)) ms, \(max(r1, r2)) Hz) -> \(high)")
        }
    }

    @Test("the fixed hold is not below the detector's post-roll, and equals the default gate hold at 48 kHz (I28)")
    func defaultsAreConsistent() {
        #expect(SpeechGap.holdMs == 750)
        #expect(SpeechGap.holdMs >= SpeechActivityDetector.Configuration().postRollMs)
        #expect(Self.holdSweep.lowerBound >= SpeechActivityDetector.Configuration().postRollMs)
        #expect(SpeechGap.frames(holdMs: SpeechGap.holdMs, at: 48_000) == 36_000)
    }
}
