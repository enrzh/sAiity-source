import Foundation
import Testing

@testable import Syllivra

/// Properties for `ASRAdaptivePolicy.choose` and `chooseRuntimeTier` (B56, I57).
@Suite(.serialized) struct ASRAdaptivePolicyPropertyTests {
    private static let rtfValues: [Double?] = [nil, 0.3, 0.7, 0.9]

    private static func rtfMap(_ values: [Double?], tiers: [Int]) -> [Int: Double] {
        var map: [Int: Double] = [:]
        for (tier, value) in zip(tiers, values) { if let value { map[tier] = value } }
        return map
    }

    /// The properties every answer must satisfy, independent of the decision table.
    private static func verify(preferred: Int, available: [Int], installed: Set<Int>, rtf: [Int: Double],
                               preferFast: Bool, result: Int) throws {
        let tiers = Array(Set(available.filter { installed.contains($0) })).sorted()
        guard let fast = tiers.first, let balanced = tiers.last else {
            try require(result == preferred, "nothing installed: expected the preferred tier \(preferred), got \(result)")
            return
        }
        try require(tiers.contains(result), "result \(result) is not an installed available tier \(tiers) (preferred \(preferred))")
        if fast == balanced { try require(result == fast, "single tier \(fast) not chosen") ; return }
        if let r = rtf[fast], r.isFinite, r <= ASRAdaptivePolicy.fastRTFCeiling {
            try require(result == fast, "healthy fast tier (rtf \(r)) not chosen: \(result)")
        }
        if preferFast, rtf[fast] == nil { try require(result == fast, "unmeasured fast tier not preferred: \(result)") }
        if preferred == fast, let r = rtf[fast], r > ASRAdaptivePolicy.fastRTFCeiling {
            try require(result == balanced, "overloaded fast tier (rtf \(r)) kept: \(result)")
        }
        if preferred == balanced, let r = rtf[balanced], r <= ASRAdaptivePolicy.balancedRTFFloor,
           !(rtf[fast].map { $0.isFinite && $0 <= ASRAdaptivePolicy.fastRTFCeiling } ?? false), !(preferFast && rtf[fast] == nil) {
            try require(result == fast, "fast balanced tier (rtf \(r)) did not step down to fast: \(result)")
        }
    }

    /// Checked for all inputs over tiers {1,2,3,4}: every available subset (ascending), every installed subset,
    /// preferred in {0...5}, both preferFast values and measurements in {none, 0.3, 0.7, 0.9} for each tier.
    @Test("checked for all inputs over tiers 1...4 and measurements {none, 0.3, 0.7, 0.9}: result is an installed available tier and the decision rules hold (B56, I57)")
    func exhaustive() {
        var explored = 0
        var failure: String?
        let universe = [1, 2, 3, 4]
        outer: for availableMask in 0..<16 {
            let available = universe.filter { availableMask & (1 << ($0 - 1)) != 0 }
            for installedMask in 0..<16 {
                let installed = Set(universe.filter { installedMask & (1 << ($0 - 1)) != 0 })
                for preferred in 0...5 {
                    for preferFast in [false, true] {
                        for a in Self.rtfValues { for b in Self.rtfValues { for c in Self.rtfValues { for d in Self.rtfValues {
                            let rtf = Self.rtfMap([a, b, c, d], tiers: universe)
                            let result = ASRAdaptivePolicy.choose(preferred: preferred, available: available, installed: installed,
                                                                   measuredRTF: rtf, preferFastWhenUnmeasured: preferFast)
                            explored += 1
                            do { try Self.verify(preferred: preferred, available: available, installed: installed, rtf: rtf, preferFast: preferFast, result: result) }
                            catch { failure = "\(error) | available \(available) installed \(installed.sorted()) preferred \(preferred) preferFast \(preferFast) rtf \(rtf)"; break outer }
                        } } } }
                    }
                }
            }
        }
        #expect(failure == nil, "\(failure ?? "")")
        #expect(explored == 16 * 16 * 6 * 2 * 256, "explored \(explored)")
    }

    @Test("random inputs including NaN, infinite and negative RTF, duplicate and unsorted tier lists (B56, I57)")
    func randomInputs() {
        Property.check("ASRAdaptivePolicy random", maxSize: 12) { random, size in
            let tierPool = [1_120, 560, 2_240, 4_480, 0, -1, Int.max]
            let available = random.array(count: 0...5) { $0.element(of: tierPool) }
            let installed = Set(random.array(count: 0...5) { $0.element(of: tierPool) })
            let preferred = random.element(of: tierPool + [7, Int.min])
            var rtf: [Int: Double] = [:]
            for tier in tierPool where random.bool(0.6) {
                rtf[tier] = random.element(of: [-1, 0, 0.3, 0.55, 0.5500001, 0.85, 0.8500001, 1.2, .nan, .infinity, -.infinity])
            }
            let preferFast = random.bool()
            let result = ASRAdaptivePolicy.choose(preferred: preferred, available: available, installed: installed,
                                                   measuredRTF: rtf, preferFastWhenUnmeasured: preferFast)
            try Self.verify(preferred: preferred, available: available, installed: installed, rtf: rtf, preferFast: preferFast, result: result)
            // Order of `available` does not matter.
            let shuffled = ASRAdaptivePolicy.choose(preferred: preferred, available: available.reversed(), installed: installed,
                                                     measuredRTF: rtf, preferFastWhenUnmeasured: preferFast)
            try require(shuffled == result, "available order changed the answer: \(result) vs \(shuffled)")
        }
    }

    /// Checked for all inputs over tiers {1,2,3} with measurements non-decreasing in tier (a faster tier never measures slower).
    @Test("with RTF non-decreasing from the fast tier to the balanced tier, the next session keeps the choice: choose(choose(p)) == choose(p) (hysteresis, B56)")
    func noFlappingUnderMonotoneMeasurements() {
        var failure: String?
        let values: [Double?] = [nil, 0.3, 0.55, 0.7, 0.85, 0.9, 1.5]
        let tiers = [1, 2, 3]
        outer: for preferred in tiers {
            for preferFast in [false, true] {
                for a in values { for b in values { for c in values {
                    let measured = [a, b, c]
                    // Non-decreasing among measured tiers.
                    let present = measured.compactMap { $0 }
                    guard zip(present, present.dropFirst()).allSatisfy({ $0 <= $1 }) else { continue }
                    let rtf = Self.rtfMap(measured, tiers: tiers)
                    let first = ASRAdaptivePolicy.choose(preferred: preferred, available: tiers, installed: Set(tiers), measuredRTF: rtf, preferFastWhenUnmeasured: preferFast)
                    let second = ASRAdaptivePolicy.choose(preferred: first, available: tiers, installed: Set(tiers), measuredRTF: rtf, preferFastWhenUnmeasured: preferFast)
                    if first != second { failure = "preferred \(preferred) preferFast \(preferFast) rtf \(rtf): \(first) then \(second)"; break outer }
                } } }
            }
        }
        #expect(failure == nil, "\(failure ?? "")")
    }

    @Test("a preferred tier outside `available` is never returned when an installed available tier exists (I57 regression)")
    func preferredOutsideAvailable() {
        #expect(ASRAdaptivePolicy.choose(preferred: 5, available: [1, 2], installed: [1, 2, 5], measuredRTF: [:]) == 2)
        #expect(ASRAdaptivePolicy.choose(preferred: 5, available: [1, 2], installed: [5], measuredRTF: [:]) == 5, "nothing available is installed: fall back to the preference")
    }

    @Test("chooseRuntimeTier tolerates duplicate tiers in `available` (I57 regression)")
    func duplicateAvailable() {
        let defaults = UserDefaults.standard
        let key = "captionsASRRTF.1"
        let saved = defaults.object(forKey: key)
        defer { if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) } }
        defaults.set(0.5, forKey: key)
        #expect(ASRAdaptivePolicy.chooseRuntimeTier(preferred: 1, available: [1, 1, 2], installed: [1, 2], scope: .captions) == 1)
    }
}
