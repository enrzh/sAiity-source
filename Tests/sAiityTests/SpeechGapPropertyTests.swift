import Foundation
import Testing

@testable import sAiity

/// Properties for `SpeechGap` (I28, I29). `holdMs` lives in `UserDefaults`, so
/// the suite is serialised and restores the stored value.
@Suite(.serialized) struct SpeechGapPropertyTests {
    private static func withHold<T>(_ body: () throws -> T) rethrows -> T {
        let key = "speechGapHoldMs"
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        return try body()
    }

    /// Checked for every hold in SpeechGap.range at 8, 16, 22.05, 44.1, 48, 88.2, 96 and 192 kHz.
    @Test("holdFrames(at:) equals floor(holdMs x rate / 1000) for every selectable hold at common rates (I29)")
    func holdFramesIsExact() {
        Self.withHold {
            var bad: [String] = []
            for rate in [8_000, 16_000, 22_050, 44_100, 48_000, 88_200, 96_000, 192_000] {
                for hold in SpeechGap.range {
                    SpeechGap.holdMs = hold
                    let got = SpeechGap.holdFrames(at: Double(rate))
                    let expected = hold * rate / 1000
                    if got != expected { bad.append("\(hold) ms @ \(rate) Hz: \(got) != \(expected)") }
                }
            }
            #expect(bad.isEmpty, "\(bad.count) mismatches, first: \(bad.prefix(3))")
        }
    }

    @Test("holdFrames(at:) is monotone in both the hold and the rate")
    func holdFramesMonotone() {
        Self.withHold {
            Property.check("SpeechGap.holdFrames monotone") { random, _ in
                let h1 = random.int(in: SpeechGap.range), h2 = random.int(in: SpeechGap.range)
                let r1 = random.double(in: 8_000...192_000), r2 = random.double(in: 8_000...192_000)
                SpeechGap.holdMs = min(h1, h2)
                let low = SpeechGap.holdFrames(at: min(r1, r2))
                SpeechGap.holdMs = max(h1, h2)
                let high = SpeechGap.holdFrames(at: max(r1, r2))
                try require(low <= high, "(\(min(h1, h2)) ms, \(min(r1, r2)) Hz) -> \(low) > (\(max(h1, h2)) ms, \(max(r1, r2)) Hz) -> \(high)")
            }
        }
    }

    @Test("the default hold is selectable, the range's lower bound is not below the detector's post-roll, and the default gate hold equals the default at 48 kHz (I28)")
    func defaultsAreConsistent() {
        #expect(SpeechGap.range.contains(SpeechGap.defaultHoldMs))
        #expect(SpeechGap.range.lowerBound >= SpeechActivityDetector.Configuration().postRollMs)
        Self.withHold {
            SpeechGap.holdMs = SpeechGap.defaultHoldMs
            #expect(SpeechGap.holdFrames(at: 48_000) == 36_000)
        }
    }
}
