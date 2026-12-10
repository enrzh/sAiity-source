import AppKit
import Testing

@testable import Syllivra

/// The Background setting: how much of the bubble's container is drawn, and
/// everything that must not change when it is 0 (text strength, hit testing,
/// click-through, the header).
@MainActor
@Suite struct BubbleBackgroundTests {
    /// The surfaces the setting fades: the plain capsule, with the blur, and
    /// the light appearance.
    private static let looks: [(String, (inout CaptionStyle) -> Void)] = [
        ("dark", { _ in }),
        ("blur", { $0.blurBehind = true }),
        ("light", { $0.appearance = .light }),
    ]
    /// 0, 0.05 … 1, exact.
    private static let sweep: [Double] = (0...20).map { Double($0) / 20 }

    private func style(_ look: (inout CaptionStyle) -> Void, _ opacity: Double) -> CaptionStyle {
        var style = CaptionStyle()
        look(&style)
        style.backgroundOpacity = opacity
        return style
    }

    // MARK: Storage

    @Test("a style saved before the setting existed decodes with the full background")
    func decodesOldStyle() throws {
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CaptionStyle())) as! [String: Any]
        old.removeValue(forKey: "backgroundOpacity")
        old["maxHeight"] = 333
        let decoded = try JSONDecoder().decode(CaptionStyle.self,
                                               from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.backgroundOpacity == 1)
        #expect(decoded.maxHeight == 333, "the rest of the style survives")
    }

    @Test("stored values are clamped to 0…1; a wrong type reads as the full background")
    func clampsStoredValue() throws {
        func decode(_ value: Any) throws -> CaptionStyle {
            var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CaptionStyle())) as! [String: Any]
            json["backgroundOpacity"] = value
            json["maxHeight"] = 311
            return try JSONDecoder().decode(CaptionStyle.self, from: JSONSerialization.data(withJSONObject: json))
        }
        #expect(try decode(-0.5).backgroundOpacity == 0)
        #expect(try decode(7).backgroundOpacity == 1)
        #expect(try decode(0.4).backgroundOpacity == 0.4)
        let damaged = try decode("half")
        #expect(damaged.backgroundOpacity == 1)
        #expect(damaged.maxHeight == 311, "a damaged field does not discard the style")
        #expect(CaptionStyle.clampedBackgroundOpacity(.nan) == 1)
        #expect(CaptionStyle.clampedBackgroundOpacity(-.infinity) == 1)
        var style = CaptionStyle()
        style.backgroundOpacity = -3
        #expect(BubbleBackdrop(style: style).opacity == 0)
    }

    @Test("the setting persists under captionStyle, survives appearance and blur changes, and Reset resets it")
    func persistsAndResets() throws {
        try withIsolatedPreferences { preferences in
            var style = CaptionStyle()
            style.backgroundOpacity = 0.37
            preferences.captionStyle = style
            let stored = try #require(preferences.defaults.data(forKey: "captionStyle"))
            let json = try JSONSerialization.jsonObject(with: stored) as! [String: Any]
            #expect(json["backgroundOpacity"] as? Double == 0.37)
            #expect(Preferences(defaults: preferences.defaults).captionStyle.backgroundOpacity == 0.37)
            for (name, look) in Self.looks {
                var switched = preferences.captionStyle
                look(&switched)
                #expect(switched.backgroundOpacity == 0.37, "\(name) keeps the slider")
            }
            preferences.captionStyle = CaptionStyle()
            #expect(preferences.captionStyle.backgroundOpacity == 1)
        }
    }

    // MARK: What is drawn

    @Test("at 0 % no part of the container is drawn; at 100 % the capsule is opaque")
    func backdropExtremes() {
        for (name, look) in Self.looks {
            let none = BubbleBackdrop(style: style(look, 0))
            #expect(none.surfaceAlpha == 0 && none.blurAlpha == 0 && none.chromeAlpha == 0, "\(name)")
            #expect(none.fillAlpha == Tokens.Bubble.hitFloorAlpha)
            #expect(none.fillAlpha > 0 && none.fillAlpha < 0.01, "invisible but not empty")
            #expect(none.hoverOutlineAlpha == 1)
            #expect(none.glyphOutlineAlpha == Tokens.Bubble.glyphOutlineAlpha)

            let full = BubbleBackdrop(style: style(look, 1))
            #expect(full.chromeAlpha == 1)
            #expect(full.surfaceAlpha == (full.blur ? Tokens.Bubble.blurredSurfaceAlpha : 1), "\(name)")
            #expect(full.blurAlpha == (full.blur ? 1 : 0))
            #expect(full.hoverOutlineAlpha == 0 && full.controlBackingAlpha == 0 && full.glyphOutlineAlpha == 0)
        }
    }

    @Test("the real surface at 0 %: blur at zero, content at full strength and still hit-testable")
    func surfaceAtZero() {
        for (name, look) in Self.looks {
            let frame = NSRect(x: 0, y: 0, width: 480, height: 140)
            let content = BubbleContentView(frame: frame)
            let surface = BubbleSurfaceView(contentView: content)
            surface.frame = frame
            surface.apply(style: style(look, 0), accessibility: BubbleAccessibility())
            #expect(!surface.blurShownForTests, "\(name)")
            #expect(content.alphaValue == 1 && !content.isHidden)
            #expect(surface.contentAttachedForTests)
            #expect(content.backdrop.surfaceAlpha == 0)
            #expect(surface.hitTest(NSPoint(x: frame.midX, y: frame.midY)) != nil)
            surface.apply(style: style(look, 0.5), accessibility: BubbleAccessibility())
            #expect(surface.blur.alphaValue == (content.backdrop.blur ? 0.5 : 0))
            surface.apply(style: style(look, 0), accessibility: BubbleAccessibility(increaseContrast: true))
            #expect(surface.backdrop.isFull && !surface.blurShownForTests, "the system's answer keeps the background")
        }
    }

    @Test("the live bubble at 0 %: no window shadow; rows keep full strength and draw the outline")
    func liveBubbleAtZero() throws {
        try withIsolatedPreferences { preferences in
            var floating = CaptionStyle()
            floating.backgroundOpacity = 0
            floating.hidden = false
            preferences.captionStyle = floating
            let window = OverlayWindow()
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            window.showHistory([CaptionHistoryEntry(sentenceID: 1, original: "Floating text.", translation: "Schwebender Text.")])
            #expect(!window.hasShadow)
            #expect(window.surface.backdrop.surfaceAlpha == 0)
            let row = try #require(window.rowViewsForTests.first)
            #expect(row.alphaValue == 1, "text alpha does not follow the background")
            #expect(window.ink.backdrop.glyphOutlineAlpha == Tokens.Bubble.glyphOutlineAlpha)
            var full = floating
            full.backgroundOpacity = 1
            preferences.captionStyle = full
            window.applyStyle()
            #expect(window.ink.backdrop.glyphOutlineAlpha == 0)
        }
    }

    // MARK: Legibility

    @Test("the halo grows monotonically as the background fades; 100 % has none")
    func haloMonotonic() {
        for (name, look) in Self.looks {
            var previous: (strength: CGFloat, outline: CGFloat, alpha: CGFloat, blur: CGFloat)?
            for opacity in Self.sweep.reversed() {
                let backdrop = BubbleBackdrop(style: style(look, opacity))
                let shadow = BubbleLegibility.textShadow(for: backdrop)
                let current = (backdrop.floatStrength, backdrop.glyphOutlineAlpha,
                               shadow?.shadowColor?.alphaComponent ?? 0, shadow?.shadowBlurRadius ?? 0)
                if let previous {
                    #expect(current.0 >= previous.strength, "\(name) at \(opacity)")
                    #expect(current.1 >= previous.outline, "\(name) at \(opacity)")
                    #expect(current.2 >= previous.alpha - 1e-9, "\(name) at \(opacity)")
                    #expect(current.3 >= previous.blur - 1e-9, "\(name) at \(opacity)")
                }
                previous = current
            }
            #expect(BubbleLegibility.textShadow(for: BubbleBackdrop(style: style(look, 1))) == nil)
        }
    }

    /// Dark pixels in a row of white text drawn over white.
    private func darkPixels(_ opacity: Double) throws -> Int {
        var style = CaptionStyle()
        style.backgroundOpacity = opacity
        let ink = BubbleInk(style: style, accessibility: BubbleAccessibility())
        let row = BubbleRowView(frame: .zero)
        row.textInset = BubbleContentView.haloRoom
        row.set(BubbleRowContent(original: "Floating HHH"), ink: ink)
        let height = row.height(width: 300)
        let stage = WhiteView(frame: NSRect(x: 0, y: 0, width: 300 + BubbleContentView.haloRoom * 2, height: height))
        row.frame = stage.bounds
        stage.addSubview(row)
        let rep = try #require(stage.bitmapImageRepForCachingDisplay(in: stage.bounds))
        stage.cacheDisplay(in: stage.bounds, to: rep)
        var count = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                if let c = rep.colorAt(x: x, y: y), c.brightnessComponent < 0.35 { count += 1 }
            }
        }
        return count
    }

    @Test("the glyph outline is really drawn: dark pixels border white text over white")
    func outlineIsDrawn() throws {
        #expect(try darkPixels(1) == 0, "white on white: nothing to see without the outline")
        #expect(try darkPixels(0) > 200)
    }

    private final class WhiteView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.white.setFill()
            bounds.fill()
        }
    }

    // MARK: Still there at 0 %

    /// Points across the window: corners and edges (the resize band), the
    /// header strip, the text area.
    private static func probePoints(in bounds: NSRect) -> [NSPoint] {
        let xs: [CGFloat] = [2, 12, bounds.width * 0.25, bounds.midX, bounds.width - 12, bounds.width - 2]
        let ys: [CGFloat] = [2, 12, bounds.height * 0.3, bounds.midY, bounds.height - 12, bounds.height - 2]
        return xs.flatMap { x in ys.map { NSPoint(x: x, y: $0) } }
    }

    private func mouseMoved(to point: NSPoint, in view: NSView) throws {
        let window = try #require(view.window)
        let event = try #require(NSEvent.mouseEvent(
            with: .mouseMoved, location: view.convert(point, to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0))
        view.mouseMoved(with: event)
    }

    @Test("hit testing, the drag region and click-through are the same at 0 % as at 100 %",
          arguments: [true, false])
    func hitTestingUnchanged(clickThrough: Bool) throws {
        try withIsolatedPreferences { preferences in
            preferences.captionClickThrough = clickThrough
            var verdicts: [Double: [Bool]] = [:]
            var ignores: [Double: [Bool]] = [:]
            for opacity in [1.0, 0.0] {
                var style = CaptionStyle()
                style.backgroundOpacity = opacity
                style.hidden = false
                preferences.captionStyle = style
                let window = OverlayWindow()
                defer { window.orderOut(nil); window.contentView = nil; window.close() }
                window.showHistory([CaptionHistoryEntry(sentenceID: 1, original: "Click through me.")])
                let host = window.host
                let bounds = host.bounds
                #expect(bounds.width > 100 && bounds.height > 80, "the bubble keeps its frame")

                let points = Self.probePoints(in: bounds)
                verdicts[opacity] = points.map { host.isInteractive(at: $0) }
                host.updateTrackingAreas()
                #expect(host.trackingAreas.contains { $0.options.contains(.activeAlways) })
                for p in points {
                    #expect(window.surface.hitTest(host.convert(p, to: window.surface.superview)) != nil,
                            "\(p) at \(opacity)")
                }
                var flags: [Bool] = []
                for p in points {
                    try mouseMoved(to: p, in: host)
                    flags.append(window.ignoresMouseEvents)
                }
                ignores[opacity] = flags

                let strip = NSPoint(x: bounds.midX, y: host.headerRect.midY)
                let text = NSPoint(x: bounds.midX, y: host.textRect.midY)
                #expect(host.isInteractive(at: strip), "the strip can always be dragged")
                #expect(host.isInteractive(at: text) == !clickThrough,
                        "clicks on the text pass through exactly when the preference says so")
                #expect(host.resizeZone(at: NSPoint(x: 2, y: bounds.midY)) == .left, "the resize band is live")
                #expect(host.isInteractive(at: NSPoint(x: 2, y: bounds.midY)))
            }
            #expect(verdicts[0] == verdicts[1])
            #expect(ignores[0] == ignores[1])
        }
    }

    @Test("at 0 % the bubble paints an invisible but non-zero fill everywhere, margin included")
    func invisibleFillKeepsRegion() throws {
        try withIsolatedPreferences { preferences in
            var style = CaptionStyle()
            style.backgroundOpacity = 0
            style.hidden = false
            preferences.captionStyle = style
            let window = OverlayWindow()
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            window.reveal()
            window.orderOut(nil)
            let host = window.host
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try #require(rep.bitmapData)
            let bytes = rep.bitsPerPixel / 8
            var minAlpha = 255, maxAlpha = 0
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    let a = Int(data[y * rep.bytesPerRow + x * bytes + 3])
                    minAlpha = min(minAlpha, a)
                    maxAlpha = max(maxAlpha, a)
                }
            }
            #expect(minAlpha >= 1, "a fully transparent pixel would let clicks fall through")
            #expect(maxAlpha <= 3, "nothing visible at rest")
        }
    }

    @Test("hover shows the outline only when the background is faded; leaving hides it")
    func hoverOutline() {
        for opacity in [0.0, 0.4, 1.0] {
            let content = BubbleContentView(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
            let surface = BubbleSurfaceView(contentView: content)
            var style = CaptionStyle()
            style.backgroundOpacity = opacity
            surface.apply(style: style, accessibility: BubbleAccessibility())
            #expect(content.hoverOutlineAlpha == 0, "at rest")
            content.setPointerInside(true, animated: false)
            #expect(content.showsHoverOutline)
            #expect(content.hoverOutlineAlpha == CGFloat(1 - opacity))
            content.setPointerInside(false, animated: false)
            #expect(content.hoverOutlineAlpha == 0)
        }
    }

    // MARK: Settings

    @Test("the settings preview reflects the value; accessibility settings show the full background")
    func previewReflectsValue() {
        for (_, look) in Self.looks {
            let model = BubblePreviewModel(style: style(look, 0.3), translating: true)
            #expect(model.ink.backdrop.opacity == 0.3)
            #expect(model.ink.backdrop.glyphOutlineAlpha > 0)
            let system = BubblePreviewModel(style: style(look, 0), translating: true, reduceTransparency: true)
            #expect(system.ink.backdrop.isFull)
            #expect(system.ink.backdrop.glyphOutlineAlpha == 0)
        }
    }

    @Test("the slider's strings exist in every shipped language")
    func sliderStrings() throws {
        let url = Snapshot.repoRoot.appendingPathComponent("Resources/Localizable.xcstrings")
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let strings = catalog["strings"] as! [String: Any]
        for key in ["Background", "%lld percent", "%lld%%",
                    "Lower it to let the text float over the picture. The bubble can still be moved and resized.",
                    "Reduce Transparency or Increase Contrast is on in System Settings, so the bubble keeps its background."] {
            let entry = try #require(strings[key] as? [String: Any], "\(key)")
            let localizations = try #require(entry["localizations"] as? [String: Any])
            for language in ["de", "fr", "es", "ja"] {
                let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
                #expect(unit?["state"] as? String == "translated", "\(key) in \(language)")
                let value = unit?["value"] as? String ?? ""
                #expect(value.isEmpty == false, "\(key) in \(language)")
            }
        }
    }
}
