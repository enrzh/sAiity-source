import AppKit
import Testing

@testable import Syllivra

/// The Background setting: how much of the bubble's container is drawn, and
/// everything that must not change when it is 0 (text strength, hit testing,
/// click-through, the controls).
@MainActor
@Suite struct BubbleBackgroundTests {
    private static let looks = BubbleStylePreset.allCases
    /// 0, 0.05 … 1, exact.
    private static let sweep: [Double] = (0...20).map { Double($0) / 20 }

    private func style(_ preset: BubbleStylePreset, _ opacity: Double) -> CaptionStyle {
        var style = preset.applying(to: CaptionStyle())
        style.backgroundOpacity = opacity
        return style
    }

    // MARK: Storage

    @Test("a style saved before the setting existed decodes with the full background")
    func decodesOldStyle() throws {
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CaptionStyle())) as! [String: Any]
        old.removeValue(forKey: "backgroundOpacity")
        old["glassStyle"] = CaptionStyle.liquidGlass
        old["lineGap"] = 9
        let decoded = try JSONDecoder().decode(CaptionStyle.self,
                                               from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.backgroundOpacity == 1)
        #expect(decoded.glassStyle == CaptionStyle.liquidGlass, "the rest of the style survives")
        #expect(decoded.lineGap == 9)
    }

    @Test("stored values are clamped to 0…1; a wrong type reads as the full background")
    func clampsStoredValue() throws {
        func decode(_ value: Any) throws -> CaptionStyle {
            var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CaptionStyle())) as! [String: Any]
            json["backgroundOpacity"] = value
            json["lineGap"] = 11
            return try JSONDecoder().decode(CaptionStyle.self, from: JSONSerialization.data(withJSONObject: json))
        }
        #expect(try decode(-0.5).backgroundOpacity == 0)
        #expect(try decode(7).backgroundOpacity == 1)
        #expect(try decode(0.4).backgroundOpacity == 0.4)
        let damaged = try decode("half")
        #expect(damaged.backgroundOpacity == 1)
        #expect(damaged.lineGap == 11, "a damaged field does not discard the style")
        #expect(CaptionStyle.clampedBackgroundOpacity(.nan) == 1)
        #expect(CaptionStyle.clampedBackgroundOpacity(-.infinity) == 1)
        // An out-of-range value set in code is clamped where it is drawn.
        var style = CaptionStyle()
        style.backgroundOpacity = -3
        #expect(BubbleBackdrop(style: style).opacity == 0)
    }

    @Test("the setting persists under captionStyle, survives a look change, and Reset resets it")
    func persistsAndResets() throws {
        try withIsolatedPreferences { preferences in
            var style = CaptionStyle()
            style.backgroundOpacity = 0.37
            preferences.captionStyle = style
            let stored = try #require(preferences.defaults.data(forKey: "captionStyle"))
            let json = try JSONSerialization.jsonObject(with: stored) as! [String: Any]
            #expect(json["backgroundOpacity"] as? Double == 0.37)
            #expect(Preferences(defaults: preferences.defaults).captionStyle.backgroundOpacity == 0.37)

            for preset in Self.looks {
                let switched = preset.applying(to: preferences.captionStyle)
                #expect(switched.backgroundOpacity == 0.37, "switching to \(preset) keeps the slider")
                #expect(switched.matchingPreset() == preset, "the slider is not part of the look")
            }
            // Reset Appearance assigns a fresh style.
            preferences.captionStyle = CaptionStyle()
            #expect(preferences.captionStyle.backgroundOpacity == 1)
        }
    }

    @Test("Reduce Transparency and Increase Contrast keep the full background")
    func systemSettingsWin() {
        for preset in Self.looks {
            let floating = style(preset, 0)
            #expect(floating.adjusted(reduceTransparency: false, increaseContrast: false).backgroundOpacity == 0)
            #expect(floating.adjusted(reduceTransparency: true, increaseContrast: false).backgroundOpacity == 1)
            #expect(floating.adjusted(reduceTransparency: false, increaseContrast: true).backgroundOpacity == 1)
        }
    }

    // MARK: What is drawn

    @Test("at 0 % no part of the container is drawn; at 100 % the look is unchanged")
    func backdropExtremes() {
        for preset in Self.looks {
            let none = BubbleBackdrop(style: style(preset, 0))
            #expect(none.materialAlpha == 0)
            #expect(none.scrimAlpha == 0)
            #expect(none.contentFillAlpha == Tokens.Bubble.hitFloorAlpha)
            #expect(none.contentFillAlpha > 0 && none.contentFillAlpha < 0.01, "invisible but not empty")
            #expect(none.hoverOutlineAlpha == 1)
            #expect(none.glyphOutlineAlpha == Tokens.Bubble.glyphOutlineAlpha)

            let full = BubbleBackdrop(style: style(preset, 1))
            let scrim = BubbleLegibility.scrim(for: preset.glassStyle)?.alphaComponent ?? 0
            #expect(full.materialAlpha == 1)
            #expect(full.scrimAlpha == scrim)
            #expect(full.contentFillAlpha == scrim, "100 % fills exactly today's scrim")
            #expect(full.hoverOutlineAlpha == 0)
            #expect(full.controlBackingAlpha == 0)
            #expect(full.glyphOutlineAlpha == 0)
        }
    }

    @Test("the real surface at 0 %: material, glass, tint and scrim at zero, content at full strength")
    func surfaceAtZero() {
        for preset in Self.looks {
            let frame = NSRect(x: 0, y: 0, width: 480, height: 140)
            let content = BubbleContentView(frame: frame)
            let surface = BubbleSurfaceView(contentView: content)
            surface.frame = frame

            surface.apply(style: style(preset, 0))
            #expect(surface.visual.alphaValue == 0, "\(preset)")
            #expect(surface.liquid.alphaValue == 0, "\(preset)")
            #expect(content.superview === surface, "content sits above the faded material")
            #expect(surface.liquid.contentView == nil)
            #expect(content.alphaValue == 1 && !content.isHidden)
            #expect(surface.contentAttachedForTests)
            #expect(content.backdrop.scrimAlpha == 0)
            #expect(surface.hitTest(NSPoint(x: frame.midX, y: frame.midY)) != nil)

            surface.apply(style: style(preset, 0.5))
            #expect(surface.visual.alphaValue == 0.5)
            #expect(surface.liquid.alphaValue == 0.5)

            // Back to 100 %: the hierarchy the look has always used.
            surface.apply(style: style(preset, 1))
            #expect(surface.visual.alphaValue == 1 && surface.liquid.alphaValue == 1)
            if preset == .liquidGlass {
                #expect(surface.liquid.contentView === content)
            } else {
                #expect(content.superview === surface.visual)
            }
            #expect(surface.contentAttachedForTests)
            // Forcing the solid surface (the system's answer) keeps the background.
            surface.apply(style: style(preset, 0), forceSolid: true)
            #expect(surface.renderedBackdrop.isFull)
            #expect(surface.visual.alphaValue == 1)
        }
    }

    @Test("the live bubble at 0 %: no window shadow, caption text keeps its alpha and gets the outline")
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
            #expect(window.surface.renderedBackdrop.materialAlpha == 0)
            let fields = Self.captionFields(in: window.historyStack)
            #expect(fields.count >= 2)
            for field in fields where !field.isHidden {
                #expect(field.alphaValue == 1, "text alpha does not follow the background")
                #expect(field.outlineAlpha == Tokens.Bubble.glyphOutlineAlpha)
                #expect(!field.outlineView.isHidden && field.outlineView.frame == field.frame)
                #expect(field.shadow != nil)
            }
            // The slider moving back to 100 % takes the outline away again.
            var full = floating
            full.backgroundOpacity = 1
            preferences.captionStyle = full
            window.applyStyle(full)
            for field in Self.captionFields(in: window.historyStack) {
                #expect(field.outlineAlpha == 0)
                #expect(field.outlineView.isHidden, "at 100 % the label draws alone, as before")
            }
        }
    }

    private static func captionFields(in view: NSView) -> [CaptionTextField] {
        view.subviews.flatMap { sub -> [CaptionTextField] in
            (sub as? CaptionTextField).map { [$0] } ?? captionFields(in: sub)
        }
    }

    // MARK: Legibility

    @Test("the halo grows monotonically as the background fades; 100 % keeps today's shadow")
    func haloMonotonic() {
        for preset in Self.looks {
            var previous: (strength: CGFloat, outline: CGFloat, alpha: CGFloat, blur: CGFloat)?
            // From the full background down to none: every measure only grows.
            for opacity in Self.sweep.reversed() {
                let backdrop = BubbleBackdrop(style: style(preset, opacity))
                let shadow = BubbleLegibility.textShadow(for: preset.glassStyle, backgroundOpacity: opacity)
                let current = (backdrop.floatStrength, backdrop.glyphOutlineAlpha,
                               shadow?.shadowColor?.alphaComponent ?? 0, shadow?.shadowBlurRadius ?? 0)
                if let previous {
                    #expect(current.0 >= previous.strength, "\(preset) at \(opacity)")
                    #expect(current.1 >= previous.outline, "\(preset) at \(opacity)")
                    #expect(current.2 >= previous.alpha - 1e-9, "\(preset) at \(opacity)")
                    #expect(current.3 >= previous.blur - 1e-9, "\(preset) at \(opacity)")
                }
                previous = current
            }
        }
        // 100 %: exactly the shadow every look had before the setting.
        #expect(BubbleLegibility.textShadow(for: CaptionStyle.solidGlass, backgroundOpacity: 1) == nil)
        let glass = try? #require(BubbleLegibility.textShadow(for: CaptionStyle.regularGlass, backgroundOpacity: 1))
        #expect(glass?.shadowColor?.alphaComponent == 0.55)
        #expect(glass?.shadowBlurRadius == 3)
        #expect(glass?.shadowOffset == NSSize(width: 0, height: -1))
    }

    @Test("both lines keep 3:1 over a white picture at every background value, every look")
    func contrastAcrossTheSlider() {
        for preset in Self.looks {
            for opacity in Self.sweep {
                let s = style(preset, opacity)
                let background = BubbleLegibility.worstCaseBackground(for: s)
                let original = BubbleLegibility.contrast(s.original.color, background)
                let translation = BubbleLegibility.contrast(s.translation.color, background)
                #expect(original >= 3, "\(preset) at \(opacity): original \(original)")
                #expect(translation >= 3, "\(preset) at \(opacity): translation \(translation)")
            }
            // No background at all is the case the halo exists for.
            let floating = style(preset, 0)
            let background = BubbleLegibility.worstCaseBackground(for: floating)
            #expect(BubbleLegibility.contrast(floating.original.color, background) >= 3)
            #expect(BubbleLegibility.contrast(floating.translation.color, background) >= 3)
        }
    }

    @Test("the glyph outline is really drawn: dark pixels border white text over white")
    func outlineIsDrawn() throws {
        func darkPixels(outline: CGFloat) -> Int {
            let field = CaptionTextField(labelWithString: "Floating HHH")
            field.font = .systemFont(ofSize: 30, weight: .semibold)
            field.textColor = .white
            field.outlineAlpha = outline
            field.sizeToFit()
            let stage = WhiteView(frame: field.frame.insetBy(dx: -8, dy: -8))
            field.frame.origin = NSPoint(x: 8, y: 8)
            stage.addSubview(field.outlineView)
            stage.addSubview(field)
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(stage.bounds.width),
                                       pixelsHigh: Int(stage.bounds.height), bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            stage.cacheDisplay(in: stage.bounds, to: rep)
            var count = 0
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    if let c = rep.colorAt(x: x, y: y), c.brightnessComponent < 0.35 { count += 1 }
                }
            }
            return count
        }
        #expect(darkPixels(outline: 0) == 0, "white on white: nothing to see without the outline")
        #expect(darkPixels(outline: Tokens.Bubble.glyphOutlineAlpha) > 200)
    }

    private final class WhiteView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.white.setFill()
            bounds.fill()
        }
    }

    // MARK: Still there at 0 %

    /// Points across the bubble: corners and edges (the resize band), the
    /// control strip, the text area.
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
                let host = try #require(window.surface.content as? BubbleContentView)
                let bounds = host.bounds
                #expect(bounds.width > 100 && bounds.height > 100, "the bubble keeps its frame")

                let points = Self.probePoints(in: bounds)
                verdicts[opacity] = points.map { host.isInteractive(at: $0) }
                // The tracking area that drives hover is there, and fires while
                // the window is click-through. (AppKit installs it on its next
                // pass; ask for that pass now.)
                host.updateTrackingAreas()
                #expect(host.trackingAreas.contains { $0.options.contains(.activeAlways) })
                // Every point of the bubble hit-tests to the bubble.
                for p in points {
                    #expect(window.surface.hitTest(host.convert(p, to: window.surface.superview)) != nil,
                            "\(p) at \(opacity)")
                }
                // The window flag the real pointer drives, through the real handler.
                var flags: [Bool] = []
                for p in points {
                    try mouseMoved(to: p, in: host)
                    flags.append(window.ignoresMouseEvents)
                }
                ignores[opacity] = flags

                let strip = NSPoint(x: bounds.midX, y: bounds.maxY - Tokens.Bubble.controlStripHeight / 2)
                let text = NSPoint(x: bounds.midX, y: bounds.midY - 10)
                #expect(host.isInteractive(at: strip), "the strip can always be dragged")
                #expect(host.isInteractive(at: text) == !clickThrough,
                        "clicks on the text pass through exactly when the preference says so")
                #expect(host.isInteractive(at: NSPoint(x: 2, y: bounds.midY)), "the resize band is live")
            }
            #expect(verdicts[0] == verdicts[1])
            #expect(ignores[0] == ignores[1])
        }
    }

    @Test("at 0 % the bubble paints an invisible but non-zero fill everywhere, so the window keeps its region")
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
            let host = try #require(window.surface.content as? BubbleContentView)
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try #require(rep.bitmapData)
            let bytes = rep.bitsPerPixel / 8
            var minAlpha = 255, maxAlpha = 0
            // Inside the rounded corners: every pixel.
            let inset = Int(Tokens.Radius.bubble * CGFloat(rep.pixelsWide) / max(rep.size.width, 1))
            for y in inset..<(rep.pixelsHigh - inset) {
                for x in inset..<(rep.pixelsWide - inset) {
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
            surface.apply(style: style)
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
        for preset in Self.looks {
            let model = BubblePreviewModel(style: style(preset, 0.3), translating: true)
            #expect(model.backgroundOpacity == 0.3)
            #expect(abs(model.materialOpacity - 0.3) < 1e-9)
            let scrim = Double(BubbleLegibility.scrim(for: preset.glassStyle)?.alphaComponent ?? 0)
            #expect(abs(model.scrimOpacity - scrim * 0.3) < 1e-9)
            #expect(model.outlineOpacity > 0)
            #expect(model.showsShadow)

            let none = BubblePreviewModel(style: style(preset, 0), translating: true)
            #expect(none.materialOpacity == 0 && none.scrimOpacity == 0)
            #expect(none.outlineOpacity == Double(Tokens.Bubble.glyphOutlineAlpha))

            let system = BubblePreviewModel(style: style(preset, 0), translating: true, reduceTransparency: true)
            #expect(system.backgroundOpacity == 1)
            #expect(system.outlineOpacity == 0)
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
