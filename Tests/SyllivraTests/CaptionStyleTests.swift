import AppKit
import Foundation
import Testing

@testable import Syllivra

/// An appearance setting that is stored but never read, or read but never
/// settable, looks exactly like a working feature and does nothing. The style
/// holds only what the bubble's settings change; sizes and weights of the rows
/// are tokens.
@MainActor
struct CaptionStyleTests {

    /// Every property, paired with a mutation. If a field is added without being
    /// added here the test stops compiling, which is the point.
    private static let mutations: [(String, (inout CaptionStyle) -> Void)] = [
        ("textSize",          { $0.textSize = 41 }),
        ("translationTone",   { $0.translationTone = .amber }),
        ("appearance",        { $0.appearance = .light }),
        ("blurBehind",        { $0.blurBehind.toggle() }),
        ("backgroundOpacity", { $0.backgroundOpacity = 0.3 }),
        ("widthFraction",     { $0.widthFraction = 0.9 }),
        ("screenMargin",      { $0.screenMargin = 77 }),
        ("maxHeight",         { $0.maxHeight = 480 }),
        ("showTranslation",   { $0.showTranslation.toggle() }),
        ("hidden",            { $0.hidden.toggle() }),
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

    @Test("Defaults: the dark capsule at full background, 30 pt, muted translation")
    func defaults() {
        let s = CaptionStyle()
        #expect(s.appearance == .dark && !s.blurBehind && s.backgroundOpacity == 1)
        #expect(s.textSize == 30 && s.translationTone == .muted)
        #expect(s.translationSize < s.textSize && s.translationSize >= s.textSize * 0.8)
        #expect(s.screenMargin > 0)
        #expect(s.widthFraction > 0 && s.widthFraction <= 1)
        #expect(s.maxHeight >= 110)
    }

    @Test("Text size is clamped and rounded; it changes only the size")
    func textSize() {
        #expect(CaptionStyle().withTextSize(44.4).textSize == 44)
        #expect(CaptionStyle().withTextSize(4).textSize == CaptionStyle.textSizeRange.lowerBound)
        #expect(CaptionStyle().withTextSize(400).textSize == CaptionStyle.textSizeRange.upperBound)
        #expect(CaptionStyle().withTextSize(30) == CaptionStyle())
    }

    /// Styles exactly as earlier versions stored them: the three-looks
    /// versions' presets and the clear material before them.
    private static let legacyStyles: [(String, String, (CaptionStyle) -> Bool)] = [
        ("minimal", """
        {"original":{"fontSize":24,"weight":0,"colorHex":"FFFFFF","opacity":0.92,"volatileOpacity":0.68,"maxLines":3},"translation":{"fontSize":20,"weight":0,"colorHex":"9FE8FF","opacity":0.92,"volatileOpacity":1,"maxLines":3},"lineGap":4,"cornerRadius":14,"glassStyle":0,"tintHex":"","widthFraction":0.52,"screenMargin":20,"maxHeight":180,"autoResize":true,"showTranslation":true,"hidden":false}
        """, { $0.textSize == 24 && $0.blurBehind && $0.translationTone == .muted && $0.widthFraction == 0.52
               && $0.maxHeight == 180 }),
        ("liquidGlass", """
        {"original":{"fontSize":30,"weight":0.3,"colorHex":"FFFFFF","opacity":1,"volatileOpacity":0.72,"maxLines":4},"translation":{"fontSize":26,"weight":0,"colorHex":"9FE8FF","opacity":1,"volatileOpacity":1,"maxLines":4},"lineGap":6,"cornerRadius":22,"glassStyle":3,"tintHex":"","widthFraction":0.62,"screenMargin":24,"maxHeight":260,"autoResize":true,"showTranslation":true,"hidden":false,"backgroundOpacity":0.4}
        """, { $0.blurBehind && $0.backgroundOpacity == 0.4 && $0.appearance == .dark }),
        ("clear", """
        {"original":{"fontSize":30,"weight":0.3,"colorHex":"FFFFFF","opacity":1,"volatileOpacity":0.72,"maxLines":4},"translation":{"fontSize":26,"weight":0,"colorHex":"9FE8FF","opacity":1,"volatileOpacity":1,"maxLines":4},"lineGap":6,"cornerRadius":22,"glassStyle":1,"tintHex":"","widthFraction":0.62,"screenMargin":24,"maxHeight":260,"autoResize":true,"showTranslation":true,"hidden":false}
        """, { $0.blurBehind }),
        ("solid", """
        {"original":{"fontSize":42,"weight":0.3,"colorHex":"FFFFFF","opacity":1,"volatileOpacity":0.72,"maxLines":4},"translation":{"fontSize":36,"weight":0.3,"colorHex":"FFE27A","opacity":1,"volatileOpacity":1,"maxLines":4},"lineGap":6,"cornerRadius":22,"glassStyle":2,"tintHex":"","widthFraction":0.62,"screenMargin":24,"maxHeight":260,"autoResize":false,"showTranslation":false,"hidden":true}
        """, { !$0.blurBehind && $0.textSize == 42 && $0.translationTone == .amber && !$0.showTranslation && $0.hidden }),
        ("white translation", """
        {"original":{"fontSize":30},"translation":{"colorHex":"ffffff"},"glassStyle":2}
        """, { $0.translationTone == .base && $0.textSize == 30 }),
    ]

    @Test("Styles saved by earlier versions keep their size and behaviour and map to the nearest surface")
    func legacyStylesDecode() throws {
        for (name, json, check) in Self.legacyStyles {
            let style = try JSONDecoder().decode(CaptionStyle.self, from: Data(json.utf8))
            #expect(check(style), "\(name) decoded as \(style)")
            let again = try JSONDecoder().decode(CaptionStyle.self, from: JSONEncoder().encode(style))
            #expect(again == style, "\(name) did not round-trip")
        }
    }

    @Test("One damaged field falls back alone; the rest of the style survives")
    func damagedFieldsFallBack() throws {
        let json = """
        {"textSize":"big","translationTone":"rainbow","appearance":"light","blurBehind":true,"backgroundOpacity":"x","maxHeight":400}
        """
        let style = try JSONDecoder().decode(CaptionStyle.self, from: Data(json.utf8))
        #expect(style.textSize == 30 && style.translationTone == .muted && style.backgroundOpacity == 1)
        #expect(style.appearance == .light && style.blurBehind && style.maxHeight == 400)
        let empty = try JSONDecoder().decode(CaptionStyle.self, from: Data("{}".utf8))
        #expect(empty == CaptionStyle())
    }

    @Test("Reduce Transparency and Increase Contrast draw the full capsule without blur")
    func accessibilityAdjustments() {
        var style = CaptionStyle()
        style.blurBehind = true
        style.backgroundOpacity = 0.2
        #expect(style.adjusted(for: BubbleAccessibility()) == style)
        for a11y in [BubbleAccessibility(reduceTransparency: true), BubbleAccessibility(increaseContrast: true)] {
            let drawn = style.adjusted(for: a11y)
            #expect(drawn.backgroundOpacity == 1 && !drawn.blurBehind)
            #expect(drawn.textSize == style.textSize)
        }
        #expect(style.adjusted(for: BubbleAccessibility(reduceMotion: true)) == style)
    }

    @Test("Every tone, speaker hue and the overlap marker stay readable at every Background, both appearances")
    func contrastAtEveryBackground() {
        for appearance in BubbleAppearance.allCases {
            for contrast in [false, true] {
                let theme = Theme(dark: appearance == .dark, increasedContrast: contrast)
                for step in 0...10 {
                    var style = CaptionStyle()
                    style.appearance = appearance
                    style.backgroundOpacity = Double(step) / 10
                    let background = BubbleLegibility.worstCaseBackground(for: style, theme: theme)
                    let label = "\(appearance) \(step * 10)%\(contrast ? " IC" : "")"
                    // 3:1 is the WCAG floor for large text; captions are large text.
                    #expect(theme.textBase.contrast(on: background) >= 4.5, "\(label) original")
                    for tone in TranslationTone.allCases {
                        #expect(tone.color(theme).contrast(on: background) >= 3, "\(label) \(tone) \(tone.color(theme).contrast(on: background))")
                    }
                    let labelBackground = BubbleLegibility.worstCaseBackground(for: style, theme: theme, label: true)
                    for index in 0..<theme.speakerHues.count {
                        #expect(theme.speakerHue(index).contrast(on: labelBackground) >= 3, "\(label) hue \(index) \(theme.speakerHue(index).contrast(on: labelBackground))")
                    }
                    #expect(theme.textFaint.contrast(on: labelBackground) >= 2.5, "\(label) overlap marker")
                }
            }
        }
    }

    @Test("The halo grows as the background fades and is gone at the full background")
    func haloFollowsBackground() {
        var style = CaptionStyle()
        #expect(BubbleLegibility.textShadow(for: BubbleBackdrop(style: style)) == nil)
        style.backgroundOpacity = 0.5
        let half = BubbleLegibility.textShadow(for: BubbleBackdrop(style: style))
        style.backgroundOpacity = 0
        let none = BubbleLegibility.textShadow(for: BubbleBackdrop(style: style))
        #expect((half?.shadowBlurRadius ?? 0) > 0)
        #expect((none?.shadowBlurRadius ?? 0) > (half?.shadowBlurRadius ?? 0))
        style.appearance = .light
        let light = BubbleLegibility.textShadow(for: BubbleBackdrop(style: style))
        #expect(light?.shadowColor?.usingColorSpace(.sRGB)?.brightnessComponent ?? 0 > 0.9,
                "dark text on the light bubble gets a light halo")
    }

    @Test("Earlier caption rows step back unless Increase Contrast is on")
    func historyEmphasis() {
        let plain = BubbleInk(style: CaptionStyle(), accessibility: BubbleAccessibility())
        let contrast = BubbleInk(style: CaptionStyle(), accessibility: BubbleAccessibility(increaseContrast: true))
        #expect(plain.rowOpacity(isLatest: true) == 1)
        #expect(plain.rowOpacity(isLatest: false) < 1)
        #expect(contrast.rowOpacity(isLatest: false) == 1)
        #expect(contrast.volatileOpacity == 1)
        #expect(contrast.originalFont.pointSize == plain.originalFont.pointSize)
    }
}
