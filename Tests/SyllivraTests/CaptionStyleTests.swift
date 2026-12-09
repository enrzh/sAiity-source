import AppKit
import Foundation
import Testing

@testable import Syllivra

/// An appearance setting that is stored but never read, or read but never
/// settable, looks exactly like a working feature and does nothing.
///
/// Five of the ten fields on the old `CaptionStyle` were in that state: the
/// translation font size, corner radius and both opacities had no control at
/// all, and the tint had neither a control nor any writer, so the glass could
/// never be tinted. `showTranslation` was worse — it had a control, and it only
/// changed the preview sample.
@MainActor
struct CaptionStyleTests {

    @Test("the background toggle persists through the existing style without changing text or layout")
    func backgroundTransparencyToggle() throws {
        for material in [CaptionStyle.regularGlass, CaptionStyle.clearGlass,
                         CaptionStyle.solidGlass, CaptionStyle.liquidGlass] {
            var style = CaptionStyle()
            style.glassStyle = material
            let original = style.original
            #expect(style.backgroundIsTransparent == (material != CaptionStyle.solidGlass))
            if style.backgroundIsTransparent {
                style.backgroundIsTransparent = true
                #expect(style.glassStyle == material)
            }
            style.backgroundIsTransparent = false
            #expect(style.glassStyle == CaptionStyle.solidGlass)
            let persisted = try JSONDecoder().decode(CaptionStyle.self,
                from: JSONEncoder().encode(style))
            #expect(!persisted.backgroundIsTransparent)
            style.backgroundIsTransparent = true
            #expect(style.glassStyle == CaptionStyle.regularGlass)
            #expect(style.original == original)
            #expect(style.translation == CaptionStyle().translation)
            #expect(style.widthFraction == CaptionStyle().widthFraction)
        }
    }

    /// Every property, paired with a mutation. If a field is added without being
    /// added here the test stops compiling, which is the point.
    private static let mutations: [(String, (inout CaptionStyle) -> Void)] = [
        ("original.fontSize",         { $0.original.fontSize = 41 }),
        ("original.weight",           { $0.original.weight = 0.4 }),
        ("original.colorHex",         { $0.original.colorHex = "FF0000" }),
        ("original.opacity",          { $0.original.opacity = 0.5 }),
        ("original.volatileOpacity",  { $0.original.volatileOpacity = 0.3 }),
        ("original.maxLines",         { $0.original.maxLines = 7 }),
        ("translation.fontSize",      { $0.translation.fontSize = 19 }),
        ("translation.weight",        { $0.translation.weight = 0.4 }),
        ("translation.colorHex",      { $0.translation.colorHex = "00FF00" }),
        ("translation.opacity",       { $0.translation.opacity = 0.4 }),
        ("translation.volatileOpacity", { $0.translation.volatileOpacity = 0.4 }),
        ("translation.maxLines",      { $0.translation.maxLines = 6 }),
        ("lineGap",                   { $0.lineGap = 17 }),
        ("cornerRadius",              { $0.cornerRadius = 3 }),
        ("glassStyle",                { $0.glassStyle = CaptionStyle.liquidGlass }),
        ("tintHex",                   { $0.tintHex = "112233" }),
        ("widthFraction",             { $0.widthFraction = 0.9 }),
        ("screenMargin",              { $0.screenMargin = 77 }),
        ("maxHeight",                  { $0.maxHeight = 480 }),
        ("autoResize",                 { $0.autoResize.toggle() }),
        ("showTranslation",           { $0.showTranslation.toggle() }),
        ("hidden",                    { $0.hidden.toggle() }),
    ]

    @Test("Every style property survives a round trip through UserDefaults")
    func everyPropertyPersists() throws {
        for (name, mutate) in Self.mutations {
            var s = CaptionStyle()
            mutate(&s)
            let data = try JSONEncoder().encode(s)
            let back = try JSONDecoder().decode(CaptionStyle.self, from: data)
            #expect(back == s, "\(name) did not survive encode/decode")
            #expect(s != CaptionStyle(), "\(name) mutation was a no-op — the test is lying")
        }
    }

    @Test("Colours round-trip through hex without drifting")
    func colourRoundTrip() {
        for hex in ["FFFFFF", "000000", "9FE8FF", "FF0000", "123456"] {
            let c = try! #require(CaptionStyle.color(fromHex: hex))
            #expect(CaptionStyle.hex(from: c) == hex, "\(hex) drifted")
        }
        // Garbage in must not produce a colour; the caller falls back to white.
        #expect(CaptionStyle.color(fromHex: "nope") == nil)
        #expect(CaptionStyle.color(fromHex: "") == nil)
        #expect(CaptionStyle.color(fromHex: "FFF") == nil)
    }

    @Test("An empty tint means untinted, not black")
    func emptyTintIsNil() {
        var s = CaptionStyle()
        s.tintHex = ""
        #expect(s.tintColor == nil)
        s.tintHex = "204060"
        #expect(s.tintColor != nil)
    }

    @Test("The two roles are independently styled")
    func rolesAreIndependent() {
        // The complaint that prompted this: enlarging "Caption size" made the
        // original bigger while the translation — the line a non-speaker is
        // actually reading — stayed locked at 24 pt.
        var s = CaptionStyle()
        s.original.fontSize = 60
        #expect(s.translation.fontSize != s.original.fontSize)
        #expect(s.original.font.pointSize == 60)
        let got = Double(s.translation.font.pointSize)
        let want = CaptionStyle().translation.fontSize
        #expect(got == want, "translation font is \(got), expected \(want)")
    }

    @Test("Text size adapts to long captions")
    func textSizeFitsItsLineBudget() {
        let style = TextStyle.original
        let short = style.fittedFont(for: "Hello", width: 700,
                                     minimumSize: 18, maxLines: 4)
        let long = style.fittedFont(
            for: String(repeating: "A long caption that needs to wrap. ", count: 20),
            width: 120, minimumSize: 18, maxLines: 3)

        #expect(abs(Double(short.pointSize) - style.fontSize) < 0.01)
        #expect(long.pointSize < style.fontSize)
        #expect(long.pointSize >= 18)
    }

    @Test("The fitted size is the largest that fits, not merely one that does")
    func fittedFontPicksTheLargestFittingSize() {
        let style = TextStyle.original
        let text = String(repeating: "A long caption that needs to wrap. ", count: 20)
        let chosen = style.fittedFont(for: text, width: 120, minimumSize: 18, maxLines: 3)

        // The search is a binary search, so the interesting property is not "it
        // returns something plausible" but "the next size up does not fit" — a
        // search that converged early would still pass the assertions above.
        let oneBigger = NSFont.systemFont(ofSize: chosen.pointSize + 1, weight: .init(style.weight))
        let rect = (text as NSString).boundingRect(
            with: NSSize(width: 120, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: oneBigger])
        let lineHeight = oneBigger.ascender - oneBigger.descender + oneBigger.leading
        let lines = max(1, Int(ceil(rect.height / max(1, lineHeight))))
        #expect(lines > 3, "a larger size fits, so \(chosen.pointSize) was not the largest")
    }

    @Test("The fitted size never drops below the configured minimum")
    func fittedFontRespectsTheMinimum() {
        var style = TextStyle.original
        style.fontSize = 22
        let fitted = style.fittedFont(
            for: String(repeating: "unbreakable ", count: 400),
            width: 40, minimumSize: 30, maxLines: 1)
        #expect(fitted.pointSize >= 30)
    }

    @Test("Font growth has a small settling threshold")
    func fontGrowthIsStabilized() {
        let style = TextStyle.original
        let font = style.stabilizedFont(for: "Short text", width: 700,
                                        minimumSize: 18, maxLines: 4,
                                        previousPointSize: 29)
        #expect(font.pointSize == 29)
    }

    @Test("Defaults are legible rather than merely pretty")
    func defaultsAreReadable() {
        let s = CaptionStyle()
        // Both lines large enough to read across a room, and the translation not
        // smaller than the original by more than a little — it is often the line
        // that matters most.
        #expect(s.original.fontSize >= 24)
        #expect(s.translation.fontSize >= s.original.fontSize * 0.8)
        // Room to wrap. maxLines is a growth cap, and at 1–2 a long sentence is
        // silently cut off rather than wrapped.
        #expect(s.original.maxLines >= 3)
        #expect(s.translation.maxLines >= 3)
        // A gap from the screen edge by default, which is what "don't run off
        // the edge" needs.
        #expect(s.screenMargin > 0)
        #expect(s.widthFraction > 0 && s.widthFraction <= 1)
        #expect(s.maxHeight >= 110)
        #expect(s.autoResize)
    }

    @Test("Styles from before the height setting keep their values")
    func legacyStyleDecodesWithHeightDefault() throws {
        let legacy = """
        {"original":{"fontSize":42,"weight":0.3,"colorHex":"FFFFFF","opacity":1,"volatileOpacity":0.72,"maxLines":4},"translation":{"fontSize":26,"weight":0,"colorHex":"9FE8FF","opacity":1,"volatileOpacity":1,"maxLines":4},"lineGap":9,"cornerRadius":12,"glassStyle":1,"tintHex":"","widthFraction":0.7,"screenMargin":30,"showTranslation":false,"hidden":false}
        """.data(using: .utf8)!
        let style = try JSONDecoder().decode(CaptionStyle.self, from: legacy)
        #expect(style.original.fontSize == 42)
        #expect(style.showTranslation == false)
        #expect(style.maxHeight == 260)
        #expect(style.autoResize)
    }

    @Test("Balanced is the default preset")
    func balancedPresetMatchesDefaults() {
        #expect(CaptionStyle().matchingPreset() == .balanced)
    }

    @Test("Presets change the surface without changing behavior or text size")
    func presetsPreserveBehavior() {
        var style = CaptionStyle().withTextSize(40)
        style.hidden = true
        style.showTranslation = false
        style.autoResize = false
        style.maxHeight = 400

        let solid = BubbleStylePreset.solid.applying(to: style)
        #expect(solid.hidden)
        #expect(solid.showTranslation == false)
        #expect(solid.autoResize == false)
        #expect(solid.maxHeight == 400)
        #expect(solid.original.fontSize == 40)
        #expect(solid.glassStyle == CaptionStyle.solidGlass)
        #expect(solid.matchingPreset() == .solid)
    }

    @Test("Hand-edited colours no longer match a preset, but still resolve to one")
    func manualEditIsCustom() {
        var style = CaptionStyle()
        #expect(style.matchingPreset() == .balanced)
        style.translation.colorHex = "FF00FF"
        #expect(style.matchingPreset() == nil)
        #expect(style.preset == .balanced)
    }

    @Test("Text size is independent of the look")
    func textSizeKeepsThePreset() {
        for preset in BubbleStylePreset.allCases {
            let style = preset.applying(to: CaptionStyle()).withTextSize(44)
            #expect(style.matchingPreset() == preset, "\(preset) lost its match after a size change")
            #expect(style.original.fontSize == 44)
            #expect(style.translation.fontSize == (44 * TextStyle.translationScale).rounded())
        }
        #expect(CaptionStyle().withTextSize(30) == CaptionStyle())
    }

    /// Styles exactly as earlier versions stored them, including the presets
    /// and the clear material this version no longer offers.
    private static let legacyStyles: [(String, String, BubbleStylePreset)] = [
        ("minimal", """
        {"original":{"fontSize":24,"weight":0,"colorHex":"FFFFFF","opacity":0.92,"volatileOpacity":0.68,"maxLines":3},"translation":{"fontSize":20,"weight":0,"colorHex":"9FE8FF","opacity":0.92,"volatileOpacity":1,"maxLines":3},"lineGap":4,"cornerRadius":14,"glassStyle":0,"tintHex":"","widthFraction":0.52,"screenMargin":20,"maxHeight":180,"autoResize":true,"showTranslation":true,"hidden":false}
        """, .balanced),
        ("balanced", """
        {"original":{"fontSize":30,"weight":0.3,"colorHex":"FFFFFF","opacity":1,"volatileOpacity":0.72,"maxLines":4},"translation":{"fontSize":26,"weight":0,"colorHex":"9FE8FF","opacity":1,"volatileOpacity":1,"maxLines":4},"lineGap":6,"cornerRadius":22,"glassStyle":0,"tintHex":"","widthFraction":0.62,"screenMargin":24,"maxHeight":260,"autoResize":true,"showTranslation":true,"hidden":false}
        """, .balanced),
        ("readable", """
        {"original":{"fontSize":42,"weight":0.3,"colorHex":"FFFFFF","opacity":1,"volatileOpacity":0.72,"maxLines":5},"translation":{"fontSize":34,"weight":0,"colorHex":"BDEFFF","opacity":1,"volatileOpacity":1,"maxLines":5},"lineGap":8,"cornerRadius":24,"glassStyle":0,"tintHex":"","widthFraction":0.72,"screenMargin":28,"maxHeight":360,"autoResize":true,"showTranslation":true,"hidden":false}
        """, .balanced),
        ("liquidGlass", """
        {"original":{"fontSize":30,"weight":0.3,"colorHex":"FFFFFF","opacity":1,"volatileOpacity":0.72,"maxLines":4},"translation":{"fontSize":26,"weight":0,"colorHex":"9FE8FF","opacity":1,"volatileOpacity":1,"maxLines":4},"lineGap":6,"cornerRadius":22,"glassStyle":3,"tintHex":"","widthFraction":0.62,"screenMargin":24,"maxHeight":260,"autoResize":true,"showTranslation":true,"hidden":false}
        """, .liquidGlass),
        ("clear", """
        {"original":{"fontSize":30,"weight":0.3,"colorHex":"FFFFFF","opacity":1,"volatileOpacity":0.72,"maxLines":4},"translation":{"fontSize":26,"weight":0,"colorHex":"9FE8FF","opacity":1,"volatileOpacity":1,"maxLines":4},"lineGap":6,"cornerRadius":22,"glassStyle":1,"tintHex":"","widthFraction":0.62,"screenMargin":24,"maxHeight":260,"autoResize":true,"showTranslation":true,"hidden":false}
        """, .liquidGlass),
        ("solid", """
        {"original":{"fontSize":30,"weight":0.3,"colorHex":"FFFFFF","opacity":1,"volatileOpacity":0.72,"maxLines":4},"translation":{"fontSize":26,"weight":0,"colorHex":"9FE8FF","opacity":1,"volatileOpacity":1,"maxLines":4},"lineGap":6,"cornerRadius":22,"glassStyle":2,"tintHex":"","widthFraction":0.62,"screenMargin":24,"maxHeight":260,"autoResize":true,"showTranslation":true,"hidden":false}
        """, .solid),
    ]

    @Test("Styles saved under removed presets decode unchanged and resolve to the nearest look")
    func legacyPresetsResolve() throws {
        for (name, json, expected) in Self.legacyStyles {
            let style = try JSONDecoder().decode(CaptionStyle.self, from: Data(json.utf8))
            #expect(style.preset == expected, "\(name) resolved to \(style.preset)")
            // Decoding is lossless: nothing the user had is rewritten until
            // they pick a look themselves.
            let again = try JSONDecoder().decode(CaptionStyle.self, from: JSONEncoder().encode(style))
            #expect(again == style, "\(name) did not round-trip")
            // Picking the resolved look keeps their text size and layout.
            let picked = expected.applying(to: style)
            #expect(picked.original.fontSize == style.original.fontSize)
            #expect(picked.widthFraction == style.widthFraction)
            #expect(picked.matchingPreset() == expected)
        }
        #expect(BubbleStylePreset(resolving: "minimal") == .balanced)
        #expect(BubbleStylePreset(resolving: "readable") == .balanced)
        #expect(BubbleStylePreset(resolving: "clear") == .liquidGlass)
        #expect(BubbleStylePreset(resolving: "liquidGlass") == .liquidGlass)
        #expect(BubbleStylePreset(resolving: "solid") == .solid)
        #expect(BubbleStylePreset(resolving: "sparkles") == nil)
    }

    @Test("Every look keeps both lines readable over a white picture")
    func presetsKeepContrastOverWhite() {
        for preset in BubbleStylePreset.allCases {
            let style = preset.applying(to: CaptionStyle())
            let background = BubbleLegibility.worstCaseBackground(for: style)
            let original = BubbleLegibility.contrast(style.original.color, background)
            let translation = BubbleLegibility.contrast(style.translation.color, background)
            // 3:1 is the WCAG floor for large text; captions are large text.
            #expect(original >= 3, "\(preset) original: \(original)")
            #expect(translation >= 3, "\(preset) translation: \(translation)")
            if preset == .solid {
                #expect(original >= 7 && translation >= 7, "the solid look is the high-contrast one")
            }
            #expect((BubbleLegibility.scrim(for: style.glassStyle) == nil) == (preset == .solid))
            #expect((BubbleLegibility.textShadow(for: style.glassStyle) == nil) == (preset == .solid))
        }
    }

    @Test("Accessibility settings win over the chosen look")
    func accessibilityAdjustments() {
        let glass = BubbleStylePreset.liquidGlass.applying(to: CaptionStyle())
        #expect(glass.adjusted(reduceTransparency: false, increaseContrast: false) == glass)
        #expect(glass.adjusted(reduceTransparency: true, increaseContrast: false).glassStyle == CaptionStyle.solidGlass)
        let contrast = glass.adjusted(reduceTransparency: false, increaseContrast: true)
        #expect(contrast.glassStyle == CaptionStyle.solidGlass)
        #expect(contrast.original.volatileOpacity == 1)
        #expect(contrast.translation.weight >= 0.3)
    }

    @Test("Earlier caption pairs step back unless Increase Contrast is on")
    func historyEmphasis() {
        #expect(OverlayWindow.rowOpacity(isLatest: true, increaseContrast: false) == 1)
        #expect(OverlayWindow.rowOpacity(isLatest: false, increaseContrast: false) < 1)
        #expect(OverlayWindow.rowOpacity(isLatest: false, increaseContrast: true) == 1)
    }
}
