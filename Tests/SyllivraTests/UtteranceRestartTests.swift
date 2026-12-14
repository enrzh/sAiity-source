import AVFoundation
import Foundation
import Testing

@testable import Syllivra

/// A speaker turn starts a new utterance: see `StreamingASRBackend`.
@Suite struct UtteranceRestartTests {
    /// Writes one word per second of audio heard since its last reset; the
    /// word is the sample value, so the text says which audio it came from.
    final class SecondsEngine: FluidStreamingEngine, @unchecked Sendable {
        let sampleRate = 16_000.0
        let restartsMidSession: Bool
        private let lock = NSLock()
        private var heard: [Float] = []
        private var partial: (@Sendable (String) -> Void)?
        private(set) var resets = 0
        private(set) var heardAfterLastReset = 0
        init(restarts: Bool = true) { restartsMidSession = restarts }

        func load(progress: @escaping @Sendable (String) -> Void) async throws {}
        func reset() async { lock.withLock { heard = []; resets += 1; heardAfterLastReset = 0 } }
        func setPartial(_ callback: @escaping @Sendable (String) -> Void) async { lock.withLock { partial = callback } }
        func process(_ samples: [Float]) async throws {
            let (text, callback) = lock.withLock { () -> (String, (@Sendable (String) -> Void)?) in
                heard += samples
                heardAfterLastReset += samples.count
                var words: [String] = []
                for value in heard where words.last != "w\(Int(value))" { words.append("w\(Int(value))") }
                return (words.joined(separator: " "), partial)
            }
            callback?(text)
        }
        func finishSession() async -> String? { nil }
        func teardown() async {}
        var counts: (resets: Int, heard: Int) { lock.withLock { (resets, heardAfterLastReset) } }
    }

    final class Finals: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        func add(_ text: String) { lock.withLock { texts.append(text) } }
        var all: [String] { lock.withLock { texts } }
    }

    /// Feeds `seconds` of audio whose sample value is the second it is in.
    private func feed(_ backend: StreamingASRBackend, seconds: Int) async throws {
        let format = try #require(await backend.inputFormat)
        for second in 0..<seconds {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            buffer.frameLength = 16_000
            buffer.floatChannelData![0].update(repeating: Float(second), count: 16_000)
            backend.feed(buffer)
        }
        await backend.drain(toAudioSample: seconds * 16_000)
    }

    @Test("a turn resets the recognizer and it hears the audio since the boundary again")
    func turnRestartsAndHearsAgain() async throws {
        let engine = SecondsEngine()
        let backend = StreamingASRBackend(name: "Turn", engine: engine)
        let finals = Finals()
        try await backend.prepare { _ in }
        try await backend.start { if $0.isFinal { finals.add($0.text) } }
        let before = engine.counts.resets
        try await feed(backend, seconds: 4)

        await backend.startNewUtterance(atAudioSample: 2 * 16_000)

        #expect(engine.counts.resets == before + 1)
        #expect(engine.counts.heard == 2 * 16_000, "seconds 2 and 3, once more")
        // What the old state had written a second past the boundary is kept;
        // the rest is the new utterance's to say.
        #expect(finals.all == ["w0 w1 w2"])
        await backend.flushPending()
        #expect(finals.all == ["w0 w1 w2", "w3"], "w2 was heard twice and is said once")
        await backend.release()
    }

    @Test("a boundary the pump has not reached is a plain commit")
    func futureBoundaryCommitsEverything() async throws {
        let engine = SecondsEngine()
        let backend = StreamingASRBackend(name: "Future", engine: engine)
        let finals = Finals()
        try await backend.prepare { _ in }
        try await backend.start { if $0.isFinal { finals.add($0.text) } }
        try await feed(backend, seconds: 2)
        await backend.startNewUtterance(atAudioSample: 2 * 16_000)
        #expect(finals.all == ["w0 w1"])
        #expect(engine.counts.heard == 0, "nothing to hear again")
        await backend.release()
    }

    @Test("an engine that cannot restart commits as at a pause")
    func otherEnginesOnlyCommit() async throws {
        let engine = SecondsEngine(restarts: false)
        let backend = StreamingASRBackend(name: "Plain", engine: engine)
        let finals = Finals()
        try await backend.prepare { _ in }
        try await backend.start { if $0.isFinal { finals.add($0.text) } }
        let before = engine.counts.resets
        try await feed(backend, seconds: 3)
        await backend.startNewUtterance(atAudioSample: 16_000)
        #expect(engine.counts.resets == before)
        #expect(finals.all == ["w0 w1 w2"])
        await backend.release()
    }

    @Test("a turn after the session stopped returns")
    func stoppedSessionDoesNotHang() async throws {
        let backend = StreamingASRBackend(name: "Stopped", engine: SecondsEngine())
        try await backend.prepare { _ in }
        try await backend.start { _ in }
        try await feed(backend, seconds: 1)
        await backend.stop()
        await backend.startNewUtterance(atAudioSample: 8_000)
        await backend.release()
    }

    @Test("ending an utterance hands out only what was not committed")
    func endUtteranceKeepsTheRest() {
        var reconciler = CaptionTranscriptReconciler()
        #expect(reconciler.flush(cumulativeText: "Good morning.").finalText == "Good morning.")
        #expect(reconciler.committedText == "Good morning.")
        #expect(reconciler.endUtterance(keeping: "Good morning. Thanks for joining").finalText == "Thanks for joining")
        #expect(reconciler.committedText.isEmpty, "the next utterance starts from empty")
        // The next utterance's text is unrelated to the last one's.
        #expect(reconciler.update(cumulativeText: "おはよう").volatileText == "おはよう")
    }

    @Test("words the old utterance wrote from past the boundary are not said twice")
    func spillIsLeftOut() {
        let cut = StreamingASRBackend.withoutSpill
        #expect(cut("That sounds good. Do you need help", "I agree. That sounds good.") == "Do you need help")
        #expect(cut("sure, I will ask", "the design. Sure.") == "I will ask")
        #expect(cut("Let us start with", "we could find a time. Let") == "us start with")
        #expect(cut("The budget is a little tight", "on track? The budget is a") == "little tight")
        #expect(cut("The budget", "on track? The budget is a") == "", "still nothing but the repeat")
        #expect(cut("ありがとうございます。資料は", "助かります。ありがとうございます。") == "資料は")
        #expect(cut("いいですね、私たち", "予定です。いい") == "ですね、私たち")
        #expect(cut("Surely not", "the design. Sure.") == "Surely not")
        #expect(cut("Great, what about", "this week. Okay.") == "Great, what about")
        #expect(cut("Tuesday works", "") == "Tuesday works")
    }

    @Test("committed text is not taken back")
    func endUtteranceNeverRetracts() {
        var reconciler = CaptionTranscriptReconciler()
        _ = reconciler.flush(cumulativeText: "Good morning. Thanks.")
        #expect(reconciler.endUtterance(keeping: "Good morning.").finalText == nil)
        _ = reconciler.flush(cumulativeText: "One. Two")
        #expect(reconciler.endUtterance(keeping: nil).finalText == nil)
        #expect(reconciler.lastSeenText.isEmpty)
    }
}
