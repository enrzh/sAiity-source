import AppKit
import Foundation

extension Notification.Name {
    static let syllivraCaptionStyleChanged = Notification.Name("SyllivraCaptionStyleChanged")
    static let syllivraCaptionPreview = Notification.Name("SyllivraCaptionPreview")
}

/// How one line of text is drawn. The original caption and the translation each
/// get their own, because they are read differently: the original is glanced at
/// to follow along, the translation is what a non-speaker actually reads.
///
/// Previously the translation was hardcoded to 24 pt teal with no control at
/// all, so someone reading the translation who enlarged "Caption size" made the
/// line they were *not* reading bigger.
struct TextStyle: Equatable, Codable, Sendable {
    var fontSize: Double
    /// NSFont weight, as a raw value: -0.4 … 0.6 in practice.
    var weight: Double
    /// sRGB hex, six digits. Not optional — text always has a colour.
    var colorHex: String
    var opacity: Double
    /// Dimming applied while the engine may still revise this line. Only the
    /// original is ever volatile, but keeping the field symmetric means the two
    /// roles can share one editor.
    var volatileOpacity: Double
    var maxLines: Int

    static let original = TextStyle(fontSize: 30, weight: 0.3, colorHex: "FFFFFF",
                                    opacity: 1.0, volatileOpacity: 0.72, maxLines: 4)
    static let translation = TextStyle(fontSize: 26, weight: 0.0, colorHex: "CFEFFF",
                                       opacity: 1.0, volatileOpacity: 1.0, maxLines: 4)

    /// The translation's size relative to the original's, kept when the text
    /// size changes: the line read second is a step smaller.
    static let translationScale = 26.0 / 30.0

    var color: NSColor { CaptionStyle.color(fromHex: colorHex) ?? .white }
    var font: NSFont { .systemFont(ofSize: fontSize, weight: .init(weight)) }

    private static let fittedFontCache: NSCache<NSString, NSFont> = {
        let cache = NSCache<NSString, NSFont>()
        cache.countLimit = 512
        return cache
    }()

    /// Keep the selected size for short text, but shrink long spans until the
    /// configured line budget is usable. The setting is a starting size; the
    /// per-line fit keeps long captions inside the bubble without changing the
    /// user's chosen scale.
    func fittedFont(for text: String, width: CGFloat, minimumSize: CGFloat,
                    maxLines: Int) -> NSFont {
        let baseSize = max(minimumSize, fontSize)
        guard !text.isEmpty, width > 1, maxLines > 0 else {
            return .systemFont(ofSize: baseSize, weight: .init(weight))
        }

        // Width changes during an edge drag should not create a new entry for
        // every fractional point. Conservative rounding keeps wrapping
        // correct while limiting cache churn.
        let cacheWidth = max(1, floor(width / 4) * 4)
        let key = "\(fontSize)|\(weight)|\(minimumSize)|\(maxLines)|\(cacheWidth)|\(text)" as NSString
        if let cached = Self.fittedFontCache.object(forKey: key) {
            return cached
        }

        // Binary search for the largest point size that still fits the line
        // budget. Stepping down one point at a time cost up to 36 text
        // measurements per cache miss, on the main actor, up to twice per
        // caption; the fit predicate is monotonic in the point size, so ~5
        // measurements find the same answer. Whole points only, so the result
        // is still a size the user can recognise from the settings slider.
        let minimum = max(1, Int(minimumSize.rounded()))
        let maximum = max(minimum, Int(baseSize.rounded()))
        var low = minimum
        var high = maximum
        while low < high {
            let mid = (low + high + 1) / 2
            if Self.fits(text: text, width: cacheWidth, maxLines: maxLines,
                          pointSize: CGFloat(mid), weight: weight) {
                low = mid
            } else {
                high = mid - 1
            }
        }

        let fitted = NSFont.systemFont(ofSize: CGFloat(low), weight: .init(weight))
        Self.fittedFontCache.setObject(fitted, forKey: key)
        return fitted
    }

    private static func fits(text: String, width: CGFloat, maxLines: Int,
                             pointSize: CGFloat, weight: Double) -> Bool {
        let candidate = NSFont.systemFont(ofSize: pointSize, weight: .init(weight))
        let rect = (text as NSString).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: candidate])
        let lineHeight = candidate.ascender - candidate.descender + candidate.leading
        let lineCount = max(1, Int(ceil(rect.height / max(1, lineHeight))))
        return lineCount <= maxLines
    }

    /// Avoid a one-point grow/shrink oscillation while a live caption is still
    /// being revised. Shrinking is never delayed when the current size no
    /// longer fits the line budget.
    func stabilizedFont(for text: String, width: CGFloat, minimumSize: CGFloat,
                        maxLines: Int, previousPointSize: CGFloat?) -> NSFont {
        let candidate = fittedFont(for: text, width: width,
                                   minimumSize: minimumSize, maxLines: maxLines)
        guard let previousPointSize,
              candidate.pointSize > previousPointSize,
              candidate.pointSize - previousPointSize < 2 else {
            return candidate
        }
        return .systemFont(ofSize: previousPointSize, weight: .init(weight))
    }
}

/// How the caption bubble looks. Persisted, and applied live — changing a value
/// in the window updates the bubble immediately rather than on next launch,
/// because you cannot judge caption legibility from a settings form.
struct CaptionStyle: Equatable, Codable, Sendable {

    // MARK: Text, per role
    var original: TextStyle = .original
    var translation: TextStyle = .translation
    /// Gap between the original line and the translation under it.
    var lineGap: Double = 6

    // MARK: The bubble
    var cornerRadius: Double = 22
    static let regularGlass = 0
    static let clearGlass = 1
    static let solidGlass = 2
    static let liquidGlass = 3
    var glassStyle: Int = regularGlass // regular, clear, solid, or Liquid Glass
    var tintHex: String = ""           // empty = untinted glass
    /// How much of the bubble's own surface is drawn, 0…1, for every look:
    /// 1 is the look as designed; lower values fade its material, blur,
    /// glass, tint and scrim together, and 0 leaves no visible container,
    /// only the text floating over the picture. The window keeps its frame
    /// and stays interactive at every value (see `BubbleBackdrop`).
    var backgroundOpacity: Double = 1

    /// Stored values are clamped, and anything that is not a number reads as
    /// the full background, so a damaged preference never hides the bubble.
    static func clampedBackgroundOpacity(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 1
    }

    var backgroundIsTransparent: Bool {
        get { glassStyle != Self.solidGlass }
        set {
            if !newValue { glassStyle = Self.solidGlass }
            else if glassStyle == Self.solidGlass { glassStyle = Self.regularGlass }
        }
    }

    /// Width as a fraction of the screen's usable width.
    ///
    /// The bubble's width is a SETTING, deliberately, not a measurement. Sizing
    /// it to its text meant every caption — and every translation arriving a
    /// moment later — resized and re-centred the window. A subtitle bubble whose
    /// width tracks its content cannot help but jitter.
    var widthFraction: Double = 0.62
    /// How much space to leave between the bubble and the screen edge. Applies
    /// to the automatic width and to how far the bubble may be pushed.
    var screenMargin: Double = 24
    /// Maximum height of the bubble's scrollable subtitle history, in points.
    var maxHeight: Double = 260
    /// When false, the subtitle bubble keeps the width chosen by dragging an edge.
    var autoResize: Bool = true

    var showTranslation: Bool = true
    var hidden: Bool = false           // hide the bubble without stopping capture

    private enum CodingKeys: String, CodingKey {
        case original, translation, lineGap, cornerRadius, glassStyle, tintHex, backgroundOpacity
        case widthFraction, screenMargin, maxHeight, autoResize, showTranslation, hidden
    }

    init() {
        original = .original
        translation = .translation
        lineGap = 6
        cornerRadius = 22
        glassStyle = 0
        tintHex = ""
        backgroundOpacity = 1
        widthFraction = 0.62
        screenMargin = 24
        maxHeight = 260
        autoResize = true
        showTranslation = true
        hidden = false
    }

    /// Decode older preferences without discarding the complete style just
    /// because the height setting did not exist in that version.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        original = try c.decodeIfPresent(TextStyle.self, forKey: .original) ?? .original
        translation = try c.decodeIfPresent(TextStyle.self, forKey: .translation) ?? .translation
        lineGap = try c.decodeIfPresent(Double.self, forKey: .lineGap) ?? 6
        cornerRadius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? 22
        glassStyle = try c.decodeIfPresent(Int.self, forKey: .glassStyle) ?? 0
        tintHex = try c.decodeIfPresent(String.self, forKey: .tintHex) ?? ""
        // Added after the first release: a style saved without it keeps the
        // full background it was saved with. A value of the wrong type reads
        // as the default rather than discarding the whole style.
        backgroundOpacity = Self.clampedBackgroundOpacity(
            (try? c.decodeIfPresent(Double.self, forKey: .backgroundOpacity)) ?? 1)
        widthFraction = try c.decodeIfPresent(Double.self, forKey: .widthFraction) ?? 0.62
        screenMargin = try c.decodeIfPresent(Double.self, forKey: .screenMargin) ?? 24
        maxHeight = try c.decodeIfPresent(Double.self, forKey: .maxHeight) ?? 260
        autoResize = try c.decodeIfPresent(Bool.self, forKey: .autoResize) ?? true
        showTranslation = try c.decodeIfPresent(Bool.self, forKey: .showTranslation) ?? true
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
    }

    /// The style in effect. Stored, cached and broadcast by `Preferences`.
    static var current: CaptionStyle {
        get { Preferences.shared.captionStyle }
        set { Preferences.shared.captionStyle = newValue }
    }

    static func color(fromHex hex: String) -> NSColor? {
        guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255,
                       green: CGFloat((v >> 8) & 0xFF) / 255,
                       blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    static func hex(from color: NSColor) -> String {
        guard let c = color.usingColorSpace(.sRGB) else { return "FFFFFF" }
        return String(format: "%02X%02X%02X",
                      Int(round(c.redComponent * 255)),
                      Int(round(c.greenComponent * 255)),
                      Int(round(c.blueComponent * 255)))
    }

    var tintColor: NSColor? {
        tintHex.isEmpty ? nil : Self.color(fromHex: tintHex)
    }

    static let longPreviewOriginal =
        "Das ist eine längere Vorschau, and now we switch to English so the automatic font sizing can be checked. 你好，继续测试。"
    static let longPreviewTranslation =
        "This is a longer preview that checks wrapping, translation spacing, and mixed-script readability."
}

/// The bubble's looks. Each is a different *surface*, chosen for where the
/// captions are read; none of them changes the text size, which is a setting
/// of its own. Earlier versions offered Minimal, Readable and a clear
/// material as well: Minimal and Readable were the standard surface with
/// other text sizes, and the clear material was unreadable over bright video.
enum BubbleStylePreset: String, CaseIterable, Hashable, Sendable {
    /// Frosted dark glass. The default.
    case balanced
    /// An opaque black box with yellow translations: the broadcast subtitle
    /// look, and the most legible over any picture.
    case solid
    /// macOS Liquid Glass, with a scrim and a text shadow so white text stays
    /// readable over bright pictures.
    case liquidGlass

    var title: String {
        switch self {
        case .balanced: String(localized: "Standard")
        case .solid: String(localized: "Solid")
        case .liquidGlass: String(localized: "Glass")
        }
    }

    /// One line saying what the look is for, shown under the picker.
    var summary: String {
        switch self {
        case .balanced: String(localized: "Frosted dark glass. Works over most pictures.")
        case .solid: String(localized: "An opaque box. The most legible over bright or busy pictures.")
        case .liquidGlass: String(localized: "Liquid Glass that lets the picture show through.")
        }
    }

    /// A preset name as earlier versions knew it, mapped to the nearest look
    /// this version offers. Nil only for something that was never a preset.
    init?(resolving raw: String) {
        if let preset = Self(rawValue: raw) {
            self = preset
            return
        }
        switch raw {
        case "minimal", "readable", "regular": self = .balanced
        case "clear": self = .liquidGlass
        default: return nil
        }
    }

    var glassStyle: Int {
        switch self {
        case .balanced: CaptionStyle.regularGlass
        case .solid: CaptionStyle.solidGlass
        case .liquidGlass: CaptionStyle.liquidGlass
        }
    }

    var originalColorHex: String { "FFFFFF" }

    var translationColorHex: String {
        switch self {
        case .solid: "FFE27A"
        case .balanced, .liquidGlass: TextStyle.translation.colorHex
        }
    }

    /// Presets change the surface and the colours, never behaviour and never
    /// the text size: the size has its own slider, and a visual choice must
    /// not hide the bubble, change translation or disable drag sizing.
    func applying(to style: CaptionStyle) -> CaptionStyle {
        var result = style
        result.glassStyle = glassStyle
        result.tintHex = ""
        result.cornerRadius = Double(Tokens.Radius.bubble)
        result.original.colorHex = originalColorHex
        result.original.weight = TextStyle.original.weight
        result.original.opacity = TextStyle.original.opacity
        result.original.volatileOpacity = TextStyle.original.volatileOpacity
        result.translation.colorHex = translationColorHex
        result.translation.weight = TextStyle.translation.weight
        result.translation.opacity = TextStyle.translation.opacity
        result.translation.volatileOpacity = TextStyle.translation.volatileOpacity
        return result
    }
}

extension CaptionStyle {
    /// The look this style is drawn as, for the picker. Every stored style
    /// resolves to one, including those saved with a preset or material this
    /// version no longer offers, so the picker never shows a blank.
    var preset: BubbleStylePreset {
        switch glassStyle {
        case CaptionStyle.solidGlass: .solid
        case CaptionStyle.liquidGlass, CaptionStyle.clearGlass: .liquidGlass
        default: .balanced
        }
    }

    /// The preset whose look this style has exactly, or nil once colours or
    /// weights were edited by hand. Text size never counts.
    func matchingPreset() -> BubbleStylePreset? {
        let candidate = preset.applying(to: self)
        return hasSameAppearance(as: candidate) ? preset : nil
    }

    private func hasSameAppearance(as other: CaptionStyle) -> Bool {
        original == other.original
            && translation == other.translation
            && cornerRadius == other.cornerRadius
            && glassStyle == other.glassStyle
            && tintHex == other.tintHex
    }

    /// Text size for both lines, which change together. The translation keeps
    /// the default ratio to the original so the pair keeps its hierarchy.
    func withTextSize(_ size: Double) -> CaptionStyle {
        var result = self
        let size = size.rounded()
        result.original.fontSize = size
        result.translation.fontSize = (size * TextStyle.translationScale).rounded()
        return result
    }

    /// The style as the system accessibility settings allow it to be drawn. A
    /// user who set Reduce Transparency system-wide has answered the glass
    /// question for every app; Increase Contrast lifts weights and every dim.
    func adjusted(reduceTransparency: Bool, increaseContrast: Bool) -> CaptionStyle {
        var st = self
        if reduceTransparency || increaseContrast {
            st.glassStyle = CaptionStyle.solidGlass
            // The same answer covers the Background slider: the system
            // setting asks for an opaque backing, so the bubble keeps it.
            st.backgroundOpacity = 1
        }
        if increaseContrast {
            st.original.weight = max(st.original.weight, 0.3)
            st.translation.weight = max(st.translation.weight, 0.3)
            st.original.opacity = 1.0
            st.translation.opacity = 1.0
            // The volatile dim says "the engine may still revise this", but
            // 0.72-alpha text on glass is exactly the legibility loss the
            // setting exists to forbid. Contrast wins over the hint.
            st.original.volatileOpacity = 1.0
            st.translation.volatileOpacity = 1.0
        }
        return st
    }
}

/// How much of the bubble's container is drawn for a style, and what keeps
/// the text readable as it fades. One value, read by the live bubble, the
/// settings preview, the tests and the snapshot harness, so there is no second
/// formula anywhere.
///
/// Everything the container is made of (material, blur, glass, tint, solid
/// fill, scrim) scales with `backgroundOpacity`; the text never does. The
/// window itself is never faded or hidden: at 0 it keeps its frame, its
/// tracking area and its accessibility elements, and the content view still
/// paints `hitFloorAlpha` so the window server treats the region as part of
/// the window (a fully transparent pixel can fall through to the app below).
struct BubbleBackdrop: Equatable {
    /// The stored setting after the system accessibility settings and the
    /// clamp: 0…1.
    let opacity: Double
    let glassStyle: Int

    init(style: CaptionStyle) {
        opacity = CaptionStyle.clampedBackgroundOpacity(style.backgroundOpacity)
        glassStyle = style.glassStyle
    }

    var isFull: Bool { opacity >= 1 }

    /// Alpha of the material views (blur, glass, solid fill and tint, and the
    /// glass edge they draw). 1 is today's look; 0 draws nothing.
    var materialAlpha: CGFloat { CGFloat(opacity) }

    /// The dark scrim under the text on the translucent looks, faded with the
    /// material. None on the solid look, whose fill is already dark.
    var scrimAlpha: CGFloat {
        (BubbleLegibility.scrim(for: glassStyle)?.alphaComponent ?? 0) * CGFloat(opacity)
    }

    /// What the content view fills its rounded rect with: the scrim, but never
    /// less than the invisible hit floor once the container fades. At 1 it is
    /// exactly today's scrim (nothing on the solid look).
    var contentFillAlpha: CGFloat {
        isFull ? scrimAlpha : max(scrimAlpha, Tokens.Bubble.hitFloorAlpha)
    }

    /// 0 with the full background, 1 with none. Drives the glyph halo and the
    /// small backings behind the controls. Grows faster than the background
    /// fades (1 − o²), so the halo is already strong mid-slider, where a
    /// half-faded scrim alone would not hold the contrast floor.
    var floatStrength: CGFloat {
        let o = CGFloat(opacity)
        return 1 - o * o
    }

    /// Peak alpha of the faint outline shown while the pointer is over the
    /// bubble or it is being moved or resized. None at the full background,
    /// whose edge is visible anyway.
    var hoverOutlineAlpha: CGFloat { 1 - CGFloat(opacity) }

    /// Alpha of the dark backing behind each hover control and the status
    /// pills, so they stay visible when the container is not.
    var controlBackingAlpha: CGFloat { Tokens.Bubble.controlBackingAlpha * (1 - CGFloat(opacity)) }

    /// Alpha of the dark outline drawn around the glyphs.
    var glyphOutlineAlpha: CGFloat { Tokens.Bubble.glyphOutlineAlpha * floatStrength }
}

/// What keeps caption text readable whatever is playing underneath.
///
/// Translucent surfaces show the picture through, so their worst case is a
/// white frame. Each gets a dark scrim strong enough that white text keeps at
/// least 3:1 over white (the WCAG minimum for text of caption size) and a
/// soft shadow on the letters; the solid surface needs neither. As the
/// Background setting fades the surface, a dark outline around the glyphs
/// takes over (`BubbleBackdrop.floatStrength`), so the floor holds at every
/// value down to no background at all.
enum BubbleLegibility {
    /// Black, drawn under the text on translucent surfaces.
    static func scrim(for glassStyle: Int) -> NSColor? {
        switch glassStyle {
        case CaptionStyle.solidGlass: nil
        default: NSColor(white: 0, alpha: 0.5)
        }
    }

    static func textShadow(for glassStyle: Int) -> NSShadow? {
        textShadow(for: glassStyle, backgroundOpacity: 1)
    }

    /// The soft shadow on the letters. At the full background it is today's
    /// (none on the solid look); as the background fades it widens and
    /// darkens into a halo around the glyph outline.
    static func textShadow(for glassStyle: Int, backgroundOpacity: Double) -> NSShadow? {
        var style = CaptionStyle()
        style.glassStyle = glassStyle
        style.backgroundOpacity = backgroundOpacity
        let strength = BubbleBackdrop(style: style).floatStrength
        let solid = glassStyle == CaptionStyle.solidGlass
        guard !solid || strength > 0 else { return nil }
        // The resting shadow each look starts from at the full background.
        let baseAlpha: CGFloat = solid ? 0 : 0.55
        let baseBlur: CGFloat = solid ? 0 : 3
        let baseOffset: CGFloat = solid ? 0 : -1
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0, alpha: baseAlpha + (Tokens.Bubble.haloShadowAlpha - baseAlpha) * strength)
        shadow.shadowOffset = NSSize(width: 0, height: baseOffset * (1 - strength))
        shadow.shadowBlurRadius = baseBlur + (Tokens.Bubble.haloShadowBlur - baseBlur) * strength
        return shadow
    }

    /// The surface the text sits on in the worst case: a white frame under
    /// whatever the container still draws (the solid fill, the scrim), with
    /// the glyph outline on top, since that outline is what borders every
    /// letter. At the full background this is exactly the scrim over white,
    /// or the opaque fill of the solid surface.
    static func worstCaseBackground(for style: CaptionStyle) -> NSColor {
        let backdrop = BubbleBackdrop(style: style)
        var color = (r: CGFloat(1), g: CGFloat(1), b: CGFloat(1))
        func over(_ top: NSColor, alpha: CGFloat) {
            guard alpha > 0, let c = top.usingColorSpace(.sRGB) else { return }
            color = (c.redComponent * alpha + color.r * (1 - alpha),
                     c.greenComponent * alpha + color.g * (1 - alpha),
                     c.blueComponent * alpha + color.b * (1 - alpha))
        }
        if style.glassStyle == CaptionStyle.solidGlass {
            over(style.tintColor ?? NSColor(white: 0.06, alpha: 1), alpha: backdrop.materialAlpha)
        }
        over(.black, alpha: backdrop.scrimAlpha)
        over(.black, alpha: backdrop.glyphOutlineAlpha)
        return NSColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: 1)
    }

    /// WCAG relative luminance of an opaque sRGB colour.
    static func luminance(_ color: NSColor) -> Double {
        guard let c = color.usingColorSpace(.sRGB) else { return 0 }
        func linear(_ v: CGFloat) -> Double {
            let v = Double(v)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent)
            + 0.0722 * linear(c.blueComponent)
    }

    static func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}
