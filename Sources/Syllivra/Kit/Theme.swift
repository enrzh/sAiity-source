import AppKit
import SwiftUI

/// The kit's colours for one appearance: OpenCode's `v2-*` tokens (dark and
/// light), plus an Increase Contrast variant of each.
///
/// Use it everywhere the app paints a colour. SwiftUI views read
/// `@Environment(\.kitTheme)`, which follows the window's appearance and the
/// Increase Contrast setting; AppKit code calls `Theme(appearance:)` with the
/// view's `effectiveAppearance`, or `NSColor.kit(\.textBase)` for a colour that
/// re-resolves on its own. Every token is a `KitColor`, which is a SwiftUI
/// `ShapeStyle` (`.foregroundStyle(t.textMuted)`) and has `.nsColor`/`.color`.
/// Never write a colour literal outside this file.
struct Theme: Equatable, Sendable {
    let isDark: Bool
    let increasedContrast: Bool

    // Backgrounds
    let bgDeep: KitColor          // window and sidebar
    let bgBase: KitColor          // content panel, cards, capsules
    let layer01: KitColor
    let layer02: KitColor
    let layer03: KitColor
    let layer04: KitColor
    let bgInverse: KitColor
    let bgContrast: KitColor      // the contrast (primary) button
    let bgAccent: KitColor        // switch on, slider fill
    let buttonNeutral: KitColor   // the neutral (secondary) button
    // Text
    let textBase: KitColor
    let textMuted: KitColor
    let textFaint: KitColor
    let textAccent: KitColor
    let textContrast: KitColor    // on `bgContrast`
    // Icons
    let iconBase: KitColor
    let iconMuted: KitColor
    let iconFaint: KitColor
    // Borders
    let borderMuted: KitColor     // hairline dividers
    let borderBase: KitColor
    let borderStrong: KitColor
    let borderFocus: KitColor     // the keyboard focus ring
    // Overlays
    let hover: KitColor
    let pressed: KitColor
    let contrastHover: KitColor   // over `bgContrast`
    let contrastPressed: KitColor
    let scrim: KitColor
    // Controls
    let knob: KitColor
    let knobOn: KitColor
    // States
    let success: StateColors
    let danger: StateColors
    let warning: StateColors
    let info: StateColors
    /// Ember step 9: the brand mark only.
    let brand: KitColor

    struct StateColors: Equatable, Sendable {
        let bg: KitColor
        let fg: KitColor
        let border: KitColor
    }

    /// The speaker hues (scale step 11), in the order turns take them. The
    /// order is stable so a session's first speaker is always ember, the second
    /// blue, and so on.
    var speakerHues: [KitColor] { isDark ? Self.speakerDark : Self.speakerLight }

    /// A hue for the `index`th speaker of a session, wrapping after eight.
    func speakerHue(_ index: Int) -> KitColor {
        let hues = speakerHues
        return hues[((index % hues.count) + hues.count) % hues.count]
    }

    static let dark = Theme(dark: true, increasedContrast: false)
    static let light = Theme(dark: false, increasedContrast: false)

    /// The theme an AppKit view should paint with.
    init(appearance: NSAppearance) {
        // AppKit only resolves the high-contrast appearances from the system
        // setting (asking for one by name yields plain Dark Aqua), so the
        // setting itself is the signal.
        self.init(dark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
                  increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }

    init(dark: Bool, increasedContrast: Bool) {
        isDark = dark
        self.increasedContrast = increasedContrast
        let hc = increasedContrast
        if dark {
            bgDeep = KitColor(0x080808); bgBase = KitColor(0x161616)
            layer01 = KitColor(0x242424); layer02 = KitColor(0x2e2e2e)
            layer03 = KitColor(0x3a3a3a); layer04 = KitColor(0x5c5c5c)
            bgInverse = KitColor(0xffffff); bgContrast = KitColor(0x5c5c5c)
            bgAccent = KitColor(0x3b5cf6); buttonNeutral = KitColor(0xffffff, alpha: 0x0f)
            textBase = KitColor(0xfafafa)
            textMuted = hc ? KitColor(0xdbdbdb) : KitColor(0xaeaeae)
            textFaint = hc ? KitColor(0xaeaeae) : KitColor(0x808080)
            textAccent = KitColor(0xa2bcff); textContrast = KitColor(0xffffff)
            iconBase = hc ? KitColor(0xfafafa) : KitColor(0xdbdbdb)
            iconMuted = hc ? KitColor(0xaeaeae) : KitColor(0x808080)
            iconFaint = hc ? KitColor(0x808080) : KitColor(0x5c5c5c)
            borderMuted = KitColor(0xffffff, alpha: hc ? 0x33 : 0x14)
            borderBase = KitColor(0xffffff, alpha: hc ? 0x4d : 0x1a)
            borderStrong = KitColor(0xffffff, alpha: hc ? 0x80 : 0x33)
            borderFocus = KitColor(0xa2bcff)
            hover = KitColor(0xffffff, alpha: 0x0f); pressed = KitColor(0xffffff, alpha: 0x1a)
            contrastHover = KitColor(0x000000, alpha: 0x3d); contrastPressed = KitColor(0x000000, alpha: 0x66)
            scrim = KitColor(0x000000, alpha: 0x99)
            success = StateColors(bg: KitColor(0x14361d), fg: KitColor(0x6bd586), border: KitColor(0x1d783c))
            danger = StateColors(bg: KitColor(0x461516), fg: KitColor(0xf17471), border: KitColor(0x97252b))
            warning = StateColors(bg: KitColor(0x4b4025), fg: KitColor(0xf2cf76), border: KitColor(0xac8833))
            info = StateColors(bg: KitColor(0x021945), fg: KitColor(0x7698fd), border: KitColor(0x2c47c8))
        } else {
            bgDeep = KitColor(0xfafafa); bgBase = KitColor(0xffffff)
            layer01 = KitColor(0xfafafa); layer02 = KitColor(0xf2f2f2)
            layer03 = KitColor(0xeeeeee); layer04 = KitColor(0xdbdbdb)
            bgInverse = KitColor(0x161616); bgContrast = KitColor(0x242424)
            bgAccent = KitColor(0x3b5cf6); buttonNeutral = KitColor(0xffffff)
            textBase = KitColor(0x161616)
            textMuted = hc ? KitColor(0x3a3a3a) : KitColor(0x5c5c5c)
            textFaint = hc ? KitColor(0x5c5c5c) : KitColor(0x808080)
            textAccent = KitColor(0x3b5cf6); textContrast = KitColor(0xffffff)
            iconBase = hc ? KitColor(0x161616) : KitColor(0x3a3a3a)
            iconMuted = hc ? KitColor(0x5c5c5c) : KitColor(0x808080)
            iconFaint = hc ? KitColor(0x808080) : KitColor(0xaeaeae)
            borderMuted = KitColor(0x000000, alpha: hc ? 0x33 : 0x14)
            borderBase = KitColor(0x000000, alpha: hc ? 0x4d : 0x1a)
            borderStrong = KitColor(0x000000, alpha: hc ? 0x80 : 0x33)
            borderFocus = KitColor(0x7698fd)
            hover = KitColor(0x000000, alpha: 0x0a); pressed = KitColor(0x000000, alpha: 0x14)
            contrastHover = KitColor(0xffffff, alpha: 0x1f); contrastPressed = KitColor(0xffffff, alpha: 0x3d)
            scrim = KitColor(0x000000, alpha: 0x66)
            success = StateColors(bg: KitColor(0xe7f9ea), fg: KitColor(0x198b43), border: KitColor(0xb8e9c1))
            danger = StateColors(bg: KitColor(0xfceceb), fg: KitColor(0xb82d35), border: KitColor(0xf2bbb7))
            warning = StateColors(bg: KitColor(0xfefaec), fg: KitColor(0xcb9f34), border: KitColor(0xf7e5b5))
            info = StateColors(bg: KitColor(0xecf1fe), fg: KitColor(0x3250df), border: KitColor(0xc3d4fd))
        }
        knob = KitColor(0xf2f2f2)
        knobOn = KitColor(0xeeeeee)
        brand = KitColor(0xfc533a)
    }

    private static let speakerDark: [KitColor] = [0xff917b, 0x51a8ff, 0x9dde99, 0xdca2e0,
                                                  0xf1a10d, 0xdbdda0, 0xe2a8a0, 0x89b5ff].map { KitColor($0) }
    private static let speakerLight: [KitColor] = [0xda3319, 0x0069db, 0x318430, 0x95429c,
                                                   0xad5700, 0x7c7c2c, 0x9c665f, 0x1251ec].map { KitColor($0) }

    /// White or black at `opacity`, for the few gradients the controls draw
    /// (switch sheen, keycap faces).
    func white(_ opacity: Double) -> KitColor { KitColor(0xffffff, opacity: opacity) }
    func black(_ opacity: Double) -> KitColor { KitColor(0x000000, opacity: opacity) }
}

/// One sRGB token colour. A `ShapeStyle`, so it fills and tints directly.
struct KitColor: Equatable, Hashable, Sendable, ShapeStyle {
    let red: Double
    let green: Double
    let blue: Double
    let opacity: Double

    init(_ rgb: UInt32, alpha: UInt8 = 0xff) {
        self.init(rgb, opacity: Double(alpha) / 255)
    }

    init(_ rgb: UInt32, opacity: Double) {
        red = Double((rgb >> 16) & 0xff) / 255
        green = Double((rgb >> 8) & 0xff) / 255
        blue = Double(rgb & 0xff) / 255
        self.opacity = opacity
    }

    /// `#rrggbbaa`, as the theme file writes it.
    var hex: String {
        let parts = [red, green, blue, opacity].map { String(format: "%02x", Int(($0 * 255).rounded())) }
        return "#" + parts.joined()
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: opacity) }
    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: opacity) }
    var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: opacity) }

    func opacity(_ factor: Double) -> KitColor {
        KitColor(red: red, green: green, blue: blue, opacity: min(1, opacity * factor))
    }

    /// This colour painted over an opaque `backdrop` (source-over in sRGB).
    func over(_ backdrop: KitColor) -> KitColor {
        let a = opacity
        return KitColor(red: red * a + backdrop.red * (1 - a), green: green * a + backdrop.green * (1 - a),
                        blue: blue * a + backdrop.blue * (1 - a), opacity: 1)
    }

    /// WCAG 2 relative luminance of the opaque colour.
    var luminance: Double {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG 2 contrast ratio of this colour (composited over `background`)
    /// against `background`.
    func contrast(on background: KitColor) -> Double {
        let fg = over(background).luminance, bg = background.luminance
        return (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
    }

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        Color.Resolved(colorSpace: .sRGB, red: Float(red), green: Float(green), blue: Float(blue),
                       opacity: Float(opacity))
    }

    private init(red: Double, green: Double, blue: Double, opacity: Double) {
        self.red = red; self.green = green; self.blue = blue; self.opacity = opacity
    }
}

private struct ThemeOverrideKey: EnvironmentKey {
    static let defaultValue: Theme? = nil
}

extension EnvironmentValues {
    /// The kit theme for this view: its colour scheme and the Increase
    /// Contrast setting. Force one with `.environment(\.kitTheme, .dark)`
    /// (or just `.environment(\.colorScheme, .dark)`).
    var kitTheme: Theme {
        get { self[ThemeOverrideKey.self] ?? Theme(dark: colorScheme == .dark,
                                                   increasedContrast: colorSchemeContrast == .increased) }
        set { self[ThemeOverrideKey.self] = newValue }
    }
}

extension NSColor {
    /// A token that resolves against whatever appearance draws it, for
    /// AppKit views and layers (`layer.backgroundColor` needs resolving
    /// inside `effectiveAppearance.performAsCurrentDrawingAppearance`).
    static func kit(_ token: KeyPath<Theme, KitColor>) -> NSColor {
        NSColor(name: nil) { appearance in Theme(appearance: appearance)[keyPath: token].nsColor }
    }
}
