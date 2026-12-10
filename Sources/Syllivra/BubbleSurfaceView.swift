import AppKit

/// The caption bubble's window content: the capsule's shadow, the optional
/// blur under it, and the content view (`BubbleContentView`) that paints the
/// capsule itself and holds the header and the rows.
///
/// The window is the capsule plus `Tokens.Bubble.windowInset` on every side;
/// the shadow draws into that margin. The overlay elevation's drops are
/// fitted into the margin (see `fittedElevation`) so its edge never shows as a
/// hard line over a bright picture.
@MainActor
final class BubbleSurfaceView: NSView {
    let content: BubbleContentView
    /// A dark material under the capsule, for the blur option.
    let blur = NSVisualEffectView()
    private(set) var backdrop = BubbleBackdrop(style: CaptionStyle())
    private(set) var theme = Theme.dark

    init(contentView: BubbleContentView) {
        content = contentView
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
        blur.blendingMode = .behindWindow
        blur.material = .hudWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.isHidden = true
        addSubview(blur)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        apply(style: CaptionStyle(), accessibility: BubbleAccessibility())
    }

    required init?(coder: NSCoder) { fatalError() }

    var capsuleRect: NSRect { BubbleGeometry.capsuleFrame(in: bounds) }

    /// The style as drawn: the system accessibility settings applied.
    func apply(style: CaptionStyle, accessibility: BubbleAccessibility) {
        let drawn = style.adjusted(for: accessibility)
        backdrop = BubbleBackdrop(style: drawn)
        theme = Theme(dark: drawn.appearance == .dark, increasedContrast: accessibility.increaseContrast)
        // The material follows the appearance; it only ever shows through a
        // capsule of the same appearance.
        blur.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        blur.material = theme.isDark ? .hudWindow : .popover
        blur.alphaValue = backdrop.blurAlpha
        blur.isHidden = backdrop.blurAlpha <= 0
        content.apply(backdrop: backdrop, theme: theme, accessibility: accessibility)
        layoutBlur()
        needsDisplay = true
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        layoutBlur()
    }

    private func layoutBlur() {
        blur.frame = capsuleRect
        blur.layer?.cornerRadius = Tokens.Bubble.radius
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // The blur never takes a click; the content view covers the window.
        let hit = super.hitTest(point)
        return hit === blur ? content : hit
    }

    /// The overlay elevation with its drops shrunk to fit the window margin,
    /// faded with the container.
    static func fittedElevation(_ theme: Theme, alpha: CGFloat) -> [Elevation.Layer] {
        let reach = Tokens.Bubble.windowInset
        return Elevation.overlay.layers(theme).map { layer in
            let color = layer.color.opacity(Double(alpha))
            guard layer.blur > 0 || abs(layer.y) > 1 else {
                return Elevation.Layer(color: color, x: layer.x, y: layer.y, blur: layer.blur,
                                       spread: layer.spread, inset: layer.inset)
            }
            let scale = min(1, reach / max(1, layer.blur + abs(layer.y)))
            return Elevation.Layer(color: color, x: layer.x, y: layer.y * scale, blur: layer.blur * scale,
                                   spread: layer.spread, inset: layer.inset)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard backdrop.chromeAlpha > 0, let cg = NSGraphicsContext.current?.cgContext else { return }
        // Shadows hang below a surface: the layers' y is CSS (down), this
        // view is not flipped.
        cg.saveGState()
        cg.translateBy(x: 0, y: bounds.height)
        cg.scaleBy(x: 1, y: -1)
        let rect = capsuleRect
        Elevation.paint(Self.fittedElevation(theme, alpha: backdrop.chromeAlpha), in: cg,
                        rect: CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height),
                        radius: Tokens.Bubble.radius)
        cg.restoreGState()
    }
}

/// The faint outline of the bubble's extent while the pointer is over it or
/// it is being moved or resized: a light line inside a dark one, so it shows
/// over bright and dark pictures alike. Draws only.
final class BubbleOutlineView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let rect = BubbleGeometry.capsuleFrame(in: bounds)
        let radius = Tokens.Bubble.radius
        let width = Tokens.Bubble.hoverOutlineWidth
        let dark = NSBezierPath(roundedRect: rect.insetBy(dx: width / 2, dy: width / 2),
                                xRadius: radius, yRadius: radius)
        dark.lineWidth = width * 2
        NSColor.black.withAlphaComponent(Tokens.Bubble.hoverOutlineDark).setStroke()
        dark.stroke()
        let inner = rect.insetBy(dx: width * 1.5, dy: width * 1.5)
        let light = NSBezierPath(roundedRect: inner, xRadius: radius - width, yRadius: radius - width)
        light.lineWidth = width
        NSColor.white.withAlphaComponent(Tokens.Bubble.hoverOutlineLight).setStroke()
        light.stroke()
    }
}

/// The quiet resize affordance at the capsule's bottom-right corner, shown on
/// hover: three short diagonal strokes in `icon_faint`, on the corner's
/// concentric arc. Draws only; the corner's grab zone does the work.
final class BubbleGripView: NSView {
    var color: NSColor = .gray {
        didSet { needsDisplay = true }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        color.setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1.25
        path.lineCapStyle = .round
        let s = bounds.width
        for step in [0.35, 0.65, 0.95] as [CGFloat] {
            path.move(to: NSPoint(x: s * (1 - step), y: 1))
            path.line(to: NSPoint(x: s - 1, y: s * step))
        }
        path.stroke()
    }
}
