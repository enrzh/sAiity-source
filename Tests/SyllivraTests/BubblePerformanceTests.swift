import AppKit
import Testing

@testable import Syllivra

/// How much work the bubble does per caption update. Prints a
/// `SYLLIVRA_PERF bubble-bench` line so before/after runs can be compared.
@MainActor
@Suite struct BubblePerformanceTests {
    @Test("500 alternating partial/final updates over 12 rows: time and layout passes per update")
    func alternatingUpdates() {
        withIsolatedPreferences { _ in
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
            let words = "so the first thing we need to figure out is where the budget is going this quarter"
                .split(separator: " ")
            let began = ContinuousClock.now
            for i in 0..<500 {
                let id = 12 + i / 2
                let count = 3 + (i % 13)
                let text = words.prefix(count).joined(separator: " ") + " \(id)"
                window.show(text: i.isMultiple(of: 2) ? text : text + ".", isFinal: !i.isMultiple(of: 2), sentenceID: id)
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.displayIfNeeded()
            }
            let elapsed = began.duration(to: .now)
            let layoutPasses = window.historyLayoutPassesForTests - layouts
            let renderPasses = window.renderPassesForTests - renders
            #expect(window.historyEntriesForTests.last?.sentenceID == 12 + 249)
            #expect(layoutPasses <= 500, "more than one history layout per update")
            let ms = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
            print(String(format: "SYLLIVRA_PERF bubble-bench updates=500 rows=12 elapsed_ms=%.1f per_update_ms=%.3f layouts=%d renders=%d",
                         ms, ms / 500, layoutPasses, renderPasses))
        }
    }
}
