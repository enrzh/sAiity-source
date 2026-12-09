import AVFoundation
import Foundation
import Testing

@testable import Syllivra

// MARK: - Shared harness for the concurrency property tests (B15–B19, B26, B36, B37)

/// Async counterpart of `Property.check`: same name-derived seeds, size ramp and
/// `SYLLIVRA_PROPERTY_SEED` / `SYLLIVRA_PROPERTY_SIZE` replay. A seed replays the
/// generated schedule, not the operating system's thread interleaving.
enum PSAsyncProperty {
    /// Explicit per-test case count; `SYLLIVRA_PROPERTY_ITERATIONS` can only raise it.
    static func scaled(_ base: Int) -> Int {
        let soak = ProcessInfo.processInfo.environment["SYLLIVRA_PROPERTY_ITERATIONS"].flatMap(Int.init)
        return max(base, soak ?? 0)
    }

    static func check(_ name: String,
                      iterations: Int,
                      maxSize: Int = 40,
                      sourceLocation: SourceLocation = #_sourceLocation,
                      _ body: (inout SeededRandom, _ size: Int) async throws -> Void) async {
        let nameSeed = name.utf8.reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
        let env = ProcessInfo.processInfo.environment
        let replaySeed = env["SYLLIVRA_PROPERTY_SEED"].flatMap(UInt64.init)
        let replaySize = env["SYLLIVRA_PROPERTY_SIZE"].flatMap(Int.init)
        for iteration in 0..<max(1, iterations) {
            let seed = replaySeed ?? (nameSeed &+ UInt64(iteration))
            let size = replaySeed != nil
                ? (replaySize ?? maxSize)
                : 1 + (iteration * max(1, maxSize - 1)) / max(1, iterations - 1)
            var random = SeededRandom(seed: seed)
            do {
                try await body(&random, size)
            } catch {
                Issue.record("property '\(name)' failed (seed \(seed), size \(size), case \(iteration + 1)/\(iterations)): \(error)",
                             sourceLocation: sourceLocation)
                return
            }
            if replaySeed != nil { return }
        }
    }
}

extension PSAsyncProperty {
    /// Main-actor variant for `@MainActor` types.
    @MainActor
    static func checkOnMain(_ name: String,
                            iterations: Int,
                            maxSize: Int = 40,
                            sourceLocation: SourceLocation = #_sourceLocation,
                            _ body: @MainActor (inout SeededRandom, _ size: Int) async throws -> Void) async {
        let nameSeed = name.utf8.reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
        let env = ProcessInfo.processInfo.environment
        let replaySeed = env["SYLLIVRA_PROPERTY_SEED"].flatMap(UInt64.init)
        let replaySize = env["SYLLIVRA_PROPERTY_SIZE"].flatMap(Int.init)
        for iteration in 0..<max(1, iterations) {
            let seed = replaySeed ?? (nameSeed &+ UInt64(iteration))
            let size = replaySeed != nil
                ? (replaySize ?? maxSize)
                : 1 + (iteration * max(1, maxSize - 1)) / max(1, iterations - 1)
            var random = SeededRandom(seed: seed)
            do {
                try await body(&random, size)
            } catch {
                Issue.record("property '\(name)' failed (seed \(seed), size \(size), case \(iteration + 1)/\(iterations)): \(error)",
                             sourceLocation: sourceLocation)
                return
            }
            if replaySeed != nil { return }
        }
    }
}

final class PSBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { storage = value }
    var value: Value { lock.withLock { storage } }
    func set(_ value: Value) { lock.withLock { storage = value } }
    @discardableResult
    func mutate<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&storage) } }
}

/// A latch that can be closed and opened again. `wait()` is not cancellable,
/// like a native recogniser call.
final class PSGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var entered = 0
    init(open: Bool = true) { isOpen = open }
    var enteredCount: Int { lock.withLock { entered } }
    func close() { lock.withLock { isOpen = false } }
    func open() {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in resumed { waiter.resume() }
    }
    func wait() async {
        await withCheckedContinuation { continuation in
            let pass = lock.withLock { () -> Bool in
                entered += 1
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if pass { continuation.resume() }
        }
    }
}

/// Polls until `condition` holds or the deadline passes.
@discardableResult
func psEventually(within timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .microseconds(200))
    }
    return true
}

/// Main-actor polling for `@MainActor` tests, so the condition never reads
/// main-actor state from another thread.
@MainActor
@discardableResult
func psEventuallyOnMain(within timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .microseconds(200))
    }
    return true
}

/// Runs `operation` in an unstructured task and reports whether it finished in
/// time. A task group would itself hang on a child that never returns.
final class PSTracked: @unchecked Sendable {
    let done = PSBox(false)
    let task: Task<Void, Never>
    init(_ operation: @escaping @Sendable () async -> Void) {
        let done = self.done
        task = Task { await operation(); done.set(true) }
    }
    var finished: Bool { done.value }
    func finishes(within timeout: Duration) async -> Bool {
        await psEventually(within: timeout) { finished }
    }
}

/// Runs each job on its own GCD worker and resumes when all have returned.
func psRunThreads(_ jobs: [@Sendable () -> Void]) async {
    guard !jobs.isEmpty else { return }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let group = DispatchGroup()
        for job in jobs { DispatchQueue.global().async(group: group, execute: job) }
        group.notify(queue: .global()) { continuation.resume() }
    }
}

/// Starts jobs on GCD workers without waiting; `wait()` joins them.
final class PSThreads: @unchecked Sendable {
    private let group = DispatchGroup()
    init(_ jobs: [@Sendable () -> Void]) {
        for job in jobs { DispatchQueue.global().async(group: group, execute: job) }
    }
    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { continuation.resume() }
        }
    }
}

@inline(never)
func psBusySpin(_ iterations: Int) {
    var x = 0
    for i in 0..<iterations { x = x &+ i; if x == -1 { print(x) } }
}

func psSpin(_ random: inout SeededRandom, maxMicroseconds: Int) {
    let us = random.int(in: 0...maxMicroseconds)
    if us > 0 { usleep(UInt32(us)) }
}

/// Sample value `feeder << 20 | sequence`: exact in Float below 2^24, so order,
/// exactly-once delivery and which samples were dropped are all checkable.
func psSample(feeder: Int, sequence: Int) -> Float { Float((feeder << 20) | sequence) }
func psDecode(_ sample: Float) -> (feeder: Int, sequence: Int) {
    let raw = Int(sample)
    return (raw >> 20, raw & 0xFFFFF)
}

func psBuffer(_ samples: [Float], rate: Double) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                               channels: 1, interleaved: false)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, samples.count)))!
    buffer.frameLength = AVAudioFrameCount(samples.count)
    for (index, value) in samples.enumerated() { buffer.floatChannelData![0][index] = value }
    return buffer
}

final class PSChunkLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TranscriptChunk] = []
    func append(_ chunk: TranscriptChunk) { lock.withLock { storage.append(chunk) } }
    var values: [TranscriptChunk] { lock.withLock { storage } }
    var finals: [TranscriptChunk] { values.filter(\.isFinal) }
}

final class PSMetricsLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [StreamingASRMetrics] = []
    func append(_ metrics: StreamingASRMetrics) { lock.withLock { storage.append(metrics) } }
    var values: [StreamingASRMetrics] { lock.withLock { storage } }
    func removeAll() { lock.withLock { storage.removeAll() } }
}

struct PSEngineError: Error {}

/// Scripted `FluidStreamingEngine`. Everything it records is under one lock.
///
/// (a) counts concurrent `process` entries, (b) can suspend inside `process`
/// for seeded yields / short sleeps or on a gate, (c) records entered and
/// completed batches, (d) emits a growing cumulative transcript through the
/// partial callback, (e) can throw on a chosen call, (f) records lifecycle
/// calls that arrive while a `process` is suspended.
final class PSEngine: FluidStreamingEngine, @unchecked Sendable {
    let sampleRate: Double
    let processGate = PSGate()
    let setPartialGate = PSGate()
    private let lock = NSLock()
    private var random: SeededRandom
    private var maxYields: Int
    private var sleepProbability: Double
    private var punctuateProbability: Double
    private var throwOnCall: Int?

    private var inFlight = 0
    private var peak = 0
    private var calls = 0
    private var enteredBatches: [[Float]] = []
    private var completedBatches: [[Float]] = []
    private var partial: (@Sendable (String) -> Void)?
    private var words: [String] = []
    private var closed = false
    private var afterStop = 0
    private var finishOverlap = 0
    private var resetOverlap = 0
    private var teardownOverlap = 0
    private var finishCalls = 0
    private var resets = 0
    private var tasksByEpoch: [Int: Set<Int>] = [:]

    init(sampleRate: Double = 1_000, seed: UInt64 = 1, maxYields: Int = 0,
         sleepProbability: Double = 0, punctuateProbability: Double = 0.3,
         throwOnCall: Int? = nil) {
        self.sampleRate = sampleRate
        self.random = SeededRandom(seed: seed)
        self.maxYields = maxYields
        self.sleepProbability = sleepProbability
        self.punctuateProbability = punctuateProbability
        self.throwOnCall = throwOnCall
    }

    struct Report {
        var maxInFlight: Int
        var calls: Int
        var entered: [[Float]]
        var completed: [[Float]]
        var processAfterStop: Int
        var finishOverlap: Int
        var resetOverlap: Int
        var teardownOverlap: Int
        var finishCalls: Int
        var resets: Int
        var maxPumpsPerEpoch: Int
        var transcript: String
    }

    var report: Report {
        lock.withLock {
            Report(maxInFlight: peak, calls: calls, entered: enteredBatches, completed: completedBatches,
                   processAfterStop: afterStop, finishOverlap: finishOverlap, resetOverlap: resetOverlap,
                   teardownOverlap: teardownOverlap, finishCalls: finishCalls, resets: resets,
                   maxPumpsPerEpoch: tasksByEpoch.values.map(\.count).max() ?? 0,
                   transcript: words.joined(separator: " "))
        }
    }

    /// The test calls this right after `stop()`/`release()` returns, and
    /// `reopen()` before the next `start()`: a `process` entered in between is a
    /// violation of "no process after stop".
    var completedCount: Int { lock.withLock { completedBatches.count } }

    func markStopped() { lock.withLock { closed = true } }
    func reopen() { lock.withLock { closed = false } }
    func setThrow(onCall call: Int?) { lock.withLock { throwOnCall = call } }

    func load(progress: @escaping @Sendable (String) -> Void) async throws {}

    func reset() async {
        lock.withLock {
            if inFlight > 0 { resetOverlap += 1 }
            resets += 1
        }
    }

    func setPartial(_ callback: @escaping @Sendable (String) -> Void) async {
        await setPartialGate.wait()
        lock.withLock { partial = callback }
    }

    func process(_ samples: [Float]) async throws {
        let taskID = withUnsafeCurrentTask { $0?.hashValue } ?? 0
        let (yields, sleeps, fails) = lock.withLock { () -> (Int, Bool, Bool) in
            calls += 1
            inFlight += 1
            peak = max(peak, inFlight)
            if closed { afterStop += 1 }
            enteredBatches.append(samples)
            tasksByEpoch[resets, default: []].insert(taskID)
            let yields = maxYields > 0 ? random.int(in: 0...maxYields) : 0
            let sleeps = sleepProbability > 0 && random.bool(sleepProbability)
            return (yields, sleeps, throwOnCall == calls)
        }
        defer { lock.withLock { inFlight -= 1 } }
        for _ in 0..<yields { await Task.yield() }
        if sleeps { usleep(UInt32(lock.withLock { random.int(in: 50...400) })) }
        await processGate.wait()
        if fails { throw PSEngineError() }
        let (callback, text) = lock.withLock { () -> ((@Sendable (String) -> Void)?, String) in
            completedBatches.append(samples)
            let punctuate = random.bool(punctuateProbability)
            words.append("w\(words.count)" + (punctuate ? "." : ""))
            return (partial, words.joined(separator: " "))
        }
        callback?(text)
    }

    func finishSession() async -> String? {
        lock.withLock {
            if inFlight > 0 { finishOverlap += 1 }
            finishCalls += 1
            return words.isEmpty ? nil : words.joined(separator: " ") + " tail"
        }
    }

    func teardown() async {
        lock.withLock { if inFlight > 0 { teardownOverlap += 1 } }
    }
}

extension PSEngine.Report {
    var completedSamples: [Float] { completed.flatMap { $0 } }
    var enteredSamples: [Float] { entered.flatMap { $0 } }

    func checkSafety(_ label: String) throws {
        try require(maxInFlight <= 1, "\(label): \(maxInFlight) concurrent process() calls")
        try require(processAfterStop == 0, "\(label): \(processAfterStop) process() began after stop() returned")
        try require(finishOverlap == 0, "\(label): finishSession overlapped a process() \(finishOverlap)×")
        try require(resetOverlap == 0, "\(label): reset overlapped a process() \(resetOverlap)×")
        try require(teardownOverlap == 0, "\(label): teardown overlapped a process() \(teardownOverlap)×")
        try require(maxPumpsPerEpoch <= 1, "\(label): \(maxPumpsPerEpoch) distinct pump tasks called process() in one engine epoch")
    }
}

/// Feeds `count` samples for `feeder` from `firstSequence`, in random buffer sizes.
func psFeedPlan(_ random: inout SeededRandom, feeder: Int, firstSequence: Int,
                count: Int, maxBuffer: Int) -> [[Float]] {
    var buffers: [[Float]] = []
    var next = firstSequence
    let end = firstSequence + count
    while next < end {
        let size = min(end - next, random.int(in: 1...maxBuffer))
        buffers.append((next..<(next + size)).map { psSample(feeder: feeder, sequence: $0) })
        next += size
    }
    return buffers
}

/// Per-feeder order and exactly-once: each feeder's samples appear in strictly
/// increasing sequence order and nothing appears twice.
func psCheckOrderAndUniqueness(_ samples: [Float], _ label: String) throws {
    var last: [Int: Int] = [:]
    for sample in samples {
        let (feeder, sequence) = psDecode(sample)
        if let previous = last[feeder] {
            try require(sequence > previous,
                        "\(label): feeder \(feeder) sample \(sequence) processed after \(previous) (reordered or duplicated)")
        }
        last[feeder] = sequence
    }
}

func psMakeBackend(_ engine: PSEngine, metrics: PSMetricsLog? = nil) async throws -> StreamingASRBackend {
    let backend = StreamingASRBackend(name: "prop", engine: engine,
                                      onMetrics: metrics.map { log in { log.append($0) } })
    try await backend.prepare(locale: Locale(identifier: "en")) { _ in }
    return backend
}

// MARK: - StreamingASRBackend properties

@Suite("StreamingASRBackend properties", .timeLimit(.minutes(3)))
struct StreamingASRBackendPropertyTests {
    static let rate = 1_000.0
    static let cap = 10_000  // maxPendingSeconds × rate

    // MARK: B16

    enum Op: CustomStringConvertible {
        case start, stop, release, flush, drain(Int), feed(feeders: Int, samples: Int), pause(Int)
        var description: String {
            switch self {
            case .start: "start"
            case .stop: "stop"
            case .release: "release"
            case .flush: "flush"
            case .drain(let t): "drain(\(t))"
            case .feed(let f, let s): "feed(\(f)x\(s))"
            case .pause(let us): "pause(\(us)us)"
            }
        }
    }

    /// Random schedules that respect the documented contract: `start`/`stop`/
    /// `release` are issued one at a time by one controller; `feed` (several
    /// threads), `flushPending` and `drain` run concurrently with everything.
    @Test("B16 one process in flight, none after stop, finishSession never overlaps, one pump per epoch")
    func singleFlightUnderContract() async throws {
        await PSAsyncProperty.check("B16.contract", iterations: PSAsyncProperty.scaled(300), maxSize: 14) { random, size in
            let engine = PSEngine(sampleRate: Self.rate, seed: random.next(), maxYields: 4,
                                  sleepProbability: 0.2)
            let backend = try await psMakeBackend(engine)
            var ops: [Op] = [.start]
            for _ in 0..<size {
                switch random.int(in: 0...9) {
                case 0: ops.append(.start)
                case 1: ops.append(.stop)
                case 2: ops.append(.flush)
                case 3: ops.append(.drain(random.int(in: 0...3_000)))
                case 4: ops.append(.pause(random.int(in: 0...800)))
                default: ops.append(.feed(feeders: random.int(in: 1...3), samples: random.int(in: 1...1_500)))
                }
            }
            ops.append(random.bool(0.5) ? .release : .stop)
            var background: [PSTracked] = []
            var threads: [PSThreads] = []
            var drains: [PSTracked] = []
            var sequence = Array(repeating: 0, count: 4)
            var started = false
            for op in ops {
                switch op {
                case .start:
                    engine.reopen()
                    try await backend.start { _ in }
                    started = true
                case .stop:
                    await backend.stop()
                    engine.markStopped()
                    started = false
                case .release:
                    await backend.release()
                    engine.markStopped()
                case .flush:
                    background.append(PSTracked { await backend.flushPending() })
                case .drain(let target):
                    drains.append(PSTracked { await backend.drain(toAudioSample: target) })
                case .feed(let feeders, let samples):
                    var jobs: [@Sendable () -> Void] = []
                    for feeder in 0..<feeders {
                        let plan = psFeedPlan(&random, feeder: feeder, firstSequence: sequence[feeder],
                                              count: samples, maxBuffer: 200)
                        sequence[feeder] += samples
                        let jitterSeed = random.next()
                        jobs.append {
                            var jitter = SeededRandom(seed: jitterSeed)
                            for samples in plan {
                                backend.feed(psBuffer(samples, rate: Self.rate))
                                psSpin(&jitter, maxMicroseconds: 50)
                            }
                        }
                    }
                    threads.append(PSThreads(jobs))
                case .pause(let us):
                    try await Task.sleep(for: .microseconds(us))
                }
            }
            _ = started
            for thread in threads { await thread.wait() }
            for task in background {
                let ok1 = await task.finishes(within: .seconds(3))
                try require(ok1, "flushPending hung; ops \(ops)")
            }
            for task in drains {
                // The schedule ends in stop/release, so every drain must return.
                let ok2 = await task.finishes(within: .seconds(3))
                try require(ok2, "drain did not return after the terminal stop; ops \(ops)")
            }
            try engine.report.checkSafety("ops \(ops)")
        }
    }

    /// `flushPending` is not covered by the start/stop contract, so it may run
    /// while a session starts or stops. Run under TSan, this is the schedule
    /// that exposes unsynchronised session state (`emit`).
    @Test("B16 flushPending concurrent with start/stop cycles is race-free and safe")
    func flushDuringStartStop() async throws {
        await PSAsyncProperty.check("B16.flushDuringLifecycle", iterations: PSAsyncProperty.scaled(20), maxSize: 10) { random, size in
            let engine = PSEngine(sampleRate: Self.rate, seed: random.next(), maxYields: 2, punctuateProbability: 0)
            let backend = try await psMakeBackend(engine)
            let running = PSBox(true)
            let flushers = (0..<random.int(in: 1...3)).map { _ in
                PSTracked {
                    while running.value {
                        await backend.flushPending()
                        await Task.yield()
                    }
                }
            }
            for cycle in 0..<(5 + size * 2) {
                engine.reopen()
                try await backend.start { _ in }
                backend.feed(psBuffer((0..<random.int(in: 1...300)).map { psSample(feeder: 0, sequence: cycle * 1_000 + $0) }, rate: Self.rate))
                if random.bool() { await Task.yield() }
                await backend.stop()
                engine.markStopped()
            }
            running.set(false)
            for flusher in flushers {
                let done = await flusher.finishes(within: .seconds(3))
                try require(done, "flushPending hung")
            }
            try engine.report.checkSafety("flush during lifecycle")
        }
    }

    /// No caller contract: `start`/`stop`/`release` are issued concurrently from
    /// many tasks, racing `feed` (several threads), `flushPending` and `drain`.
    /// The type serialises its own lifecycle, so the single-flight invariants
    /// hold anyway and every call returns. Before that serialisation these
    /// schedules hung `stop()` forever, overlapped two `process()` calls and ran
    /// `finishSession`/`reset` during a `process`.
    ///
    /// Conservation: which racing feeds were admitted (a session was open) is
    /// not observable from outside, so over the racing phase the check is
    /// processed + counted-dropped ≤ fed, exactly once, per-feeder order, and the
    /// metrics agree with the engine. A final session started from quiescence
    /// is then held to exact conservation, with the same concurrent callers.
    @Test("B16 concurrent start/stop/release from many callers: one process, none after the last stop, every call returns")
    func lifecycleIsSerialised() async throws {
        await PSAsyncProperty.check("B16.serialised", iterations: PSAsyncProperty.scaled(120), maxSize: 10) { random, size in
            let engine = PSEngine(sampleRate: Self.rate, seed: random.next(), maxYields: 6, sleepProbability: 0.3)
            let metrics = PSMetricsLog()
            let backend = try await psMakeBackend(engine, metrics: metrics)
            if random.bool(0.7) { try await backend.start { _ in } }
            metrics.removeAll()

            var fed = 0
            var jobs: [@Sendable () -> Void] = []
            for feeder in 0..<random.int(in: 1...3) {
                let count = random.int(in: 0...(size * 600))
                fed += count
                let plan = psFeedPlan(&random, feeder: feeder, firstSequence: 0, count: count, maxBuffer: 120)
                let jitterSeed = random.next()
                jobs.append {
                    var jitter = SeededRandom(seed: jitterSeed)
                    for samples in plan {
                        backend.feed(psBuffer(samples, rate: Self.rate))
                        psSpin(&jitter, maxMicroseconds: 120)
                    }
                }
            }
            let feeding = PSThreads(jobs)

            var calls: [(op: String, task: PSTracked)] = []
            for _ in 0..<(2 + size) {
                let delay = random.int(in: 0...1_500)
                let op: String
                let body: @Sendable () async -> Void
                switch random.int(in: 0...9) {
                case 0...2: op = "start"; body = { try? await backend.start { _ in } }
                case 3...4: op = "stop"; body = { await backend.stop() }
                case 5: op = "release"; body = { await backend.release() }
                case 6...7: op = "flush"; body = { await backend.flushPending() }
                default:
                    let target = random.int(in: 0...max(1, fed))
                    op = "drain(\(target))"; body = { await backend.drain(toAudioSample: target) }
                }
                calls.append((op, PSTracked {
                    if delay > 0 { try? await Task.sleep(for: .microseconds(delay)) }
                    await body()
                }))
            }
            let schedule = calls.map(\.op)
            await feeding.wait()
            for call in calls where !call.op.hasPrefix("drain") {
                let returned = await call.task.finishes(within: .seconds(5))
                try require(returned, "\(call.op) never returned; schedule \(schedule)")
            }

            // The last stop: issued after every racing lifecycle call returned.
            let finalStop = PSTracked { await backend.stop() }
            let stopped = await finalStop.finishes(within: .seconds(5))
            try require(stopped, "final stop() never returned; schedule \(schedule)")
            engine.markStopped()
            for call in calls where call.op.hasPrefix("drain") {
                let returned = await call.task.finishes(within: .seconds(5))
                try require(returned, "\(call.op) never returned after the final stop; schedule \(schedule)")
            }
            backend.feed(psBuffer([psSample(feeder: 3, sequence: 0)], rate: Self.rate))
            try await Task.sleep(for: .milliseconds(2))
            let report = engine.report
            try report.checkSafety("schedule \(schedule)")
            try require(report.entered.count == report.completed.count,
                        "a process() entered but never completed; schedule \(schedule)")
            let processed = report.completedSamples
            try psCheckOrderAndUniqueness(processed, "schedule \(schedule)")
            let sessions = metrics.values
            let metricProcessed = sessions.reduce(0) { $0 + $1.processedAudioSamples }
            let metricDropped = sessions.reduce(0) { $0 + Int(($1.droppedAudioSeconds * Self.rate).rounded()) }
            try require(metricProcessed == processed.count,
                        "metrics processed \(metricProcessed) != engine \(processed.count); schedule \(schedule)")
            try require(processed.count + metricDropped <= fed,
                        "processed \(processed.count) + dropped \(metricDropped) > fed \(fed): counted twice; schedule \(schedule)")

            // One more session from quiescence, still racing flush and drain:
            // every admitted sample is processed or counted as dropped.
            engine.reopen()
            metrics.removeAll()
            let before = engine.report.completedSamples.count
            try await backend.start { _ in }
            let count = random.int(in: 1...(size * 500))
            let plan = psFeedPlan(&random, feeder: 2, firstSequence: 1 << 19, count: count, maxBuffer: 200)
            let side = [PSTracked { await backend.flushPending() },
                        PSTracked { await backend.drain(toAudioSample: count / 2) }]
            await psRunThreads([{ for samples in plan { backend.feed(psBuffer(samples, rate: Self.rate)) } }])
            await backend.stop()
            for task in side {
                let returned = await task.finishes(within: .seconds(5))
                try require(returned, "flush/drain in the final session never returned")
            }
            let final = metrics.values.last
            let finalProcessed = engine.report.completedSamples.count - before
            let finalDropped = Int(((final?.droppedAudioSeconds ?? 0) * Self.rate).rounded())
            try require(finalProcessed + finalDropped == count,
                        "final session: processed \(finalProcessed) + dropped \(finalDropped) != fed \(count)")
            try engine.report.checkSafety("final session")
        }
    }

    // MARK: B15

    @Test("B15 processingBatchSeconds is monotone and takes only 0.16/0.32/0.64")
    func batchSecondsShape() {
        Property.check("B15.batchSeconds", iterations: 2_000) { random, _ in
            func draw() -> Double {
                switch random.int(in: 0...9) {
                case 0: return random.element(of: [0, 0.75, 2.5, -0.0, .infinity, -.infinity, .nan,
                                                   0.75.nextDown, 2.5.nextDown, .leastNonzeroMagnitude])
                case 1: return random.double(in: -1e9...1e9)
                default: return random.double(in: -1...4)
                }
            }
            let a = draw(), b = draw()
            let fa = StreamingASRBackend.processingBatchSeconds(forPendingSeconds: a)
            let fb = StreamingASRBackend.processingBatchSeconds(forPendingSeconds: b)
            try require([0.16, 0.32, 0.64].contains(fa), "f(\(a)) = \(fa)")
            if a.isNaN || b.isNaN { return }
            if a <= b { try require(fa <= fb, "not monotone: f(\(a))=\(fa) > f(\(b))=\(fb)") }
        }
    }

    /// Every sample fed while accepting (after `start` returned, before `stop`)
    /// is processed exactly once in per-feeder order or counted as dropped;
    /// `stop()` drains the tail; pending never exceeds the cap.
    @Test("B15 sample conservation: processed + dropped == fed, order, exactly once, cap")
    func sampleConservation() async throws {
        await PSAsyncProperty.check("B15.conservation", iterations: PSAsyncProperty.scaled(200), maxSize: 30) { random, size in
            let slow = random.bool(0.4)
            let engine = PSEngine(sampleRate: Self.rate, seed: random.next(),
                                  maxYields: slow ? 30 : 3, sleepProbability: slow ? 0.8 : 0.1)
            let metrics = PSMetricsLog()
            let backend = try await psMakeBackend(engine, metrics: metrics)
            try await backend.start { _ in }
            metrics.removeAll()
            let feeders = random.int(in: 1...3)
            var fed = 0
            var jobs: [@Sendable () -> Void] = []
            let overCap = PSBox(0)
            for feeder in 0..<feeders {
                let count = random.int(in: 0...(size * (slow ? 1_500 : 300)))
                fed += count
                let plan = psFeedPlan(&random, feeder: feeder, firstSequence: 0, count: count, maxBuffer: 400)
                let jitterSeed = random.next()
                jobs.append {
                            var jitter = SeededRandom(seed: jitterSeed)
                    for samples in plan {
                        backend.feed(psBuffer(samples, rate: Self.rate))
                        if backend.pendingSampleCountForTests > Self.cap { overCap.mutate { $0 += 1 } }
                        psSpin(&jitter, maxMicroseconds: slow ? 5 : 100)
                    }
                }
            }
            let concurrent = (0..<random.int(in: 0...3)).map { _ in
                PSTracked { await backend.flushPending() }
            }
            await psRunThreads(jobs)
            if random.bool(0.5) { try await Task.sleep(for: .microseconds(random.int(in: 0...2_000))) }
            await backend.stop()
            engine.markStopped()
            for task in concurrent { _ = await task.finishes(within: .seconds(3)) }
            let report = engine.report
            try report.checkSafety("conservation")
            try require(overCap.value == 0, "pending exceeded the cap \(overCap.value)×")
            try require(backend.pendingSampleCountForTests == 0, "pending not empty after stop")
            let processed = report.completedSamples
            try psCheckOrderAndUniqueness(processed, "conservation")
            try require(report.entered.count == report.completed.count, "a batch entered but never completed")
            let session = metrics.values.last
            let dropped = Int(((session?.droppedAudioSeconds ?? 0) * Self.rate).rounded())
            try require((session?.processedAudioSamples ?? 0) == processed.count,
                        "metrics processed \(session?.processedAudioSamples ?? 0) != engine \(processed.count)")
            try require(processed.count + dropped == fed,
                        "processed \(processed.count) + dropped \(dropped) != fed \(fed) (lost \(fed - processed.count - dropped)); feeders \(feeders) slow \(slow)")
            for batch in report.entered {
                try require(!batch.isEmpty && batch.count <= Int(Self.rate * 0.64), "batch of \(batch.count) samples")
            }
        }
    }

    /// The engine is held inside its first `process`; everything fed meanwhile
    /// overflows. What reaches the engine afterwards must be exactly the newest
    /// `cap` samples, in order.
    @Test("B15 when the engine falls behind, the retained audio is the newest")
    func retainsNewestAudio() async throws {
        await PSAsyncProperty.check("B15.newest", iterations: PSAsyncProperty.scaled(100), maxSize: 20) { random, size in
            let engine = PSEngine(sampleRate: Self.rate, seed: random.next())
            let backend = try await psMakeBackend(engine)
            try await backend.start { _ in }
            engine.processGate.close()
            let first = (0..<random.int(in: 1...300)).map { psSample(feeder: 0, sequence: $0) }
            backend.feed(psBuffer(first, rate: Self.rate))
            let ok3 = await psEventually { engine.processGate.enteredCount == 1 }
            try require(ok3, "pump never entered process")
            let later = random.int(in: 0...(size * 2_000))
            let plan = psFeedPlan(&random, feeder: 0, firstSequence: first.count, count: later, maxBuffer: 900)
            for samples in plan {
                backend.feed(psBuffer(samples, rate: Self.rate))
                try require(backend.pendingSampleCountForTests <= Self.cap, "pending over cap")
            }
            engine.processGate.open()
            await backend.stop()
            let report = engine.report
            let firstBatch = report.completed.first!
            let queued = Array((first + plan.flatMap { $0 }).dropFirst(firstBatch.count))
            let expected = firstBatch + queued.suffix(Self.cap)
            try require(report.completedSamples == expected,
                        "processed \(report.completedSamples.count) samples, expected first batch \(firstBatch.count) + newest \(min(Self.cap, queued.count)) of \(queued.count)")
        }
    }

    @Test("B15 the last buffer fed right before stop() is processed (stress)")
    func tailBeforeStopIsProcessed() async throws {
        // Many cheap cycles: the pump goes idle, one more buffer arrives, then
        // stop() follows immediately.
        await PSAsyncProperty.check("B15.tail", iterations: PSAsyncProperty.scaled(20_000), maxSize: 10) { random, _ in
            let engine = PSEngine(sampleRate: Self.rate, seed: random.next())
            let backend = try await psMakeBackend(engine)
            try await backend.start { _ in }
            let tail = psBuffer([psSample(feeder: 0, sequence: 1)], rate: Self.rate)
            backend.feed(psBuffer([psSample(feeder: 0, sequence: 0)], rate: Self.rate))
            // Poll with yields (never parks a cooperative thread), then busy-wait
            // rather than usleep: the window is the pump's few post-batch
            // instructions, far below sleep granularity.
            let deadline = ContinuousClock.now + .seconds(5)
            while engine.completedCount < 1, ContinuousClock.now < deadline { await Task.yield() }
            try require(engine.completedCount == 1, "first buffer never processed")
            let spin = random.int(in: 0...4_000)
            psBusySpin(spin)
            backend.feed(tail)
            await backend.stop()
            let processed = engine.report.completedSamples
            try require(processed.count == 2,
                        "buffer fed before stop() was discarded without being processed or dropped (processed \(processed.count)/2, spin \(spin))")
        }
    }

    // MARK: B17

    enum DrainEnd: String, CaseIterable { case progress, stop, failure, restart, release }

    /// `drain(toAudioSample:)` returns for every target and every ordering of
    /// progress vs registration, ended by progress alone (target ≤ fed), stop,
    /// engine failure, a second start, or release.
    @Test("B17 drain(toAudioSample:) always returns")
    func drainAlwaysReturns() async throws {
        await PSAsyncProperty.check("B17.drain", iterations: PSAsyncProperty.scaled(300), maxSize: 20) { random, size in
            let end = random.element(of: DrainEnd.allCases)
            let engine = PSEngine(sampleRate: Self.rate, seed: random.next(), maxYields: 3, sleepProbability: 0.2)
            let backend = try await psMakeBackend(engine)
            try await backend.start { _ in }
            let holdEngine = random.bool(0.5)
            if holdEngine { engine.processGate.close() }
            if end == .failure { engine.setThrow(onCall: random.int(in: 1...3)) }
            var fed = 0
            var drains: [(target: Int, task: PSTracked, order: String)] = []
            let entered = PSBox(0)
            let total = random.int(in: 1...(size * 400))
            let plan = psFeedPlan(&random, feeder: 0, firstSequence: 0, count: total, maxBuffer: 300)
            for samples in plan {
                if random.bool(0.3) {
                    let target = random.int(in: 0...total)
                    let order = target <= fed ? "after" : "before"
                    drains.append((target, PSTracked { entered.mutate { $0 += 1 }; await backend.drain(toAudioSample: target) }, order))
                }
                backend.feed(psBuffer(samples, rate: Self.rate))
                fed += samples.count
            }
            let target = random.int(in: 0...total)
            drains.append((target, PSTracked { entered.mutate { $0 += 1 }; await backend.drain(toAudioSample: target) }, "end"))
            // A drain that only begins after a restart belongs to the new
            // session and may legitimately wait for its audio; make sure every
            // drain has entered (and registered, which does not suspend) first.
            let allEntered = await psEventually { entered.value == drains.count }
            try require(allEntered, "drain tasks never started")
            try await Task.sleep(for: .milliseconds(2))
            if holdEngine {
                try await Task.sleep(for: .microseconds(random.int(in: 0...1_000)))
                engine.processGate.open()
            }
            switch end {
            case .progress, .failure: break
            case .stop: await backend.stop()
            case .restart: try await backend.start { _ in }
            case .release: await backend.release()
            }
            for drain in drains {
                let returned = await drain.task.finishes(within: .seconds(3))
                try require(returned,
                            "drain(\(drain.target)) registered \(drain.order) never returned; fed \(fed), end \(end), held \(holdEngine)")
            }
            await backend.release()
            try engine.report.checkSafety("drain")
        }
    }

    /// Audio fed while `start()` is still between opening admission and creating
    /// its pump (the engine is parked in `setPartial`), then nothing more. A
    /// drain for that audio must return without needing another buffer.
    @Test("B17 drain returns for audio fed during start()")
    func drainForAudioFedDuringStart() async throws {
        await PSAsyncProperty.check("B17.duringStart", iterations: PSAsyncProperty.scaled(50), maxSize: 10) { random, size in
            let engine = PSEngine(sampleRate: Self.rate, seed: random.next())
            let backend = try await psMakeBackend(engine)
            try await backend.start { _ in }
            await backend.stop()
            engine.setPartialGate.close()
            let entered = engine.setPartialGate.enteredCount
            let starting = PSTracked { try? await backend.start { _ in } }
            let ok5 = await psEventually { engine.setPartialGate.enteredCount > entered }
            try require(ok5, "start never reached setPartial")
            let count = random.int(in: 1...(size * 100))
            backend.feed(psBuffer((0..<count).map { psSample(feeder: 0, sequence: $0) }, rate: Self.rate))
            engine.setPartialGate.open()
            let ok6 = await starting.finishes(within: .seconds(3))
            try require(ok6, "start hung")
            let drain = PSTracked { await backend.drain(toAudioSample: count) }
            let returned = await drain.finishes(within: .seconds(2))
            await backend.stop()
            try require(returned, "drain(\(count)) for audio fed during start() waited for a buffer that never came")
            try require(engine.report.completedSamples.count == count, "audio fed during start() was lost")
        }
    }

    // MARK: B18

    @Test("B18 finals from the engine callback and flushPending have ordered, non-overlapping cues")
    func finalsDoNotOverlap() async throws {
        await PSAsyncProperty.check("B18.cues", iterations: PSAsyncProperty.scaled(150), maxSize: 20) { random, size in
            let engine = PSEngine(sampleRate: Self.rate, seed: random.next(), maxYields: 3,
                                  sleepProbability: 0.3, punctuateProbability: random.double(in: 0...0.6))
            let backend = try await psMakeBackend(engine)
            let chunks = PSChunkLog()
            try await backend.start { chunks.append($0) }
            let plan = psFeedPlan(&random, feeder: 0, firstSequence: 0, count: size * 400, maxBuffer: 200)
            let jitterSeed = random.next()
            let feeding = PSThreads([{
                var jitter = SeededRandom(seed: jitterSeed)
                for samples in plan {
                    backend.feed(psBuffer(samples, rate: Self.rate))
                    psSpin(&jitter, maxMicroseconds: 300)
                }
            }])
            let flushers = (0..<random.int(in: 1...4)).map { index in
                PSTracked {
                    for _ in 0..<(5 + index * 3) {
                        await backend.flushPending()
                        try? await Task.sleep(for: .microseconds(200 * (index + 1)))
                    }
                }
            }
            await feeding.wait()
            for flusher in flushers { _ = await flusher.finishes(within: .seconds(5)) }
            await backend.stop()
            let finals = chunks.finals
            for cue in finals {
                try require(cue.start.isFinite && cue.end.isFinite && cue.start >= 0 && cue.start <= cue.end,
                            "cue \(cue.start)…\(cue.end) for '\(cue.text)'")
            }
            let sorted = finals.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
            for (a, b) in zip(sorted, sorted.dropFirst()) {
                try require(a.end <= b.start, "cues overlap: \(a.start)…\(a.end) '\(a.text)' and \(b.start)…\(b.end) '\(b.text)'")
            }
            try engine.report.checkSafety("cues")
        }
    }
}
