import AVFoundation
import Foundation
import Testing

@testable import Syllivra

/// Accounting and timing properties of `StreamingASRBackend` that sit next to
/// the lifecycle serialisation: audio the backend admits but never processes is
/// counted as dropped, finals are stamped in the order their text was committed,
/// and (opt-in) the cost of `feed` on the audio thread.
@Suite("StreamingASRBackend lifecycle accounting", .timeLimit(.minutes(3)))
struct StreamingASRBackendLifecycleTests {
    static let rate = 1_000.0

    final class PerformanceLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Double] = []
        func append(_ rtf: Double) { lock.withLock { storage.append(rtf) } }
        var values: [Double] { lock.withLock { storage } }
    }

    private static func backend(_ engine: PSEngine, metrics: PSMetricsLog,
                                performance: PerformanceLog) async throws -> StreamingASRBackend {
        let backend = StreamingASRBackend(name: "accounting", engine: engine,
                                          onPerformance: { rtf, _ in performance.append(rtf) },
                                          onMetrics: { metrics.append($0) })
        try await backend.prepare(locale: Locale(identifier: "en")) { _ in }
        return backend
    }

    private static func samples(_ count: Int, from first: Int = 0) -> [Float] {
        (first..<(first + count)).map { psSample(feeder: 0, sequence: $0) }
    }

    /// A never-started backend still admits audio (`AudioBacklogTests` rely on
    /// that). The first `start()` or `stop()` discards it; it must show up as
    /// dropped rather than vanish, and a session that processed nothing must not
    /// report a real-time factor (it would read as an infinitely fast engine).
    @Test("audio fed before the first start is counted as dropped, with no real-time factor")
    func audioBeforeStartIsCountedAsDropped() async throws {
        for (count, endsWithStart) in [(1, true), (700, true), (25_000, true), (700, false), (25_000, false)] {
            let engine = PSEngine(sampleRate: Self.rate)
            let metrics = PSMetricsLog()
            let performance = PerformanceLog()
            let backend = try await Self.backend(engine, metrics: metrics, performance: performance)
            backend.feed(psBuffer(Self.samples(count), rate: Self.rate))
            if endsWithStart {
                try await backend.start { _ in }
            } else {
                await backend.stop()
            }
            let session = try #require(metrics.values.last, "no metrics for \(count) samples")
            #expect(Int((session.droppedAudioSeconds * Self.rate).rounded()) == count,
                    "fed \(count) before start; dropped \(session.droppedAudioSeconds) s")
            #expect(session.processedAudioSamples == 0)
            #expect(performance.values.isEmpty, "a session without processed audio reported rtf \(performance.values)")
            #expect(engine.report.completed.isEmpty)
            await backend.release()
        }
    }

    /// A second `start()` on a running session cancels the pump and discards
    /// the queued backlog. That backlog is admitted audio; it is counted.
    @Test("restarting a running session counts its discarded backlog as dropped")
    func restartCountsDiscardedBacklog() async throws {
        let engine = PSEngine(sampleRate: Self.rate)
        let metrics = PSMetricsLog()
        let performance = PerformanceLog()
        let backend = try await Self.backend(engine, metrics: metrics, performance: performance)
        try await backend.start { _ in }
        engine.processGate.close()
        backend.feed(psBuffer(Self.samples(100), rate: Self.rate))
        #expect(await psEventually { engine.processGate.enteredCount == 1 })
        backend.feed(psBuffer(Self.samples(400, from: 100), rate: Self.rate))
        let restart = PSTracked { try? await backend.start { _ in } }
        try await Task.sleep(for: .milliseconds(5))
        engine.processGate.open()
        #expect(await restart.finishes(within: .seconds(3)))
        let session = try #require(metrics.values.last)
        let dropped = Int((session.droppedAudioSeconds * Self.rate).rounded())
        #expect(session.processedAudioSamples + dropped == 500,
                "processed \(session.processedAudioSamples) + dropped \(dropped) != 500 fed")
        #expect(session.processedAudioSamples == engine.report.completedSamples.count)
        await backend.release()
    }

    /// Finals reach `stampedFinal` from the engine's callback (pump thread) and
    /// from any number of `flushPending` callers. Text is committed under one
    /// lock; the cue time must be taken in that same order, or a later sentence
    /// can be stamped before an earlier one. Text order is recovered from the
    /// scripted engine's numbered words, not from delivery order.
    @Test("B18 finals committed concurrently are stamped in text order")
    func finalsAreStampedInTextOrder() async throws {
        await PSAsyncProperty.check("B18.textOrder", iterations: PSAsyncProperty.scaled(150), maxSize: 20) { random, size in
            let engine = PSEngine(sampleRate: Self.rate, seed: random.next(), maxYields: 3,
                                  sleepProbability: 0.2, punctuateProbability: random.double(in: 0.2...0.8))
            let backend = try await psMakeBackend(engine)
            let chunks = PSChunkLog()
            try await backend.start { chunks.append($0) }
            let plan = psFeedPlan(&random, feeder: 0, firstSequence: 0, count: size * 400, maxBuffer: 100)
            let jitterSeed = random.next()
            let feeding = PSThreads([{
                var jitter = SeededRandom(seed: jitterSeed)
                for samples in plan {
                    backend.feed(psBuffer(samples, rate: Self.rate))
                    psSpin(&jitter, maxMicroseconds: 200)
                }
            }])
            let running = PSBox(true)
            let flushers = (0..<random.int(in: 1...4)).map { _ in
                PSTracked {
                    // Sleep rather than yield between flushes: a yield loop
                    // keeps cooperative threads busy and slows unrelated
                    // suites running in parallel.
                    while running.value {
                        await backend.flushPending()
                        try? await Task.sleep(for: .microseconds(50))
                    }
                }
            }
            await feeding.wait()
            _ = await psEventually(within: .seconds(2)) { engine.completedCount >= 1 }
            running.set(false)
            for flusher in flushers { _ = await flusher.finishes(within: .seconds(5)) }
            await backend.stop()
            let finals = chunks.finals.map { chunk -> (start: Double, end: Double, words: [Int], text: String) in
                let words = chunk.text.split(separator: " ").compactMap { token -> Int? in
                    var token = Substring(token)
                    if token.hasSuffix(".") { token = token.dropLast() }
                    guard token.hasPrefix("w") else { return nil }
                    return Int(token.dropFirst())
                }
                return (chunk.start, chunk.end, words, chunk.text)
            }.filter { !$0.words.isEmpty }
            let sorted = finals.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
            for (a, b) in zip(sorted, sorted.dropFirst()) where a.start < b.start {
                try require(a.words.max()! < b.words.min()!,
                            "cue \(a.start)…\(a.end) '\(a.text)' is stamped before \(b.start)…\(b.end) '\(b.text)' but its text comes later")
            }
            try engine.report.checkSafety("text order")
        }
    }

    // MARK: - feed cost (opt-in)

    final class NoOpEngine: FluidStreamingEngine, @unchecked Sendable {
        let sampleRate: Double = 16_000
        func load(progress: @escaping @Sendable (String) -> Void) async throws {}
        func reset() async {}
        func setPartial(_ callback: @escaping @Sendable (String) -> Void) async {}
        func process(_ samples: [Float]) async throws {}
        func finishSession() async -> String? { nil }
        func teardown() async {}
    }

    /// One hour of 20 ms buffers (180 000 × 320 samples at 16 kHz), fed back to
    /// back from one thread. Median ns per `feed` over 7 runs after a warm-up,
    /// with no pump and with a running pump. Run with `SYLLIVRA_BENCH=1`.
    @Test("feed cost: 1 h of 20 ms buffers into a no-op engine",
          .enabled(if: ProcessInfo.processInfo.environment["SYLLIVRA_BENCH"] == "1"))
    func feedBenchmark() async throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                   channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320)!
        buffer.frameLength = 320
        buffer.floatChannelData![0].update(repeating: 0.05, count: 320)
        let feeds = 180_000

        func run(started: Bool) async throws -> Double {
            let backend = StreamingASRBackend(name: "bench", engine: NoOpEngine())
            try await backend.prepare(locale: Locale(identifier: "en")) { _ in }
            if started { try await backend.start { _ in } }
            let clock = ContinuousClock()
            let elapsed = clock.measure {
                for _ in 0..<feeds { backend.feed(buffer) }
            }
            await backend.release()
            let c = elapsed.components
            return (Double(c.seconds) * 1e9 + Double(c.attoseconds) / 1e9) / Double(feeds)
        }

        for started in [false, true] {
            _ = try await run(started: started)
            var samples: [Double] = []
            for _ in 0..<7 { samples.append(try await run(started: started)) }
            samples.sort()
            print(String(format: "feed benchmark (%@): median %.1f ns/feed, range %.1f–%.1f",
                         started ? "pump running" : "pump not started",
                         samples[3], samples[0], samples[6]))
        }
    }
}
