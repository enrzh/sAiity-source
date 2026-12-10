import AppKit
import SwiftUI

/// Push buttons. Use `KitButton` for any text action: `.primary` (the
/// contrast button) for the one thing a screen is for, at most once per
/// screen; `.secondary` for everything else; `.danger` for destructive and
/// armed confirmations only; `.ghost` for quiet actions. `.regular` (28 pt)
/// stands in headers, modal footers and on its own; `.row` (24 pt) sits
/// inside a setting row, as tall as a select beside it. `KitIconButton` is a
/// square glyph-only button and always needs its accessible label.
struct KitButton: View {
    enum Kind { case primary, secondary, danger, ghost }
    enum Size {
        case regular, row
        var height: CGFloat { self == .regular ? 28 : 24 }
        var paddingX: CGFloat { self == .regular ? 14 : 12 }
    }

    let title: String
    var kind: Kind = .secondary
    var size: Size = .regular
    /// An SF Symbol before the title.
    var symbol: String?
    let action: () -> Void

    init(_ title: String, kind: Kind = .secondary, size: Size = .regular, symbol: String? = nil,
         action: @escaping () -> Void) {
        self.title = title
        self.kind = kind
        self.size = size
        self.symbol = symbol
        self.action = action
    }

    @Environment(\.kitTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @State private var live = ControlState()
    @Environment(\.kitPreviewState) private var preview
    private var state: ControlState { preview ?? live }

    var body: some View {
        let skin = ButtonSkin(kind, theme)
        HStack(spacing: 6) {
            if let symbol { KitIcon(symbol, color: skin.ink) }
            Text(verbatim: title).kitType(.strong).foregroundStyle(skin.ink).lineLimit(1)
        }
        .padding(.horizontal, size.paddingX)
        .frame(height: size.height)
        .background(ButtonSurface(skin: skin, state: state, radius: KitRadius.md))
        .kitElevation(skin.elevation, radius: KitRadius.md)
        .opacity(enabled ? 1 : skin.disabledOpacity)
        .kitFocusRing(state.focused, radius: KitRadius.md)
        .controlSurface(ControlBehavior(label: title, enabled: enabled, press: action), state: $live)
        .fixedSize()
    }
}

/// A square button carrying one SF Symbol. `.regular` is 28 pt, `.row` 24 pt.
struct KitIconButton: View {
    enum Kind { case neutral, ghost, ghostMuted }

    let symbol: String
    let label: String
    var kind: Kind = .ghostMuted
    var size: KitButton.Size = .regular
    let action: () -> Void

    init(_ symbol: String, label: String, kind: Kind = .ghostMuted, size: KitButton.Size = .regular,
         action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.kind = kind
        self.size = size
        self.action = action
    }

    @Environment(\.kitTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @State private var live = ControlState()
    @Environment(\.kitPreviewState) private var preview
    private var state: ControlState { preview ?? live }

    var body: some View {
        let skin = ButtonSkin(kind == .neutral ? .secondary : .ghost, theme)
        let ink: KitColor = switch kind {
        case .ghostMuted: state.hovered || state.pressed ? theme.iconBase : theme.iconMuted
        default: theme.iconBase
        }
        KitIcon(symbol, color: ink)
            .frame(width: size.height, height: size.height)
            .background(ButtonSurface(skin: skin, state: state, radius: KitRadius.md))
            .kitElevation(skin.elevation, radius: KitRadius.md)
            .opacity(enabled ? 1 : skin.disabledOpacity)
            .kitFocusRing(state.focused, radius: KitRadius.md)
            .controlSurface(ControlBehavior(label: label, tooltip: label, enabled: enabled, press: action),
                            state: $live)
    }
}

/// How a button kind paints: fill, sheen, overlays, ink and elevation.
struct ButtonSkin {
    let fill: KitColor
    /// A light sheen from the top edge, for the contrast button.
    let sheen: KitColor?
    let hover: KitColor
    let pressed: KitColor
    let ink: KitColor
    let elevation: Elevation?
    let disabledOpacity: Double

    init(_ kind: KitButton.Kind, _ t: Theme) {
        switch kind {
        case .primary:
            fill = t.bgContrast; sheen = t.white(0.2); hover = t.contrastHover; pressed = t.contrastPressed
            ink = t.textContrast; elevation = .buttonContrast; disabledOpacity = 0.4
        case .secondary, .danger:
            fill = t.buttonNeutral; sheen = nil; hover = t.hover; pressed = t.pressed
            ink = kind == .danger ? t.danger.fg : t.textBase; elevation = .buttonNeutral; disabledOpacity = 0.5
        case .ghost:
            fill = KitColor(0, alpha: 0); sheen = nil; hover = t.hover; pressed = t.pressed
            ink = t.textBase; elevation = nil; disabledOpacity = 0.5
        }
    }
}

/// A button's fill with its sheen and the hover or press overlay. Hover
/// switches with no fade.
struct ButtonSurface: View {
    let skin: ButtonSkin
    let state: ControlState
    let radius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            shape.fill(skin.fill)
            if let sheen = skin.sheen {
                shape.fill(LinearGradient(colors: [sheen.color, sheen.opacity(0).color],
                                          startPoint: .top, endPoint: .bottom))
            }
            if state.pressed {
                shape.fill(skin.pressed)
            } else if state.hovered {
                shape.fill(skin.hover)
            }
        }
    }
}

/// An SF Symbol drawn as the kit draws icons: 16 pt box, regular weight,
/// one colour.
struct KitIcon: View {
    let symbol: String
    var color: KitColor?
    var size: CGFloat = KitMetrics.icon

    init(_ symbol: String, color: KitColor? = nil, size: CGFloat = KitMetrics.icon) {
        self.symbol = symbol
        self.color = color
        self.size = size
    }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        Image(systemName: symbol)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: size * 0.875, weight: .regular))
            .foregroundStyle(color ?? theme.iconBase)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
