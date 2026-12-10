import AppKit
import SwiftUI

/// Layered shadows, exactly as OpenCode's `v2-elevation-*` tokens list them:
/// a 0.5 pt ring first, then the drops (dark adds a 0.5 pt light line on top),
/// and inset layers for the switch track.
///
/// SwiftUI: `.kitElevation(.raised, radius: KitRadius.lg)` on a view whose
/// background is the surface. AppKit: call `Elevation.paint(_:in:rect:radius:)`
/// from `draw(_:)`. Both run the same CoreGraphics routine, which clips every
/// outer layer to the outside of the shape (a translucent surface never shows
/// its own shadow through it) and every inset layer to the inside.
enum Elevation: CaseIterable, Sendable {
    case raised, floating, overlay, input, buttonNeutral, buttonContrast, elements, switchOn, switchOff

    /// One `box-shadow` layer, in points.
    struct Layer: Equatable, Sendable {
        let color: KitColor
        let x: CGFloat
        let y: CGFloat
        let blur: CGFloat
        let spread: CGFloat
        let inset: Bool
    }

    /// The layers for `theme`. Under Increase Contrast the hairline rings
    /// (no blur, positive spread) are twice as strong, so outlines read.
    func layers(_ theme: Theme) -> [Layer] {
        let layers = Self.parse(theme.isDark ? darkSource : lightSource)
        guard theme.increasedContrast else { return layers }
        return layers.map { layer in
            guard layer.blur == 0, layer.spread > 0 else { return layer }
            return Layer(color: layer.color.opacity(2), x: layer.x, y: layer.y, blur: 0, spread: layer.spread,
                         inset: layer.inset)
        }
    }

    /// The theme file's strings, verbatim.
    private var darkSource: String {
        switch self {
        case .raised: "#ffffff0f 0px -0.5px 0px 0px, #ffffff29 0px 0px 0px 0.5px, #0000004d 0px 1px 2px 0px, #0000004d 0px 2px 4px 0px"
        case .floating: "#ffffff0f 0px -0.5px 0px 0px, #ffffff29 0px 0px 0px 0.5px, #0000004d 0px 4px 8px 0px, #0000004d 0px 8px 16px 0px"
        case .overlay: "#ffffff0f 0px -0.5px 0px 0px, #ffffff29 0px 0px 0px 0.5px, #0000004d 0px 8px 16px 0px, #0000004d 0px 16px 32px 0px"
        case .input: "#ffffff0f 0px -0.5px 0px 0px, #ffffff29 0px 0px 0px 0.5px, #00000000 0px 1px 2px 0px"
        case .buttonNeutral: "#ffffff1a 0px -0.5px 0px 0px, #ffffff33 0px 0px 0px 0.5px, #00000066 0px 1px 2px 0px"
        case .buttonContrast: "#ffffff4d 0px -0.5px 0px 0px, #00000000 0px 0px 0px 0px inset, #00000000 0px 0px 0px 0px inset, #ffffff66 0px 0px 0px 0.5px, #00000066 0px 1px 2px 0px"
        case .elements: "#00000066 0px 0.5px 0.5px 0px"
        case .switchOn, .switchOff: "#ffffff29 0px 0px 0px 0.5px inset, #00000000 0px 0px 0px 0px inset, #ffffff1a 0px -0.5px 0px 0px inset"
        }
    }

    private var lightSource: String {
        switch self {
        case .raised: "#00000000 0px 0px 0px 0px, #0000001f 0px 0px 0px 0.5px, #00000014 0px 1px 2px -1px, #0000000a 0px 2px 4px 0px"
        case .floating: "#00000000 0px 0px 0px 0px, #0000001f 0px 0px 0px 0.5px, #00000014 0px 4px 8px 0px, #0000000a 0px 8px 16px 0px"
        case .overlay: "#00000000 0px 0px 0px 0px, #0000001f 0px 0px 0px 0.5px, #00000014 0px 8px 16px 0px, #0000000a 0px 16px 32px 0px"
        case .input: "#00000000 0px 0px 0px 0px, #00000024 0px 0px 0px 0.5px, #0000001a 0px 1px 1.5px 0px"
        case .buttonNeutral: "#00000000 0px 0px 0px 0px, #00000024 0px 0px 0px 0.5px, #0000001a 0px 1px 1.5px 0px"
        case .buttonContrast: "#00000000 0px 0px 0px 0px, #0000000f 0px -1px 2px 0px inset, #ffffff24 0px 1px 2px 0px inset, #3a3a3aff 0px 0px 0px 0.5px, #00000033 0px 1px 1.5px 0px"
        case .elements: "#00000066 0px 0.5px 0.5px 0px"
        case .switchOff: "#0000001a 0px 0px 0px 0.5px inset, #00000014 0px 0.5px 0.5px 0px inset, #00000014 0px 1px 1px 0px inset"
        case .switchOn: "#00000033 0px 0px 0px 0.5px inset, #0000001a 0px 1px 1px 0px inset, #0000001a 0px 2px 2px 0px inset"
        }
    }

    /// CSS `box-shadow` lists of the form `#rrggbbaa Xpx Ypx Bpx Spx [inset]`.
    /// Fully transparent layers are dropped.
    static func parse(_ css: String) -> [Layer] {
        css.split(separator: ",").compactMap { part in
            let words = part.split(separator: " ").map(String.init)
            guard words.count >= 5, words[0].hasPrefix("#"), let rgba = UInt32(words[0].dropFirst(), radix: 16) else {
                return nil
            }
            let n = words[1...4].map { CGFloat(Double($0.replacingOccurrences(of: "px", with: "")) ?? 0) }
            let color = KitColor(rgba >> 8, alpha: UInt8(rgba & 0xff))
            guard color.opacity > 0 else { return nil }
            return Layer(color: color, x: n[0], y: n[1], blur: n[2], spread: n[3], inset: words.count > 5)
        }
    }

    /// Paints `layers` around (and, for inset layers, inside) a rounded rect.
    /// CSS paints the first layer on top, so this draws back to front.
    static func paint(_ layers: [Layer], in context: CGContext, rect: CGRect, radius: CGFloat) {
        let shape = roundedPath(rect, radius)
        for layer in layers.reversed() {
            context.saveGState()
            let far = rect.insetBy(dx: -(layer.blur * 2 + abs(layer.x) + abs(layer.y) + abs(layer.spread) + 64),
                                   dy: -(layer.blur * 2 + abs(layer.x) + abs(layer.y) + abs(layer.spread) + 64))
            if layer.inset {
                context.addPath(shape)
                context.clip()
                // A frame whose hole is the shape shrunk by the spread casts
                // the shadow inward.
                let hole = rect.insetBy(dx: layer.spread, dy: layer.spread)
                    .offsetBy(dx: layer.x, dy: layer.y)
                let frame = CGMutablePath()
                frame.addRect(far)
                frame.addPath(roundedPath(hole, max(0, radius - layer.spread)))
                paintShadow(of: frame, evenOdd: true, layer: layer, context: context, offset: true)
            } else {
                // Outside the shape only.
                let outside = CGMutablePath()
                outside.addRect(far)
                outside.addPath(shape)
                context.addPath(outside)
                context.clip(using: .evenOdd)
                let caster = rect.insetBy(dx: -layer.spread, dy: -layer.spread)
                let path = roundedPath(caster, max(0, radius + layer.spread))
                paintShadow(of: path, evenOdd: false, layer: layer, context: context, offset: false)
            }
            context.restoreGState()
        }
    }

    /// Draws only `path`'s shadow: the path itself is drawn far off to the
    /// side and its shadow is offset back into place.
    private static func paintShadow(of path: CGPath, evenOdd: Bool, layer: Layer, context: CGContext, offset: Bool) {
        let away: CGFloat = 10_000
        // Shadow offsets live in device space, which may be flipped or scaled.
        let ctm = context.ctm
        let deviceAway = CGSize(width: away * ctm.a, height: away * ctm.b)
        let dx = layer.x, dy = layer.y
        let device = CGSize(width: dx * ctm.a + dy * ctm.c, height: dx * ctm.b + dy * ctm.d)
        let scale = sqrt(abs(ctm.a * ctm.d - ctm.b * ctm.c))
        context.setShadow(offset: CGSize(width: deviceAway.width + (offset ? 0 : device.width),
                                         height: deviceAway.height + (offset ? 0 : device.height)),
                          blur: layer.blur * scale, color: layer.color.cgColor)
        context.translateBy(x: -away, y: 0)
        context.addPath(path)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fillPath(using: evenOdd ? .evenOdd : .winding)
    }

    static func roundedPath(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
        let r = min(radius, rect.width / 2, rect.height / 2)
        return CGPath(roundedRect: rect, cornerWidth: max(0, r), cornerHeight: max(0, r), transform: nil)
    }

    /// How far the layers reach past the shape, so a canvas can make room.
    func reach(_ theme: Theme) -> CGFloat {
        layers(theme).map { $0.inset ? 0 : $0.blur * 1.5 + max(abs($0.x), abs($0.y)) + $0.spread + 1 }.max() ?? 0
    }
}

extension View {
    /// Paints `elevation` around this view's rounded-rect silhouette. Inset
    /// layers paint over the view (they belong on top of its fill); outer
    /// layers paint behind it.
    func kitElevation(_ elevation: Elevation?, radius: CGFloat) -> some View {
        modifier(ElevationModifier(elevation: elevation, radius: radius))
    }
}

private struct ElevationModifier: ViewModifier {
    @Environment(\.kitTheme) private var theme
    let elevation: Elevation?
    let radius: CGFloat

    func body(content: Content) -> some View {
        let layers = elevation?.layers(theme) ?? []
        let outer = layers.filter { !$0.inset }
        let inner = layers.filter(\.inset)
        let reach = elevation?.reach(theme) ?? 0
        content
            .background {
                if !outer.isEmpty { canvas(outer, reach: reach) }
            }
            .overlay {
                if !inner.isEmpty { canvas(inner, reach: 0) }
            }
    }

    private func canvas(_ layers: [Elevation.Layer], reach: CGFloat) -> some View {
        Canvas { context, size in
            context.withCGContext { cg in
                let rect = CGRect(x: reach, y: reach, width: size.width - 2 * reach, height: size.height - 2 * reach)
                Elevation.paint(layers, in: cg, rect: rect, radius: radius)
            }
        }
        .padding(-reach)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
