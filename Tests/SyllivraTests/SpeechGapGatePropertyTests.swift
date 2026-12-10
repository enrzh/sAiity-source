import Foundation
import Testing

@testable import Syllivra

/// Properties for `SpeechGapGate` (B23, I30). A single-threaded model is a bare
/// `SpeechGapDetector`; the threaded tests check that no update is lost.
@Suite struct SpeechGapGatePropertyTests {
    private static let rate: Float = 48_000

    private enum Step {
        case buffer(rms: Float, frames: Int)
        case reset
    }

    /// Runs of speech-like and quiet buffers with occasional session resets.
    private static func randomSteps(_ random: inout SeededRandom, size: Int) -> [Step] {
        var steps: [Step] = []
        for _ in 0..<(size / 3 + 2) {
            switch random.int(in: 0...9) {
            case 0, 1: steps.append(.reset)
            default:
                let rms = random.element(of: [0, 0.0095, 0.035, 0.08, 0.3, Float.nan, .infinity])
                let frames = random.element(of: [480, 960, 4_800])
                for _ in 0..<random.int(in: 1...(size + 5)) { steps.append(.buffer(rms: rms, frames: frames)) }
            }
        }
        return steps
    }

    @Test("the gate agrees with a bare detector, and fireCount equals the gaps it reported (B23)")
    func agreesWithDetector() {
        var totalGaps = 0
        Property.check("SpeechGapGate model", maxSize: 90) { random, size in
            let hold = random.element(of: [1, 4_800, 19_200, 36_000])
            let gate = SpeechGapGate(holdFrames: hold)
            var model = SpeechGapDetector(holdFrames: hold)
            var gaps = 0
            for step in Self.randomSteps(&random, size: size) {
                switch step {
                case .buffer(let rms, let frames):
                    let reading = gate.consume(rms: rms, frames: frames, sampleRate: Self.rate)
                    let event = model.processEvent(rms: rms, frames: frames, sampleRate: Self.rate)
                    switch event {
                    case .gap(let r)?:
                        try require(reading.gap == r && reading.speechStarted == nil, "gap mismatch \(String(describing: reading.gap)) vs \(r)")
                        gaps += 1
                    case .speechStarted(let r)?:
                        try require(reading.speechStarted == r && reading.gap == nil, "speechStarted mismatch")
                    case nil:
                        try require(reading.gap == nil && reading.speechStarted == nil, "gate invented an event")
                    }
                    try require(reading.noiseFloor.bitPattern == model.noiseFloor.bitPattern, "noise floor differs")
                case .reset:
                    gate.reset(); model.reset(); gaps = 0
                }
                try require(gate.fireCount == gaps, "fireCount \(gate.fireCount) != gaps reported \(gaps)")
            }
            totalGaps += gaps
        }
        if Property.replaySeed == nil { #expect(totalGaps > 0, "generator never produced a gap") }
    }

    @Test("reset forgets banked quiet: after a reset, no gap until new speech starts (B23)")
    func resetForgetsBankedQuiet() {
        Property.check("SpeechGapGate reset", maxSize: 40) { random, size in
            let gate = SpeechGapGate(holdFrames: 36_000)
            func speak() {
                for i in 0..<20 { _ = gate.consume(rms: i.isMultiple(of: 2) ? 0.08 : 0.035, frames: 4_800, sampleRate: Self.rate) }
            }
            speak()
            // Bank part of a pause, then start a new session.
            for _ in 0..<random.int(in: 1...20) { _ = gate.consume(rms: 0.0095, frames: 960, sampleRate: Self.rate) }
            gate.reset()
            var sawStart = false
            for _ in 0..<(size + 5) {
                let r = gate.consume(rms: 0.0095, frames: 960, sampleRate: Self.rate)
                try require(r.gap == nil && r.speechStarted == nil, "quiet after reset produced \(r)")
            }
            // New speech arms again, so a later pause can fire.
            for i in 0..<20 {
                let r = gate.consume(rms: i.isMultiple(of: 2) ? 0.08 : 0.035, frames: 4_800, sampleRate: Self.rate)
                if r.speechStarted != nil { sawStart = true }
            }
            try require(sawStart, "speech after reset did not arm")
        }
    }

    @Test("reset zeroes the fire count and gives the next session a fresh detector (B23)")
    func resetIsFresh() {
        let gate = SpeechGapGate(holdFrames: 4_800)
        for _ in 0..<5 {
            for i in 0..<20 { _ = gate.consume(rms: i.isMultiple(of: 2) ? 0.08 : 0.035, frames: 4_800, sampleRate: Self.rate) }
            for _ in 0..<30 { _ = gate.consume(rms: 0.001, frames: 960, sampleRate: Self.rate) }
        }
        #expect(gate.fireCount > 0)
        gate.reset()
        #expect(gate.fireCount == 0)
        // The floor learned from the previous session (0.001) is forgotten.
        #expect(gate.consume(rms: 0.0095, frames: 960, sampleRate: Self.rate).noiseFloor == 0.0095)
    }

    @Test("NaN and infinite rms never poison the window floor or the fire count (I30)")
    func nonFiniteRms() {
        Property.check("SpeechGapGate non-finite", maxSize: 60) { random, size in
            let gate = SpeechGapGate()
            var windows = 0
            for _ in 0..<(size * 8) {
                let rms: Float = random.element(of: [.nan, .infinity, -.infinity, 0.0095, 0.035, 0.08])
                let r = gate.consume(rms: rms, frames: 48_000, sampleRate: Self.rate)
                if let d = r.diagnostics {
                    windows += 1
                    try require(!d.floor.isNaN && !d.threshold.isNaN && d.fires == gate.fireCount - (r.gap != nil ? 1 : 0),
                                "diagnostics poisoned: \(d)")
                }
                try require(!r.noiseFloor.isNaN, "noise floor NaN")
                if rms.isNaN { try require(r.gap == nil && r.speechStarted == nil, "NaN rms produced an event") }
            }
        }
    }

    @Test("a diagnostics reading appears exactly when 240_000 frames have accumulated, reporting the quietest rms in the window")
    func diagnosticsWindow() {
        Property.check("SpeechGapGate diagnostics", maxSize: 60) { random, size in
            let gate = SpeechGapGate()
            var frames = 0
            var floor = Float.greatestFiniteMagnitude
            var readings = 0
            for _ in 0..<(size * 6) {
                let rms: Float = random.element(of: [0.003, 0.02, 0.0095, 0.08, 0.4])
                let n = random.element(of: [1, 960, 48_000, 120_000, 240_000, 300_000])
                let r = gate.consume(rms: rms, frames: n, sampleRate: Self.rate)
                floor = min(floor, rms); frames += n
                if frames >= SpeechGapGate.diagnosticFrames {
                    readings += 1
                    try require(r.diagnostics?.floor == floor, "window floor \(String(describing: r.diagnostics?.floor)) != \(floor)")
                    floor = .greatestFiniteMagnitude; frames = 0
                } else {
                    try require(r.diagnostics == nil, "reading before the window filled (\(frames) frames)")
                }
            }
            _ = readings
        }
    }

    @Test("concurrent consume/fireCount reads never lose or double-count a gap: fireCount == gaps reported, and gaps really occur under contention (B23, threads)")
    func threadedConsumption() {
        let gate = SpeechGapGate(holdFrames: 4_800)
        let counter = NSLock()
        var gapsSeen = 0
        let workers = 4
        DispatchQueue.concurrentPerform(iterations: workers + 1) { worker in
            if worker == workers {
                // A reader polling the count while the others consume.
                for _ in 0..<200 { _ = gate.fireCount; usleep(20) }
                return
            }
            var local = 0
            // One unit is a loud buffer (arms the detector) and one quiet buffer longer than the 400 ms post-roll,
            // so any interleaving of the other threads' units still closes gaps.
            for _ in 0..<2_000 {
                _ = gate.consume(rms: 0.08, frames: 4_800, sampleRate: Self.rate)
                if gate.consume(rms: 0.0095, frames: 24_000, sampleRate: Self.rate).gap != nil { local += 1 }
            }
            counter.withLock { gapsSeen += local }
        }
        let concurrentGaps = gapsSeen
        #expect(concurrentGaps > 0, "no gap was produced under contention, so the comparison below would be vacuous")
        #expect(gate.fireCount == gapsSeen, "fireCount \(gate.fireCount) vs gaps reported \(gapsSeen)")
    }

    @Test("reset racing with consumption leaves a usable gate (B23, threads)")
    func threadedReset() {
        let gate = SpeechGapGate(holdFrames: 4_800)
        DispatchQueue.concurrentPerform(iterations: 4) { worker in
            for i in 0..<3_000 {
                if worker == 0, i.isMultiple(of: 7) { gate.reset() }
                else { _ = gate.consume(rms: i.isMultiple(of: 2) ? 0.08 : 0.01, frames: 960, sampleRate: Self.rate) }
                _ = gate.fireCount
            }
        }
        gate.reset()
        for i in 0..<20 { _ = gate.consume(rms: i.isMultiple(of: 2) ? 0.08 : 0.035, frames: 4_800, sampleRate: Self.rate) }
        var fired = false
        for _ in 0..<20 where gate.consume(rms: 0.0095, frames: 960, sampleRate: Self.rate).gap != nil { fired = true }
        #expect(fired, "gate stopped working after the race")
    }
}
