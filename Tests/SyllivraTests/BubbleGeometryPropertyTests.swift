import AppKit
import Foundation
import Testing

@testable import Syllivra

/// Properties for `BubbleGeometry` (B51, I60). Sizes are read through `.size`:
/// `NSRect.width/height` return absolute values and would hide negative sizes.
@Suite struct BubbleGeometryPropertyTests {
    private static func rect(_ random: inout SeededRandom, scale: Double) -> NSRect {
        func value() -> Double {
            random.bool(0.1) ? random.element(of: [0, 1, 1e-9, 1e6, 1e12, .infinity]) : random.double(in: 0...scale)
        }
        func coordinate() -> Double {
            random.bool(0.05) ? random.element(of: [-.infinity, .infinity]) : random.double(in: -scale...(scale * 2))
        }
        return NSRect(x: coordinate(), y: coordinate(), width: value(), height: value())
    }

    private static func visible(_ random: inout SeededRandom, scale: Double) -> NSRect {
        NSRect(x: random.element(of: [0, -scale / 4, scale / 3, random.double(in: -scale...scale)]),
               y: random.element(of: [0, scale / 5, random.double(in: -scale...scale)]),
               width: random.element(of: [0, 1, scale / 10, scale, random.double(in: 0...(scale * 2))]),
               height: random.element(of: [0, 1, scale / 2, random.double(in: 0...(scale * 2))]))
    }

    private static func margin(_ random: inout SeededRandom, scale: Double) -> CGFloat {
        random.element(of: [-5, 0, 1, 24, scale / 4, scale, scale * 10, 1e300, .infinity, .nan, random.double(in: 0...scale)])
    }

    private static func verifyClamp(_ rect: NSRect, _ visible: NSRect, margin: CGFloat, respectMargin: Bool) throws {
        let out = BubbleGeometry.clamp(rect, into: visible, margin: margin, respectMargin: respectMargin)
        let ctx = "clamp(\(rect), into: \(visible), margin: \(margin), respectMargin: \(respectMargin)) = \(out)"
        try require(out.size.width >= 0 && out.size.height >= 0, "negative size: \(ctx)")
        try require(![out.origin.x, out.origin.y, out.size.width, out.size.height].contains { $0.isNaN }, "NaN in result: \(ctx)")
        let again = BubbleGeometry.clamp(out, into: visible, margin: margin, respectMargin: respectMargin)
        try require(again == out, "not idempotent: \(ctx) then \(again)")
        let side = respectMargin ? max(0, margin.isNaN ? 0 : margin) : 0
        if visible.width.isFinite, side.isFinite {
            // Contained horizontally, inside the margins whenever they fit; centred otherwise.
            try require(out.minX >= visible.minX - 1e-6 && out.maxX <= visible.maxX + 1e-6, "outside horizontally: \(ctx)")
            if visible.width - side * 2 >= 0 {
                try require(out.minX >= visible.minX + side - 1e-6 && out.maxX <= visible.maxX - side + 1e-6, "inside the margin band violated: \(ctx)")
                // The width shrinks only as far as the usable span.
                try require(out.size.width == min(rect.size.width, visible.width - side * 2), "width changed unnecessarily: \(ctx)")
            } else {
                try require(out.size.width == 0 && abs(out.midX - visible.midX) < 1e-6, "degenerate span not centred at zero width: \(ctx)")
            }
        }
        if rect.minY <= visible.maxY {
            try require(out.minY >= visible.minY && out.maxY <= visible.maxY + 1e-9, "outside vertically: \(ctx)")
            try require(out.minY == max(rect.minY, visible.minY), "bottom edge moved: \(ctx)")
        } else {
            try require(out.minY == visible.maxY && out.size.height == 0, "frame above the screen not pinned to the top edge: \(ctx)")
        }
        if rect.maxY <= visible.maxY, rect.minY >= visible.minY {
            try require(out.size.height == rect.size.height, "height changed though it fits: \(ctx)")
        }
    }

    @Test("clamp: never a negative or NaN size, idempotent, contained, margin band kept, bottom edge kept (B51, I60)")
    func clampProperties() {
        Property.check("BubbleGeometry clamp", maxSize: 60) { random, size in
            let scale = random.element(of: [10.0, 100, 1_440, 1e5])
            let visible = Self.visible(&random, scale: scale)
            try Self.verifyClamp(Self.rect(&random, scale: scale), visible, margin: Self.margin(&random, scale: scale), respectMargin: random.bool())
        }
    }

    /// Checked for all rects on an integer grid inside and around a 10 x 8 screen, with margins -1, 0, 1, 4, 5, 6, 20 and both respectMargin values.
    @Test("clamp checked for all rects on a grid (x -3...12 and y -3...10 step 3, w 0...14 step 2, h 0...12 step 3) with 7 margins and both respectMargin values")
    func clampExhaustive() {
        let visible = NSRect(x: 0, y: 0, width: 10, height: 8)
        var explored = 0
        for x in stride(from: -3.0, through: 12, by: 3) { for y in stride(from: -3.0, through: 10, by: 3) {
            for w in stride(from: 0.0, through: 14, by: 2) { for h in stride(from: 0.0, through: 12, by: 3) {
                for margin: CGFloat in [-1, 0, 1, 4, 5, 6, 20] { for respect in [true, false] {
                    explored += 1
                    do { try Self.verifyClamp(NSRect(x: x, y: y, width: w, height: h), visible, margin: margin, respectMargin: respect) }
                    catch { Issue.record("\(error)"); return }
                } }
            } }
        } }
        #expect(explored == 6 * 5 * 8 * 5 * 7 * 2, "explored \(explored)")
    }

    @Test("autoWidth: between 0 and the screen, at least minWidth when the screen allows it, margins kept when they fit, monotone in the fraction (B51, I60)")
    func autoWidthProperties() {
        Property.check("BubbleGeometry autoWidth", maxSize: 60) { random, _ in
            let visible = random.element(of: [0, 1, 100, 399, 400, 419, 420, 421, 800, 1_440, 5_120, random.double(in: 0...6_000)])
            let margin = Self.margin(&random, scale: 1_000)
            let f1 = random.double(in: -0.5...1.5), f2 = random.double(in: -0.5...1.5)
            let a1 = BubbleGeometry.autoWidth(visible: visible, fraction: min(f1, f2), margin: margin)
            let a2 = BubbleGeometry.autoWidth(visible: visible, fraction: max(f1, f2), margin: margin)
            let ctx = "autoWidth(visible: \(visible), margin: \(margin)) = \(a1), \(a2)"
            try require(a1 >= 0 && a1 <= visible && a2 <= visible, "outside 0...visible: \(ctx)")
            try require(a1 <= a2, "not monotone in the fraction: \(ctx)")
            if visible >= BubbleGeometry.minWidth { try require(a1 >= BubbleGeometry.minWidth, "below minWidth: \(ctx)") }
            let m = margin.isNaN ? 0 : max(0, margin)
            if visible - m * 2 >= BubbleGeometry.minWidth { try require(a2 <= visible - m * 2 + 1e-9, "margins not kept: \(ctx)") }
            try require(BubbleGeometry.draggedWidth(a1, visible: visible) <= visible, "dragged width beyond the screen")
        }
    }

    /// Finding, not fixed: NaN is not sanitised. Infinite rect and screen values are contained (see clampProperties).
    @Test("NaN inputs: a NaN width collapses to 0, a NaN x, y or height, and a NaN visible width or fraction, give NaN (pins actual behaviour)")
    func nanInputs() {
        let v = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        func clamp(_ r: NSRect) -> NSRect { BubbleGeometry.clamp(r, into: v, margin: 24, respectMargin: true) }
        #expect(clamp(NSRect(x: 10, y: 10, width: CGFloat.nan, height: 100)).size.width == 0)
        #expect(clamp(NSRect(x: CGFloat.nan, y: 10, width: 500, height: 100)).origin.x.isNaN)
        #expect(clamp(NSRect(x: 10, y: CGFloat.nan, width: 500, height: 100)).origin.y.isNaN)
        #expect(clamp(NSRect(x: 10, y: 10, width: 500, height: CGFloat.nan)).size.height.isNaN)
        #expect(BubbleGeometry.autoWidth(visible: CGFloat.nan, fraction: 0.5, margin: 24).isNaN)
        #expect(BubbleGeometry.autoWidth(visible: 1_440, fraction: CGFloat.nan, margin: 24).isNaN)
        #expect(BubbleGeometry.autoWidth(visible: 1_440, fraction: CGFloat.infinity, margin: 24) == 1_392)
        #expect(BubbleGeometry.draggedWidth(CGFloat.nan, visible: 1_440).isNaN)
    }

    @Test("draggedWidth stays within minWidth...visible and honours an in-range choice (B51)")
    func draggedWidthProperties() {
        Property.check("BubbleGeometry draggedWidth") { random, _ in
            let visible = random.double(in: BubbleGeometry.minWidth...6_000)
            let chosen = random.double(in: -100...7_000)
            let w = BubbleGeometry.draggedWidth(chosen, visible: visible)
            try require(w >= BubbleGeometry.minWidth && w <= visible, "dragged width \(w) outside \(BubbleGeometry.minWidth)...\(visible)")
            if (BubbleGeometry.minWidth...visible).contains(chosen) { try require(w == chosen, "in-range choice \(chosen) altered to \(w)") }
        }
    }

    @Test("a frame wider than the screen is trimmed to the margin band and centred (B51 failure signature: width equal to the screen's)")
    func widthNeverEqualsScreenWithMargin() {
        let visible = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let out = BubbleGeometry.clamp(NSRect(x: 700, y: 10, width: 5_000, height: 100), into: visible, margin: 24, respectMargin: true)
        #expect(out.size.width == 1_392 && out.minX == 24)
        let dragged = BubbleGeometry.clamp(NSRect(x: 700, y: 10, width: 5_000, height: 100), into: visible, margin: 24, respectMargin: false)
        #expect(dragged.size.width == 1_440 && dragged.minX == 0, "a dragged full-width bubble may touch both edges")
    }

    @Test("I60 regression: a frame above the screen is pinned to the top edge instead of getting a negative height")
    func aboveScreen() {
        let out = BubbleGeometry.clamp(NSRect(x: 0, y: 2_000, width: 500, height: 100), into: NSRect(x: 0, y: 0, width: 1_440, height: 900), margin: 24, respectMargin: true)
        #expect(out.size.height == 0 && out.minY == 900 && out.size.width == 500)
    }

    @Test("B51 regression: a margin larger than half the screen no longer yields a negative width")
    func hugeMargin() {
        let out = BubbleGeometry.clamp(NSRect(x: 0, y: 0, width: 500, height: 100), into: NSRect(x: 0, y: 0, width: 400, height: 900), margin: 250, respectMargin: true)
        #expect(out.size.width == 0 && out.midX == 200)
    }

    @Test("I60 regression: autoWidth on a screen narrower than minWidth stays within the screen")
    func narrowScreen() {
        #expect(BubbleGeometry.autoWidth(visible: 400, fraction: 0.5, margin: 24) == BubbleGeometry.minWidth)
        #expect(BubbleGeometry.autoWidth(visible: 300, fraction: 0.5, margin: 24) == 300)
        #expect(BubbleGeometry.autoWidth(visible: 1_440, fraction: 0.5, margin: 24) == 720)
        #expect(BubbleGeometry.autoWidth(visible: 1_440, fraction: 1, margin: 24) == 1_392)
        #expect(BubbleGeometry.autoWidth(visible: 1_440, fraction: 0.1, margin: 24) == BubbleGeometry.minWidth)
    }
}
