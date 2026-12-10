import AVFoundation
import Foundation
import Testing

@testable import Syllivra

/// The capture queue and session start/stop both write the speech-gap state:
/// `classify` runs fifty times a second on ScreenCaptureKit's callback queue
/// while `reset()` runs on the main actor. Two threads writing one state
/// machine must not lose a gap event or leave a half-reset detector.
///
/// These pin the synchronization, not the acoustics: the level fixtures and the
/// field cases live in `SpeechGapDetectorTests`.
@Suite("Speech gap synchronization")
struct SpeechGapSynchronizationTests {
    /// 20 ms buffers at 48 kHz, matching what SCStream delivers.
    private static let frames = 960
    private static let rate: Float = 48_000
    /// 750 ms — the shipped default.
    private static let holdFrames = 36_000

    /// Speech is never one level: a constant tone equals its own noise floor and
    /// would read as one long pause.
    private func speak(_ gate: SpeechGapGate, ms: Int) {
        var i = 0
        while i < ms / 100 {
            _ = gate.consume(rms: i.isMultiple(of: 2) ? 0.08 : 0.035,
                             frames: 5 * Self.frames, sampleRate: Self.rate)
            i += 1
        }
    }

    @discardableResult
    private func quiet(_ gate: SpeechGapGate, ms: Int) -> Range<Int>? {
        var fired: Range<Int>?
        for _ in 0..<(ms / 20) {
            if let gap = gate.consume(rms: 0.0095, frames: Self.frames,
                                      sampleRate: Self.rate).gap {
                fired = gap
            }
        }
        return fired
    }

    @Test("a pause that closed a sentence is reported with its sample range")
    func pauseFiresThroughTheGate() {
        let gate = SpeechGapGate(holdFrames: Self.holdFrames)
        speak(gate, ms: 2_000)
        let fired = quiet(gate, ms: 1_000)

        #expect(fired != nil, "a full stop in speech must close a sentence")
        #expect((fired?.lowerBound ?? 0) < (fired?.upperBound ?? 0))
        #expect(gate.fireCount == 1)
    }

    @Test("a new session starts from a clean gate")
    func resetClearsTheSession() {
        let gate = SpeechGapGate(holdFrames: Self.holdFrames)
        speak(gate, ms: 2_000)
        #expect(quiet(gate, ms: 1_000) != nil)
        #expect(gate.fireCount == 1)

        gate.reset()

        #expect(gate.fireCount == 0)
        // The floor learned from the last video must not decide this one: after
        // a reset the same bed is this material's floor, so nothing is armed and
        // nothing fires.
        #expect(quiet(gate, ms: 1_000) == nil)
    }

    @Test("the diagnostics window reports a floor, a threshold and a count")
    func diagnosticsWindowIsSampledNotAccumulated() {
        let gate = SpeechGapGate(holdFrames: Self.holdFrames)
        var readings: [SpeechGapGate.Diagnostics] = []
        for _ in 0..<20 {
            let reading = gate.consume(rms: 0.0095, frames: 12_000,
                                        sampleRate: Self.rate)
            if let sample = reading.diagnostics { readings.append(sample) }
        }

        // 20 buffers × 12 000 frames = 240 000 = exactly one five-second window,
        // so the last buffer is the one that completes it — and the window does
        // not carry over into the next one.
        #expect(readings.count == 1)
        #expect(readings.first?.floor == 0.0095)
        #expect((readings.first?.threshold ?? 0) >= SpeechGapDetector.absoluteThreshold)
        #expect(readings.first?.fires == 0)
    }

    /// The race itself: two threads, one detector, run until both are done.
    ///
    /// Without a lock this is a torn read of a struct of counters from two
    /// threads — a crash under a sanitizer, and in the field a session that
    /// sometimes never closes a sentence again.
    /// What is asserted is the contract that makes it safe: the run finishes, and
    /// a known-good pause still fires exactly once afterwards.
    @Test("session resets and capture buffers cannot race")
    func resetsAndCaptureBuffersDoNotRace() {
        let gate = SpeechGapGate(holdFrames: Self.holdFrames)

        let settings = DispatchQueue(label: "test.speech-gap.settings")
        let capture = DispatchQueue(label: "test.speech-gap.capture")
        let done = DispatchGroup()

        done.enter()
        settings.async {
            for _ in 0..<4_000 { gate.reset() }
            done.leave()
        }
        done.enter()
        capture.async {
            for step in 0..<40_000 {
                let level: Float = step.isMultiple(of: 3) ? 0.05 : 0.0095
                _ = gate.consume(rms: level, frames: Self.frames, sampleRate: Self.rate)
            }
            done.leave()
        }
        done.wait()

        // The gate is still a working detector, not a scrambled one.
        gate.reset()
        speak(gate, ms: 2_000)
        #expect(quiet(gate, ms: 1_000) != nil, "the gate stopped working after the race")
        #expect(gate.fireCount == 1)
    }
}

/// The same race, through the production class: `classify` on the capture queue
/// against a gate reset from another queue. ScreenCaptureKit cannot
/// be started from a unit test, so the buffers are built here and the capture
/// callback's real body is what runs.
@Suite("System audio capture gap handling")
struct SystemAudioCaptureGapTests {
    /// Speech in the alternating loud/soft pattern the detector needs. A
    /// constant level equals its own noise floor, so the onset threshold stays
    /// above it and nothing ever arms — the same trap the first fixture in
    /// `SpeechGapDetectorTests` walked into.
    private func speech(_ capture: SystemAudioCapture, ms: Int) {
        var i = 0
        while i < ms / 100 {
            capture.feed(level: i.isMultiple(of: 2) ? 0.08 : 0.035, buffers: 5)
            i += 1
        }
    }

    /// A full stop under the material's bed, long enough for the 750 ms hold.
    private func pause(_ capture: SystemAudioCapture) {
        capture.feed(level: 0.0095, buffers: 50)
    }

    @Test("a finished sentence closes a gap through the capture path")
    func capturePathFiresAGap() {

        let capture = SystemAudioCapture()
        let gaps = GapCounter<[Range<Int>]>([])
        capture.onSpeechGap = { range in gaps.withValue { $0.append(range) } }
        #expect(SpeechGap.holdFrames(at: SystemAudioCapture.streamSampleRate) == 36_000, "the fixed 750 ms hold at 48 kHz")

        speech(capture, ms: 2_000)
        pause(capture)

        #expect(gaps.value.count == 1, "no gap reached the caption pipeline")
        #expect(capture.gapFireCountForTests == 1)
    }

    /// Gate resets landing on a running session, repeatedly, from another queue
    /// than the buffers.
    @Test("a reset during capture never corrupts the running session")
    func resetsDuringCaptureAreSafe() {

        let capture = SystemAudioCapture()
        let gaps = GapCounter(0)
        capture.onSpeechGap = { _ in gaps.withValue { $0 += 1 } }

        let settings = DispatchQueue(label: "test.capture.settings")
        let buffers = DispatchQueue(label: "test.capture.buffers")
        let done = DispatchGroup()
        done.enter()
        settings.async {
            for _ in 0..<2_000 { capture.gapGate.reset() }
            done.leave()
        }
        done.enter()
        buffers.async {
            for step in 0..<20_000 {
                capture.classifyForTests(level: step.isMultiple(of: 4) ? 0.05 : 0.0095)
            }
            done.leave()
        }
        done.wait()

        // The session still works: a full stop after speech closes a sentence,
        // exactly once.
        capture.gapGate.reset()
        let before = gaps.value
        speech(capture, ms: 2_000)
        pause(capture)
        #expect(gaps.value == before + 1,
                "the capture path stopped reporting gaps after a concurrent reset")
    }
}

private extension SystemAudioCapture {
    /// `buffers` × 20 ms of a constant level, through the real `classify` body.
    func feed(level: Float, buffers: Int) {
        for _ in 0..<buffers {
            classifyForTests(level: level, frames: 960)
        }
    }
}

/// A value under a lock, for the counters an `onSpeechGap` closure keeps on
/// whatever queue the capture callback happens to be on.
final class GapCounter<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { storage = value }

    var value: Value { lock.withLock { storage } }

    @discardableResult
    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&storage) }
    }
}
