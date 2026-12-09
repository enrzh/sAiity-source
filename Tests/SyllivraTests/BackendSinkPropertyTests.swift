import AVFoundation
import Foundation
import Testing

@testable import Syllivra

/// B19: a buffer reaches only the backend that was current when it was fed.
@Suite("BackendSink properties", .timeLimit(.minutes(2)))
struct BackendSinkPropertyTests {
    /// Records the id (first sample) of every buffer it is fed, with the
    /// global tick at which it arrived.
    final class RecordingBackend: TranscriptionBackend, @unchecked Sendable {
        let name: String
        private let clock: PSBox<Int>?
        private let lock = NSLock()
        private var received: [(id: Int, tick: Int)] = []
        init(name: String, clock: PSBox<Int>? = nil) { self.name = name; self.clock = clock }
        var log: [(id: Int, tick: Int)] { lock.withLock { received } }
        var ids: [Int] { log.map(\.id) }
        var inputFormat: AVAudioFormat? { get async { nil } }
        func prepare(locale: Locale, progress: @escaping @Sendable (String) -> Void) async throws {}
        func start(onChunk: @escaping @Sendable (TranscriptChunk) -> Void) async throws {}
        func feed(_ buffer: AVAudioPCMBuffer) {
            let id = Int(buffer.floatChannelData![0][0])
            let tick = clock?.mutate { value -> Int in value += 1; return value } ?? 0
            lock.withLock { received.append((id, tick)) }
        }
        func stop() async {}
    }

    static func buffer(id: Int) -> AVAudioPCMBuffer { psBuffer([Float(id), 0, 0], rate: 16_000) }

    @Test("B19 sequential retarget/feed: each buffer goes only to the current backend; nil drops")
    func sequentialModel() {
        Property.check("B19.sequential", iterations: 500) { random, size in
            let sink = BackendSink()
            let backends = (0..<random.int(in: 1...4)).map { RecordingBackend(name: "b\($0)") }
            var current: Int? = nil
            var expected = Array(repeating: [Int](), count: backends.count)
            var nextID = 1
            var trace: [String] = []
            for _ in 0..<(size * 3) {
                if random.bool(0.3) {
                    current = random.bool(0.2) ? nil : random.int(in: 0...(backends.count - 1))
                    sink.point(at: current.map { backends[$0] })
                    trace.append("point(\(current.map(String.init) ?? "nil"))")
                } else {
                    sink.feed(Self.buffer(id: nextID))
                    if let current { expected[current].append(nextID) }
                    trace.append("feed(\(nextID))")
                    nextID += 1
                }
            }
            for (index, backend) in backends.enumerated() {
                try require(backend.ids == expected[index],
                            "backend \(index) got \(backend.ids), expected \(expected[index]); trace \(trace)")
            }
        }
    }

    /// Feeders on several threads race a retargeting thread. A delivery at
    /// tick d must go to the target of the last retarget completed before d or
    /// the one in progress at d; a buffer is delivered at most once, inside its
    /// own feed call; an undelivered buffer had a nil target available.
    @Test("B19 concurrent retarget and feed: delivery only to a target current during the feed")
    func concurrentRetarget() async {
        await PSAsyncProperty.check("B19.concurrent", iterations: PSAsyncProperty.scaled(300), maxSize: 30) { random, size in
            let clock = PSBox(0)
            func tick() -> Int { clock.mutate { value -> Int in value += 1; return value } }
            let sink = BackendSink()
            let backends = (0..<random.int(in: 2...4)).map { RecordingBackend(name: "b\($0)", clock: clock) }
            let feeders = random.int(in: 1...3)
            let perFeeder = size * 10
            let feeds = PSBox<[Int: (start: Int, end: Int)]>([:])
            // (target, start tick, end tick); index 0 is the initial nil target.
            let retargets = PSBox<[(target: Int?, start: Int, end: Int)]>([(nil, 0, 0)])
            var jobs: [@Sendable () -> Void] = []
            for feeder in 0..<feeders {
                let jitterSeed = random.next()
                jobs.append {
                    var jitter = SeededRandom(seed: jitterSeed)
                    for index in 0..<perFeeder {
                        let id = 1 + feeder * 10_000 + index
                        let buffer = Self.buffer(id: id)
                        let start = tick()
                        sink.feed(buffer)
                        let end = tick()
                        feeds.mutate { $0[id] = (start, end) }
                        psSpin(&jitter, maxMicroseconds: 20)
                    }
                }
            }
            let plan = (0..<(size * 2)).map { _ in random.bool(0.2) ? nil : random.int(in: 0...(backends.count - 1)) }
            let retargetSeed = random.next()
            jobs.append {
                var jitter = SeededRandom(seed: retargetSeed)
                for target in plan {
                    let start = tick()
                    sink.point(at: target.map { backends[$0] })
                    let end = tick()
                    retargets.mutate { $0.append((target, start, end)) }
                    psSpin(&jitter, maxMicroseconds: 60)
                }
            }
            await psRunThreads(jobs)

            let events = retargets.value
            let feedTimes = feeds.value
            func targets(at time: Int) -> [Int?] {
                let completed = events.last { $0.end < time }!
                let inProgress = events.filter { $0.start < time && time < $0.end }
                return [completed.target] + inProgress.map(\.target)
            }
            var delivered: [Int: Int] = [:]
            for (index, backend) in backends.enumerated() {
                for (id, at) in backend.log {
                    delivered[id, default: 0] += 1
                    let window = feedTimes[id]!
                    try require(window.start < at && at < window.end,
                                "buffer \(id) delivered at \(at) outside its feed \(window)")
                    try require(targets(at: at).contains(index),
                                "buffer \(id) went to backend \(index) at tick \(at); current targets were \(targets(at: at))")
                }
            }
            for (id, window) in feedTimes {
                let count = delivered[id] ?? 0
                try require(count <= 1, "buffer \(id) delivered \(count)×")
                if count == 0 {
                    let possible = events.filter { $0.start < window.end && $0.end > window.start }.map(\.target)
                        + [events.last { $0.end < window.start }!.target]
                    try require(possible.contains(where: { $0 == nil }),
                                "buffer \(id) was dropped although every possible target was non-nil")
                }
            }
        }
    }
}
