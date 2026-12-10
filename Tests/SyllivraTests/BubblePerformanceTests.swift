import AppKit
import Darwin
import Testing

@testable import Syllivra

/// How much work the bubble does per caption update. Prints a
/// `SYLLIVRA_PERF bubble-bench` line so before/after runs can be compared.
///
/// Partial captions are coalesced and rendered a moment later, so after each
/// partial the test yields to the main queue until that render has happened; the time
/// reported is the main thread's CPU time, so the waiting does not count
/// (the render that runs during it does).
@MainActor
@Suite struct BubblePerformanceTests {
    private static func threadCPU() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
        return Double(ts.tv_sec) * 1000 + Double(ts.tv_nsec) / 1e6
    }

    @Test("500 alternating partial/final updates over 12 rows: CPU time and layout passes per update")
    func alternatingUpdates() async throws {
        try await withIsolatedPreferences { _ in
            var style = CaptionStyle.current
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            defer { window.orderOut(nil) }
            window.showHistory((0..<12).map {
                CaptionHistoryEntry(sentenceID: $0, original: "Earlier caption number \($0) with a few more words.")
            })
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
            let layouts = window.historyLayoutPassesForTests
            let renders = window.renderPassesForTests
            let measured = BubbleText.measurements
            let words = "so the first thing we need to figure out is where the budget is going this quarter"
                .split(separator: " ")
            var cpu = 0.0
            var finalCPU = 0.0
            var undrained = 0
            for i in 0..<500 {
                let id = 12 + i / 2
                let count = 3 + (i % 13)
                let text = words.prefix(count).joined(separator: " ") + " \(id)"
                let partial = i.isMultiple(of: 2)
                let before = window.renderPassesForTests
                let start = Self.threadCPU()
                window.show(text: partial ? text : text + ".", isFinal: !partial, sentenceID: id)
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.displayIfNeeded()
                guard partial else {
                    let spent = Self.threadCPU() - start
                    cpu += spent
                    finalCPU += spent
                    continue
                }
                // Let the coalesced partial render happen, then count its cost.
                // One long sleep, not a tight poll: every wake-up costs main
                // thread CPU too, and polling made the number noisy.
                try await Task.sleep(for: .milliseconds(105))
                let deadline = Date().addingTimeInterval(0.4)
                while window.renderPassesForTests == before, Date() < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                if window.renderPassesForTests == before { undrained += 1 }
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.displayIfNeeded()
                // The main thread's CPU time across the wait includes the
                // coalesced render itself; sleeping costs (almost) nothing.
                cpu += Self.threadCPU() - start
            }
            let layoutPasses = window.historyLayoutPassesForTests - layouts
            let renderPasses = window.renderPassesForTests - renders
            #expect(window.historyEntriesForTests.last?.sentenceID == 12 + 249)
            #expect(undrained == 0, "a partial caption was never rendered")
            print(String(format: "SYLLIVRA_PERF bubble-bench updates=500 rows=12 cpu_ms=%.1f per_update_ms=%.3f final_only_ms=%.1f layouts=%d renders=%d text_measurements=%d",
                         cpu, cpu / 500, finalCPU, layoutPasses, renderPasses, BubbleText.measurements - measured))
        }
    }
}
