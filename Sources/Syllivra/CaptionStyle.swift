import AppKit
import Foundation

extension Notification.Name {
    static let syllivraCaptionStyleChanged = Notification.Name("SyllivraCaptionStyleChanged")
    static let syllivraCaptionPreview = Notification.Name("SyllivraCaptionPreview")
}

/// The bubble's appearance. Dark by default whatever the system uses, like
/// every floating capsule; Light is a choice, not a follower.
enum BubbleAppearance: String, Codable, CaseIterable, Sendable {
    case dark, light
}

/// The translation's colour, always a theme token so it reads in both
/// appearances. `muted` is the step down from the original's `text_base`.
enum TranslationTone: String, Codable, CaseIterable, Sendable {
    case muted, base, accent, amber

    func color(_ theme: Theme) -> KitColor {
        switch self {
        case .muted: theme.textMuted
        case .base: theme.textBase
        case .accent: theme.textAccent
        // The warning yellow reads on the dark capsule; on the light one the
        // palette's ochre is the amber that holds its contrast.
        case .amber: theme.isDark ? theme.warning.fg : theme.speakerHue(4)
        }
    }
}

/// How the caption bubble looks. Persisted, and applied live — changing a value
/// in the window updates the bubble immediately rather than on next launch,
/// because you cannot judge caption legibility from a settings form.
///
/// One surface, the kit's capsule. What varies is how much of it is drawn
/// (`backgroundOpacity`), whether the picture shows blurred behind it
/// (`blurBehind`), the appearance, the text size and the translation's tone.
/// Sizes and weights of the rows are tokens (`Tokens.Bubble`), never stored.
struct CaptionStyle: Equatable, Codable, Sendable {
    /// The original's point size; the translation is a step smaller.
    var textSize: Double = 30
    var translationTone: TranslationTone = .muted
    var appearance: BubbleAppearance = .dark
    /// A dark blur of whatever is behind the bubble, under a slightly
    /// translucent capsule.
    var blurBehind = false
    /// How much of the bubble's own surface is drawn, 0…1: 1 is the capsule
    /// as designed; lower values fade its fill, border, shadow and blur
    /// together, and 0 leaves no visible container, only the text floating
    /// over the picture. The window keeps its frame and stays interactive at
    /// every value (see `BubbleBackdrop`).
    var backgroundOpacity: Double = 1

    /// Automatic width as a fraction of the screen's usable width.
    ///
    /// The automatic width is a SETTING, deliberately, not a measurement.
    /// Sizing it to its text meant every caption — and every translation
    /// arriving a moment later — resized and re-centred the window.
    var widthFraction: Double = 0.62
    /// How much space to leave between the bubble and the screen edge. Applies
    /// to the automatic width and to how far the bubble may be pushed.
    var screenMargin: Double = 24
    /// The most an automatically sized bubble grows, in points. A height the
    /// user dragged replaces it.
    var maxHeight: Double = 260

    var showTranslation = true
    var hidden = false           // hide the bubble without stopping capture

    static let textSizeRange: ClosedRange<Double> = 16...54

    /// Stored values are clamped, and anything that is not a number reads as
    /// the full background, so a damaged preference never hides the bubble.
    static func clampedBackgroundOpacity(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 1
    }

    var translationSize: Double { (textSize * Double(Tokens.Bubble.translationScale)).rounded() }

    private enum CodingKeys: String, CodingKey {
        case textSize, translationTone, appearance, blurBehind, backgroundOpacity
        case widthFraction, screenMargin, maxHeight, showTranslation, hidden
        // Written by earlier versions, read once to keep what the user had.
        case original, translation, glassStyle
    }

    private struct LegacyText: Decodable {
        var fontSize: Double?
        var colorHex: String?
    }

    init() {}

    /// Tolerant: every field falls back to its default on its own, so one
    /// damaged or missing value never discards the rest. Styles saved by the
    /// versions with three looks keep their text size, and map to the nearest
    /// new surface: the glass and frosted looks to the blur, the solid look to
    /// the plain capsule, its yellow translations to the amber tone.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys) -> T? { (try? c.decodeIfPresent(T.self, forKey: key)) ?? nil }
        let legacyOriginal: LegacyText? = value(.original)
        let legacyTranslation: LegacyText? = value(.translation)
        let size = value(.textSize) ?? legacyOriginal?.fontSize ?? 30
        textSize = size.isFinite ? min(max(size, Self.textSizeRange.lowerBound), Self.textSizeRange.upperBound) : 30
        translationTone = value(.translationTone) ?? Self.tone(legacyHex: legacyTranslation?.colorHex)
        appearance = value(.appearance) ?? .dark
        let glass: Int? = value(.glassStyle)
        blurBehind = value(.blurBehind) ?? glass.map { $0 != 2 } ?? false
        backgroundOpacity = Self.clampedBackgroundOpacity(value(.backgroundOpacity) ?? 1)
        widthFraction = value(.widthFraction) ?? 0.62
        screenMargin = value(.screenMargin) ?? 24
        maxHeight = value(.maxHeight) ?? 260
        showTranslation = value(.showTranslation) ?? true
        hidden = value(.hidden) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(textSize, forKey: .textSize)
        try c.encode(translationTone, forKey: .translationTone)
        try c.encode(appearance, forKey: .appearance)
        try c.encode(blurBehind, forKey: .blurBehind)
        try c.encode(backgroundOpacity, forKey: .backgroundOpacity)
        try c.encode(widthFraction, forKey: .widthFraction)
        try c.encode(screenMargin, forKey: .screenMargin)
        try c.encode(maxHeight, forKey: .maxHeight)
        try c.encode(showTranslation, forKey: .showTranslation)
        try c.encode(hidden, forKey: .hidden)
    }

    /// The translation colour a style from the three-looks versions had: the
    /// solid look's yellow and a plain white keep their meaning; the default
    /// pale blue becomes the new default.
    private static func tone(legacyHex: String?) -> TranslationTone {
        switch legacyHex?.uppercased() {
        case "FFE27A": .amber
        case "FFFFFF": .base
        default: .muted
        }
    }

    /// The style in effect. Stored, cached and broadcast by `Preferences`.
    static var current: CaptionStyle {
        get { Preferences.shared.captionStyle }
        set { Preferences.shared.captionStyle = newValue }
    }

    /// Text size for both lines, which change together.
    func withTextSize(_ size: Double) -> CaptionStyle {
        var result = self
        result.textSize = min(max(size.rounded(), Self.textSizeRange.lowerBound), Self.textSizeRange.upperBound)
        return result
    }

    /// The style as the system accessibility settings allow it to be drawn. A
    /// user who set Reduce Transparency or Increase Contrast system-wide has
    /// asked for an opaque backing: the full capsule, no blur.
    func adjusted(for accessibility: BubbleAccessibility) -> CaptionStyle {
        guard accessibility.reduceTransparency || accessibility.increaseContrast else { return self }
        var st = self
        st.backgroundOpacity = 1
        st.blurBehind = false
        return st
    }

    static let longPreviewOriginal =
        "Das ist eine längere Vorschau, and now we switch to English so the line wrapping can be checked. 你好，继续测试。"
    static let longPreviewTranslation =
        "This is a longer preview that checks wrapping, translation spacing, and mixed-script readability."
}

/// The system accessibility settings the bubble defers to, as one value so a
/// test or a snapshot can draw any combination instead of simulating it.
struct BubbleAccessibility: Equatable, Sendable {
    var reduceTransparency = false
    var increaseContrast = false
    var reduceMotion = false

    static var system: BubbleAccessibility {
        let w = NSWorkspace.shared
        return BubbleAccessibility(reduceTransparency: w.accessibilityDisplayShouldReduceTransparency,
                                   increaseContrast: w.accessibilityDisplayShouldIncreaseContrast,
                                   reduceMotion: w.accessibilityDisplayShouldReduceMotion)
    }
}

/// How much of the bubble's container is drawn for a style, and what keeps
/// the text readable as it fades. One value, read by the live bubble, the
/// settings preview, the tests and the snapshot harness, so there is no second
/// formula anywhere.
///
/// Everything the container is made of (fill, hairline border, shadow, blur)
/// scales with `backgroundOpacity`; the text never does. The window itself is
/// never faded or hidden: at 0 it keeps its frame, its tracking area and its
/// accessibility elements, and still paints `hitFloorAlpha` everywhere, grab
/// band included, so the window server treats the region as part of the
/// window (a fully transparent pixel can fall through to the app below).
struct BubbleBackdrop: Equatable {
    /// The setting after the system accessibility settings and the clamp: 0…1.
    let opacity: Double
    let blur: Bool
    let dark: Bool

    init(style: CaptionStyle) {
        opacity = CaptionStyle.clampedBackgroundOpacity(style.backgroundOpacity)
        blur = style.blurBehind
        dark = style.appearance == .dark
    }

    var isFull: Bool { opacity >= 1 }

    /// Alpha of the capsule's `bg_base` fill. With the blur on it is a little
    /// translucent even at 100 %, so the material reads through it.
    var surfaceAlpha: CGFloat {
        CGFloat(opacity) * (blur ? Tokens.Bubble.blurredSurfaceAlpha : 1)
    }

    /// Alpha of the blur material; 0 without the blur.
    var blurAlpha: CGFloat { blur ? CGFloat(opacity) : 0 }

    /// The hairline border and the elevation fade with the container.
    var chromeAlpha: CGFloat { CGFloat(opacity) }

    /// What is painted under everything: the fill, but never less than the
    /// invisible hit floor.
    var fillAlpha: CGFloat { max(surfaceAlpha, Tokens.Bubble.hitFloorAlpha) }

    /// 0 with the full background, 1 with none. Drives the glyph halo and the
    /// backings behind the header. Grows faster than the background fades
    /// (1 − o²), so the halo is already strong mid-slider, where a half-faded
    /// fill alone would not hold the contrast floor.
    var floatStrength: CGFloat {
        let o = CGFloat(opacity)
        return 1 - o * o
    }

    /// Peak alpha of the faint outline shown while the pointer is over the
    /// bubble or it is being moved or resized. None at the full background,
    /// whose edge is visible anyway.
    var hoverOutlineAlpha: CGFloat { 1 - CGFloat(opacity) }

    /// Alpha of the `bg_base` backing behind the header's clusters, so they
    /// stay readable when the container is not.
    var controlBackingAlpha: CGFloat { Tokens.Bubble.controlBackingAlpha * (1 - CGFloat(opacity)) }

    /// Alpha of the outline drawn around the glyphs.
    var glyphOutlineAlpha: CGFloat { Tokens.Bubble.glyphOutlineAlpha * floatStrength }

    /// The speaker labels' outline: at full strength as soon as the
    /// container fades at all. The labels are small and coloured, so a
    /// half-strength halo does not carry them the way it carries the text.
    var labelOutlineAlpha: CGFloat { opacity < 1 ? Tokens.Bubble.glyphOutlineAlpha : 0 }
}

/// What keeps caption text readable whatever is playing underneath.
///
/// At the full background the capsule is opaque (or, with the blur, nearly
/// so) and the text needs nothing. As the Background setting fades it, a halo
/// and an outline around every glyph take over — dark around the dark
/// appearance's light text, light around the light appearance's dark text —
/// so the 3:1 floor holds at every value down to no background at all.
enum BubbleLegibility {
    /// The colour of the outline and the halo: the opposite of the ink.
    static func haloColor(dark: Bool) -> NSColor { dark ? .black : .white }

    /// The soft halo on the letters, or nil at the full background.
    static func textShadow(for backdrop: BubbleBackdrop) -> NSShadow? {
        let strength = backdrop.floatStrength
        guard strength > 0 else { return nil }
        let shadow = NSShadow()
        shadow.shadowColor = haloColor(dark: backdrop.dark)
            .withAlphaComponent(Tokens.Bubble.haloShadowAlpha * strength)
        shadow.shadowOffset = .zero
        shadow.shadowBlurRadius = Tokens.Bubble.haloShadowBlur * strength
        return shadow
    }

    /// The surface the text sits on in the worst case: the picture it is
    /// hardest to read against (white under light text, black under dark),
    /// under whatever the container still draws, with the glyph outline on
    /// top, since that outline is what borders every letter. The blur of a
    /// flat picture is the picture, so it adds nothing here.
    static func worstCaseBackground(for style: CaptionStyle, theme: Theme, label: Bool = false) -> KitColor {
        let backdrop = BubbleBackdrop(style: style)
        let picture = theme.isDark ? KitColor(0xffffff) : KitColor(0x000000)
        let halo = theme.isDark ? KitColor(0x000000) : KitColor(0xffffff)
        let outline = label ? backdrop.labelOutlineAlpha : backdrop.glyphOutlineAlpha
        return halo.opacity(Double(outline))
            .over(theme.bgBase.opacity(Double(backdrop.surfaceAlpha)).over(picture))
    }
}
