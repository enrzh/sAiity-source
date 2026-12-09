import Foundation
import Testing

@testable import Syllivra

/// B37: single flight per id; a cancelled caller returns promptly; the slot is
/// released once the transfer ends.
@Suite("DownloadCoordinator properties", .timeLimit(.minutes(2)))
struct DownloadCoordinatorPropertyTests {
    struct WorkFailed: Error {}

    /// Shared work observer: per-id concurrency and run count.
    final class WorkLog: @unchecked Sendable {
        private let lock = NSLock()
        private var active: [String: Int] = [:]
        private var peak: [String: Int] = [:]
        private var runs: [String: Int] = [:]
        func enter(_ id: String) {
            lock.withLock {
                active[id, default: 0] += 1
                peak[id] = max(peak[id] ?? 0, active[id]!)
                runs[id, default: 0] += 1
            }
        }
        func leave(_ id: String) { lock.withLock { active[id, default: 0] -= 1 } }
        var maxConcurrent: Int { lock.withLock { peak.values.max() ?? 0 } }
        var anyActive: Bool { lock.withLock { active.values.contains { $0 > 0 } } }
        /// Unlike `anyActive` this stays true, so a slow poll cannot miss short work.
        var anyStarted: Bool { lock.withLock { !runs.isEmpty } }
    }

    struct Caller {
        let id: String
        let joinAfter: Int        // µs
        let cancelAfter: Int?     // µs after joining
        let workMicros: Int
        let honoursCancel: Bool
        let fails: Bool
    }

    enum Outcome: Equatable { case success, cancelled, failed, other }

    static func work(_ caller: Caller, log: WorkLog) -> @Sendable () async throws -> Void {
        {
            log.enter(caller.id)
            defer { log.leave(caller.id) }
            if caller.honoursCancel {
                try await Task.sleep(for: .microseconds(caller.workMicros))
            } else {
                // Slow to notice cancellation: finishes its stride regardless.
                let end = ContinuousClock.now + .microseconds(caller.workMicros)
                while ContinuousClock.now < end { try? await Task.sleep(for: .microseconds(200)) }
                try Task.checkCancellation()
            }
            if caller.fails { throw WorkFailed() }
        }
    }

    static func draw(_ random: inout SeededRandom, size: Int) -> [Caller] {
        (0..<random.int(in: 1...min(6, 1 + size / 3))).map { _ in
            Caller(id: random.element(of: ["a", "b"]),
                   joinAfter: random.int(in: 0...4_000),
                   cancelAfter: random.bool(0.4) ? random.int(in: 0...6_000) : nil,
                   workMicros: random.int(in: 0...8_000),
                   honoursCancel: random.bool(0.6),
                   fails: random.bool(0.15))
        }
    }

    @Test("B37 single flight per id, cancelled callers return promptly, slots released")
    func schedules() async {
        await PSAsyncProperty.check("B37.schedules", iterations: PSAsyncProperty.scaled(200), maxSize: 20) { random, size in
            let coordinator = DownloadCoordinator()
            let log = WorkLog()
            let callers = Self.draw(&random, size: size)
            let outcomes = PSBox<[Int: (Outcome, ContinuousClock.Instant)]>([:])
            let cancelledAt = PSBox<[Int: ContinuousClock.Instant]>([:])
            var tasks: [Task<Void, Never>] = []
            for (index, caller) in callers.enumerated() {
                let task = Task {
                    try? await Task.sleep(for: .microseconds(caller.joinAfter))
                    var outcome = Outcome.other
                    do {
                        try await coordinator.run(caller.id, Self.work(caller, log: log))
                        outcome = .success
                    } catch is CancellationError { outcome = .cancelled }
                    catch is WorkFailed { outcome = .failed }
                    catch { outcome = .other }
                    outcomes.mutate { $0[index] = (outcome, .now) }
                }
                tasks.append(task)
                if let after = caller.cancelAfter {
                    Task {
                        try? await Task.sleep(for: .microseconds(caller.joinAfter + after))
                        cancelledAt.mutate { $0[index] = .now }
                        task.cancel()
                    }
                }
            }
            let allReturned = await psEventually(within: .seconds(3)) { outcomes.value.count == callers.count }
            try require(allReturned, "a caller never returned; callers \(callers)")
            try require(log.maxConcurrent <= 1, "\(log.maxConcurrent) concurrent transfers for one id; callers \(callers)")
            let ends = outcomes.value
            for (index, cancel) in cancelledAt.value {
                guard let (_, returned) = ends[index] else { continue }
                try require(cancel.duration(to: returned) < .milliseconds(500),
                            "cancelled caller \(index) took \(cancel.duration(to: returned)) to return; callers \(callers)")
            }
            for (index, end) in ends where end.0 == .other {
                try require(false, "caller \(index) got an unexpected error; callers \(callers)")
            }
            let released = await psEventually(within: .seconds(2)) { !log.anyActive }
            try require(released, "work still running")
            var remaining = await coordinator.activeIDs
            let deadline = ContinuousClock.now + .seconds(2)
            while !remaining.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .microseconds(500))
                remaining = await coordinator.activeIDs
            }
            try require(remaining.isEmpty, "slot not released: \(remaining); callers \(callers)")
        }
    }

    /// Uncancelled callers that join after every earlier caller has left (so the
    /// shared transfer is already cancelled) must not inherit that cancellation.
    @Test("B37 an uncancelled caller never receives another caller's CancellationError")
    func noInheritedCancellation() async {
        await PSAsyncProperty.check("B37.inherit", iterations: PSAsyncProperty.scaled(100), maxSize: 10) { random, _ in
            let coordinator = DownloadCoordinator()
            let log = WorkLog()
            let slow = Caller(id: "a", joinAfter: 0, cancelAfter: nil,
                              workMicros: random.int(in: 3_000...10_000), honoursCancel: false, fails: false)
            let leaver = Task { try await coordinator.run("a", Self.work(slow, log: log)) }
            let entered = await psEventually { log.anyStarted }
            try require(entered, "work never started")
            leaver.cancel()
            _ = try? await leaver.value
            try await Task.sleep(for: .microseconds(random.int(in: 0...1_000)))
            let joiner = Caller(id: "a", joinAfter: 0, cancelAfter: nil, workMicros: 500,
                                honoursCancel: true, fails: false)
            var outcome = "success"
            do { try await coordinator.run("a", Self.work(joiner, log: log)) }
            catch is CancellationError { outcome = "CancellationError" }
            catch { outcome = "\(error)" }
            try require(outcome == "success",
                        "uncancelled joiner got \(outcome) from a transfer whose only other caller had cancelled")
            try require(log.maxConcurrent <= 1, "two transfers for one id")
        }
    }
}

