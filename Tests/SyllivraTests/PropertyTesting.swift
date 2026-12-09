import Foundation
import Testing

/// SplitMix64. Deterministic, so a failing property names a seed that
/// reproduces it exactly.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func bool(_ probability: Double = 0.5) -> Bool {
        Double.random(in: 0..<1, using: &self) < probability
    }
    mutating func double(in range: ClosedRange<Double>) -> Double {
        Double.random(in: range, using: &self)
    }
    mutating func float(in range: ClosedRange<Float>) -> Float {
        Float.random(in: range, using: &self)
    }
    mutating func element<C: Collection>(of collection: C) -> C.Element {
        collection.randomElement(using: &self)!
    }
    mutating func array<T>(count: ClosedRange<Int>, _ make: (inout SeededRandom) -> T) -> [T] {
        (0..<int(in: count)).map { _ in make(&self) }
    }
    /// A string drawn character by character from `alphabet`.
    mutating func string(from alphabet: [Character], length: ClosedRange<Int>) -> String {
        String((0..<int(in: length)).map { _ in element(of: alphabet) })
    }
    /// Words joined by single spaces.
    mutating func words(from vocabulary: [String], count: ClosedRange<Int>) -> String {
        (0..<int(in: count)).map { _ in element(of: vocabulary) }.joined(separator: " ")
    }
}

struct PropertyFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Throws a `PropertyFailure` when `condition` is false. Use inside `Property.check`.
func require(_ condition: @autoclosure () throws -> Bool,
             _ message: @autoclosure () -> String) throws {
    if try !condition() { throw PropertyFailure(message()) }
}

enum Property {
    /// Cases per property. `SYLLIVRA_PROPERTY_ITERATIONS` raises it for a soak run.
    static var iterations: Int {
        ProcessInfo.processInfo.environment["SYLLIVRA_PROPERTY_ITERATIONS"].flatMap(Int.init) ?? 300
    }

    /// `SYLLIVRA_PROPERTY_SEED` (with `SYLLIVRA_PROPERTY_SIZE`) replays one reported case.
    static var replaySeed: UInt64? {
        ProcessInfo.processInfo.environment["SYLLIVRA_PROPERTY_SEED"].flatMap(UInt64.init)
    }

    /// Runs `body` on independently seeded generators. `size` grows from 1 to
    /// `maxSize` over the run, so the first failure reported is a small one.
    /// Stops at the first failing case and records its seed and size.
    static func check(_ name: String,
                      iterations: Int = Property.iterations,
                      maxSize: Int = 40,
                      sourceLocation: SourceLocation = #_sourceLocation,
                      _ body: (inout SeededRandom, _ size: Int) throws -> Void) {
        let nameSeed = name.utf8.reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
        for iteration in 0..<max(1, iterations) {
            let seed = replaySeed ?? (nameSeed &+ UInt64(iteration))
            let replaySize = ProcessInfo.processInfo.environment["SYLLIVRA_PROPERTY_SIZE"].flatMap(Int.init)
            let size = replaySeed != nil
                ? (replaySize ?? maxSize)
                : 1 + (iteration * max(1, maxSize - 1)) / max(1, iterations - 1)
            var random = SeededRandom(seed: seed)
            do {
                try body(&random, size)
            } catch {
                Issue.record("property '\(name)' failed (seed \(seed), size \(size), case \(iteration + 1)/\(iterations)): \(error)",
                             sourceLocation: sourceLocation)
                return
            }
            if replaySeed != nil { return }
        }
    }
}
