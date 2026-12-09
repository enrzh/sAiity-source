import Foundation
import Testing

@testable import Syllivra

/// B36: evict at most once per schedule, only if shouldEvict holds at the
/// deadline, never after cancel, and a reschedule supersedes the previous one.
@MainActor
@Suite("IdleEviction properties", .serialized, .timeLimit(.minutes(2)))
struct IdleEvictionPropertyTests {
    enum Op { case schedule, cancel, toggle, wait }

    @Test("B36 eviction: once per schedule, only latest uncancelled, only when eligible; final schedule fires")
    func schedules() async {
        await PSAsyncProperty.checkOnMain("B36.schedules", iterations: PSAsyncProperty.scaled(60), maxSize: 20) { random, size in
            let eviction = IdleEviction()
            var eligible = random.bool()
            var latest = 0          // id of the newest schedule
            var live = false        // newest schedule not cancelled
            var lastDecision: (id: Int, value: Bool)?
            var evictions: [Int] = []
            var violations: [String] = []
            var trace: [String] = []

            @MainActor func schedule() {
                latest += 1
                live = true
                let id = latest
                let delay = Duration.microseconds(random.int(in: 500...8_000))
                trace.append("schedule#\(id)(\(delay))")
                eviction.schedule(after: delay, shouldEvict: {
                    lastDecision = (id, eligible)
                    return eligible
                }, evict: {
                    if evictions.contains(id) { violations.append("schedule \(id) evicted twice") }
                    evictions.append(id)
                    if id != latest { violations.append("superseded schedule \(id) evicted (latest \(latest))") }
                    if !live { violations.append("schedule \(id) evicted after cancel") }
                    if lastDecision?.id != id || lastDecision?.value != true {
                        violations.append("schedule \(id) evicted without an eligible check at its deadline")
                    }
                    if !eligible { violations.append("schedule \(id) evicted while ineligible") }
                    try? await Task.sleep(for: .microseconds(300))
                })
            }

            for _ in 0..<size {
                switch random.element(of: [Op.schedule, .schedule, .cancel, .toggle, .wait, .wait]) {
                case .schedule: schedule()
                case .cancel:
                    trace.append("cancel"); live = false
                    eviction.cancel()
                case .toggle:
                    eligible.toggle(); trace.append("eligible=\(eligible)")
                case .wait:
                    let us = random.int(in: 0...6_000)
                    trace.append("wait(\(us)us)")
                    try await Task.sleep(for: .microseconds(us))
                }
            }
            // Liveness: a final eligible schedule left alone fires exactly once.
            eligible = true
            schedule()
            let finalID = latest
            let fired = await psEventuallyOnMain(within: .seconds(5)) { evictions.contains(finalID) }
            try await Task.sleep(for: .milliseconds(10))
            try require(fired, "final eligible schedule never evicted; trace \(trace)")
            try require(evictions.filter { $0 == finalID }.count == 1, "final schedule evicted more than once")
            try require(violations.isEmpty, "\(violations.prefix(3)); trace \(trace)")
            try require(!eviction.isScheduledForTests, "still scheduled after the eviction ran")
            // And a cancelled one never fires.
            schedule()
            let cancelledID = latest
            eviction.cancel(); live = false
            try await Task.sleep(for: .milliseconds(15))
            try require(!evictions.contains(cancelledID), "cancelled schedule evicted")
        }
    }

}
