import AppKit
import Testing

@testable import Syllivra

/// Resizing from the eight zones, as pure arithmetic over a grid of frames,
/// drags and screens; and the live bubble's rows staying in order while
/// captions, translations and speakers stream in during resizes.
@Suite struct BubbleResizeGeometryTests {
    private static let screens = [NSRect(x: 0, y: 0, width: 1440, height: 875),
                                  NSRect(x: -1920, y: 120, width: 1920, height: 1055),
                                  NSRect(x: 0, y: 0, width: 360, height: 300)]
    private static let deltas: [CGFloat] = [-5000, -600, -37, 0, 23, 410, 5000]
    private static let minSize = CGSize(width: BubbleGeometry.minWidth, height: 94)

    /// Frames on each screen: small, large, at the edges.
    private static func frames(on v: NSRect) -> [NSRect] {
        let w = min(v.width, max(minSize.width, v.width * 0.5)), h = min(v.height, max(minSize.height, 160))
        return [NSRect(x: v.midX - w / 2, y: v.minY + 90, width: w, height: h),
                NSRect(x: v.minX, y: v.minY, width: min(v.width, minSize.width), height: min(v.height, minSize.height)),
                NSRect(x: v.maxX - w, y: v.maxY - h, width: w, height: h),
                NSRect(x: v.minX, y: v.minY, width: v.width, height: v.height)]
    }

    @Test("every zone keeps the opposite edges fixed, never goes below the minimum or off screen")
    func resizeProperties() {
        let eps: CGFloat = 1e-6
        for v in Self.screens {
            for f in Self.frames(on: v) {
                for zone in BubbleGeometry.Zone.allCases {
                    for dx in Self.deltas {
                        for dy in Self.deltas {
                            let r = BubbleGeometry.resize(f, zone: zone, by: CGSize(width: dx, height: dy),
                                                          minSize: Self.minSize, visible: v)
                            let label = "\(zone.rawValue) \(f) by \(dx),\(dy) on \(v)"
                            if zone.contains(.left) { #expect(abs(r.maxX - f.maxX) < eps, "\(label): right moved") }
                            if zone.contains(.right) { #expect(abs(r.minX - f.minX) < eps, "\(label): left moved") }
                            if !zone.contains(.left) && !zone.contains(.right) {
                                #expect(r.minX == f.minX && r.width == f.width, "\(label): width changed")
                            }
                            if zone.contains(.bottom) { #expect(abs(r.maxY - f.maxY) < eps, "\(label): top moved") }
                            if zone.contains(.top) { #expect(abs(r.minY - f.minY) < eps, "\(label): bottom moved") }
                            if !zone.contains(.top) && !zone.contains(.bottom) {
                                #expect(r.minY == f.minY && r.height == f.height, "\(label): height changed")
                            }
                            #expect(r.width >= min(Self.minSize.width, v.width) - eps, "\(label): below min width")
                            #expect(r.height >= min(Self.minSize.height, v.height) - eps, "\(label): below min height")
                            #expect(r.minX >= v.minX - eps && r.maxX <= v.maxX + eps, "\(label): off screen x")
                            #expect(r.minY >= v.minY - eps && r.maxY <= v.maxY + eps, "\(label): off screen y")
                        }
                    }
                }
            }
        }
    }

    @Test("a drag in the zone's direction grows it exactly by the drag while there is room")
    func resizeFollowsThePointer() {
        let v = Self.screens[0]
        let f = NSRect(x: 400, y: 200, width: 600, height: 200)
        let d = CGSize(width: 50, height: 30)
        #expect(BubbleGeometry.resize(f, zone: .right, by: d, minSize: Self.minSize, visible: v).width == 650)
        #expect(BubbleGeometry.resize(f, zone: .left, by: CGSize(width: -50, height: 0), minSize: Self.minSize,
                                      visible: v) == NSRect(x: 350, y: 200, width: 650, height: 200))
        #expect(BubbleGeometry.resize(f, zone: .topRight, by: d, minSize: Self.minSize, visible: v)
                == NSRect(x: 400, y: 200, width: 650, height: 230))
        #expect(BubbleGeometry.resize(f, zone: .bottomLeft, by: CGSize(width: 50, height: 30), minSize: Self.minSize,
                                      visible: v) == NSRect(x: 450, y: 230, width: 550, height: 170))
    }

    @Test("zones: edges, corners and nothing in the middle; corners win where bands meet")
    func zones() {
        let b = NSRect(x: 0, y: 0, width: 600, height: 200)
        func z(_ x: CGFloat, _ y: CGFloat) -> BubbleGeometry.Zone? {
            BubbleGeometry.zone(at: NSPoint(x: x, y: y), in: b, edge: 10, corner: 18)
        }
        #expect(z(300, 100) == nil)
        #expect(z(2, 100) == .left && z(598, 100) == .right && z(300, 2) == .bottom && z(300, 198) == .top)
        #expect(z(2, 2) == .bottomLeft && z(598, 198) == .topRight && z(2, 198) == .topLeft && z(598, 2) == .bottomRight)
        #expect(z(15, 3) == .bottomLeft, "the corner square reaches past the band")
        #expect(z(30, 3) == .bottom)
        #expect(z(-20, 100) == nil)
        for zone in BubbleGeometry.Zone.allCases { _ = zone.cursorPosition }
    }

    @Test("the display key ignores order and changes with the set of displays")
    func displayKey() {
        let a = NSRect(x: 0, y: 0, width: 1440, height: 900), b = NSRect(x: 1440, y: 0, width: 2560, height: 1440)
        #expect(BubbleGeometry.displayKey([a, b]) == BubbleGeometry.displayKey([b, a]))
        #expect(BubbleGeometry.displayKey([a]) != BubbleGeometry.displayKey([a, b]))
    }

    @Test("automatic height: content plus chrome, between the minimum and the limit")
    func autoHeight() {
        #expect(BubbleGeometry.autoHeight(content: 10, chrome: 48, minHeight: 90, maxHeight: 260, visible: 900) == 90)
        #expect(BubbleGeometry.autoHeight(content: 100, chrome: 48, minHeight: 90, maxHeight: 260, visible: 900) == 148)
        #expect(BubbleGeometry.autoHeight(content: 900, chrome: 48, minHeight: 90, maxHeight: 260, visible: 900) == 260)
        #expect(BubbleGeometry.autoHeight(content: 900, chrome: 48, minHeight: 90, maxHeight: 2000, visible: 500) == 400)
        #expect(BubbleGeometry.draggedHeight(10, minHeight: 90, visible: 500) == 90)
        #expect(BubbleGeometry.draggedHeight(9000, minHeight: 90, visible: 500) == 500)
    }
}

@MainActor
@Suite struct BubbleStreamTests {
    private static func speaker(_ n: Int) -> SpeakerID { SpeakerID(number: n)! }

    @Test("rows stay in order with the right content while captions, translations and speakers stream during resizes")
    func streamDuringResize() {
        withIsolatedPreferences { _ in
            var style = CaptionStyle()
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            defer { window.orderOut(nil) }
            window.sessionState = .live
            var expected: [Int: (String, String?)] = [:]
            let zones = BubbleGeometry.Zone.allCases
            var rng = SystemRandomNumberGenerator()
            let layouts = window.historyLayoutPassesForTests
            var updates = 0
            for step in 0..<240 {
                updates += 1
                let id = step / 4
                switch step % 4 {
                case 0:
                    window.show(text: "Partial \(id)", isFinal: false, sentenceID: id)
                    expected[id] = ("Partial \(id)", expected[id]?.1)
                case 1:
                    window.show(text: "Sentence number \(id) is final now.", isFinal: true, sentenceID: id)
                    expected[id] = ("Sentence number \(id) is final now.", expected[id]?.1)
                case 2:
                    window.showSpeaker(Self.speaker(id % 3 + 1), overlapping: id % 7 == 0, forSentenceID: id)
                default:
                    window.showTranslation("Übersetzung \(id).", forSentenceID: id)
                    expected[id] = (expected[id]?.0 ?? "", "Übersetzung \(id).")
                }
                if step % 3 == 0 {
                    let zone = zones[step % zones.count]
                    updates += 1
                    window.userResized(zone, by: .zero, phase: .began)
                    window.userResized(zone, by: CGSize(width: Int.random(in: -300...300, using: &rng),
                                                        height: Int.random(in: -200...200, using: &rng)),
                                       phase: step % 2 == 0 ? .changed : .ended)
                }
                if step % 50 == 49 { window.resetSize() }
            }
            // Bounded work: about one layout pass per update or resize step,
            // never a cascade.
            let passes = window.historyLayoutPassesForTests - layouts
            #expect(passes <= updates * 2, "\(passes) layout passes for \(updates) updates")
            // Let the last partial land.
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            window.applyStyle()
            let entries = window.historyEntriesForTests
            let rows = window.rowViewsForTests
            #expect(rows.count == entries.count)
            #expect(entries.map(\.sentenceID) == entries.map(\.sentenceID).sorted(), "history out of order")
            var lastMaxY: CGFloat = -1
            for (entry, row) in zip(entries, rows) {
                #expect(row.content.original == expected[entry.sentenceID]?.0)
                #expect(row.content.translation == expected[entry.sentenceID]?.1)
                #expect(row.frame.minY >= lastMaxY, "row \(entry.sentenceID) overlaps the one above")
                lastMaxY = row.frame.maxY
                #expect(row.superview === window.historyStack)
            }
            let screen = window.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
            let capsule = window.capsuleFrame
            #expect(capsule.width >= window.minimumCapsuleSize.width - 0.5)
            #expect(capsule.height >= window.minimumCapsuleSize.height - 0.5)
            #expect(screen.insetBy(dx: -0.5, dy: -0.5).contains(capsule), "\(capsule) off \(screen)")
        }
    }

    @Test("a user height fixes the visible lines: newest pinned at the bottom, older ones scroll")
    func userHeightScrolls() {
        withIsolatedPreferences { _ in
            var style = CaptionStyle()
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            defer { window.orderOut(nil) }
            window.show(text: "Only line.", isFinal: true, sentenceID: 1)
            let auto = window.capsuleFrame
            window.userResized(.top, by: .zero, phase: .began)
            window.userResized(.top, by: CGSize(width: 0, height: 200), phase: .ended)
            let tall = window.capsuleFrame
            #expect(tall.minY == auto.minY, "the bottom edge stays put")
            #expect(abs(tall.height - (auto.height + 200)) < 1)
            // One short line in a tall bubble sits at the bottom, by the next one.
            let row = window.rowViewsForTests[0]
            let visible = window.scrollView.documentVisibleRect
            #expect(abs(row.frame.maxY - visible.maxY) < 1)
            for id in 2...30 { window.show(text: "Line \(id) of a long talk.", isFinal: true, sentenceID: id) }
            #expect(window.capsuleFrame.height == tall.height, "a user height does not grow")
            #expect(window.historyScrollMaximumForTests > 0)
            #expect(abs(window.historyScrollOffsetForTests - window.historyScrollMaximumForTests) <= 1)
            window.resetSize()
            #expect(window.userHeight == nil && window.userWidth == nil)
        }
    }

    @Test("a dragged size persists for this display configuration and comes back on relaunch")
    func sizePersists() {
        withIsolatedPreferences { preferences in
            var style = CaptionStyle()
            style.hidden = false
            CaptionStyle.current = style
            let first = OverlayWindow()
            first.show(text: "Hello.", isFinal: true, sentenceID: 1)
            first.userResized(.right, by: .zero, phase: .began)
            first.userResized(.right, by: CGSize(width: 120, height: 0), phase: .ended)
            let width = first.capsuleFrame.width
            first.orderOut(nil)
            #expect(preferences.captionPlacements[BubblePlacementStore.currentKey]?.userWidth == Double(width))
            let second = OverlayWindow()
            #expect(second.userWidth == width)
            second.show(text: "Hello again.", isFinal: true, sentenceID: 1)
            #expect(abs(second.capsuleFrame.width - width) < 0.5)
            second.resetPosition()
            #expect(preferences.captionPlacements.isEmpty && second.userWidth == nil)
            second.orderOut(nil)
        }
    }

    @Test("a click on an edge without moving keeps the automatic size")
    func clickIsNotAResize() {
        withIsolatedPreferences { preferences in
            var style = CaptionStyle()
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            defer { window.orderOut(nil) }
            window.show(text: "Hello.", isFinal: true, sentenceID: 1)
            let before = window.capsuleFrame
            window.userResized(.right, by: .zero, phase: .began)
            window.userResized(.right, by: CGSize(width: 1, height: 0), phase: .changed)
            window.userResized(.right, by: CGSize(width: 1, height: 1), phase: .ended)
            #expect(window.userWidth == nil && window.userHeight == nil)
            #expect(window.capsuleFrame == before)
            #expect(preferences.captionPlacements.isEmpty)
        }
    }

    @Test("a late label grows in within the reveal time and then stays")
    func lateLabelAnimates() {
        withIsolatedPreferences { _ in
            var style = CaptionStyle()
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            window.accessibilityOverride = BubbleAccessibility()
            defer { window.orderOut(nil) }
            window.show(text: "First.", isFinal: true, sentenceID: 1)
            window.showSpeaker(Self.speaker(1), overlapping: false, forSentenceID: 1)
            window.show(text: "Second.", isFinal: true, sentenceID: 2)
            window.showSpeaker(Self.speaker(2), overlapping: false, forSentenceID: 2)
            let first = window.rowViewsForTests[0]
            #expect(first.labelReveal < 1, "the label grows in")
            let grown = first.height(width: 400)
            RunLoop.main.run(until: Date().addingTimeInterval(Tokens.Bubble.labelRevealDuration + 0.15))
            #expect(first.labelReveal == 1)
            #expect(first.height(width: 400) > grown)
            #expect(first.content.lead == .speaker(Self.speaker(1)))
            let rows = window.rowViewsForTests
            #expect(rows[1].frame.maxY <= window.historyStack.bounds.maxY + 0.5)
        }
    }

    @Test("a second voice labels the earlier turn late, once; labels never change after")
    func lateLabel() {
        withIsolatedPreferences { _ in
            var style = CaptionStyle()
            style.hidden = false
            CaptionStyle.current = style
            let window = OverlayWindow()
            window.accessibilityOverride = BubbleAccessibility(reduceMotion: true)
            defer { window.orderOut(nil) }
            window.show(text: "First.", isFinal: true, sentenceID: 1)
            window.showSpeaker(Self.speaker(1), overlapping: false, forSentenceID: 1)
            #expect(window.rowViewsForTests[0].content.lead == nil, "one voice: no names")
            window.show(text: "Second.", isFinal: true, sentenceID: 2)
            window.showSpeaker(Self.speaker(2), overlapping: false, forSentenceID: 2)
            let rows = window.rowViewsForTests
            #expect(rows[0].content.lead == .speaker(Self.speaker(1)))
            #expect(rows[1].content.lead == .speaker(Self.speaker(2)))
            #expect(rows.allSatisfy { $0.labelReveal == 1 }, "Reduce Motion: no growth")
            window.showSpeaker(Self.speaker(3), overlapping: false, forSentenceID: 1)
            #expect(window.rowViewsForTests[0].content.lead == .speaker(Self.speaker(1)), "a label never changes")
        }
    }
}
