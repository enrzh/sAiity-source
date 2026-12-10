import AppKit

/// Where the caption bubble goes and how big it is, as pure arithmetic.
///
/// Pulled out of `OverlayWindow` so it can be tested without a window, a screen
/// or a running app. It is worth testing: every version of the "bubble moves"
/// bug has come down to a few lines of clamping, and the symptom on screen —
/// "it drifted left" — is several steps removed from the arithmetic that caused
/// it. The failure signature to watch for is a width exactly equal to the
/// screen's, which means the margin was bypassed and the clamp then has only one
/// legal x: hard against the left edge.
///
/// Every rect here is the CAPSULE, in screen coordinates. The window around it
/// is `windowFrame(for:)`: the capsule plus the transparent inset its shadow
/// draws into.
enum BubbleGeometry {

    /// Wide enough for the header: the state on the left and five 28 pt
    /// buttons on the right never overlap.
    static let minWidth: CGFloat = Tokens.Bubble.minWidth

    /// The window around a capsule, and the capsule inside a window.
    static func windowFrame(for capsule: NSRect) -> NSRect {
        capsule.insetBy(dx: -Tokens.Bubble.windowInset, dy: -Tokens.Bubble.windowInset)
    }

    static func capsuleFrame(in window: NSRect) -> NSRect {
        window.insetBy(dx: Tokens.Bubble.windowInset, dy: Tokens.Bubble.windowInset)
    }

    /// The automatic width: a fraction of the screen, always leaving the margin
    /// on both sides.
    ///
    /// `cap` is the widest a bubble may get before its lines become too long
    /// to read comfortably (`readableWidth`). It never pushes the bubble below
    /// `minWidth`, and a width the user dragged is not capped at all.
    static func autoWidth(visible: CGFloat, fraction: CGFloat, margin: CGFloat,
                          cap: CGFloat = .greatestFiniteMagnitude) -> CGFloat {
        let m = max(0, margin)
        let usable = min(visible, max(minWidth, visible - m * 2))
        return min(max(min(fraction * visible, max(cap, minWidth)), minWidth), usable)
    }

    /// The bubble width at which a line of caption text is about
    /// `Tokens.Bubble.maxLineEms` ems long, the text rail included. On a large
    /// display the screen fraction alone gave 1600-point lines.
    static func readableWidth(fontSize: CGFloat) -> CGFloat {
        max(minWidth, fontSize * Tokens.Bubble.maxLineEms + Tokens.Bubble.textRail * 2)
    }

    /// A width the user chose by dragging. Honoured up to the full screen — "pull
    /// it to full width" has to stick — but never beyond it.
    static func draggedWidth(_ chosen: CGFloat, visible: CGFloat) -> CGFloat {
        min(max(chosen, minWidth), visible)
    }

    /// A height the user chose by dragging: at least `minHeight`, at most the
    /// screen.
    static func draggedHeight(_ chosen: CGFloat, minHeight: CGFloat, visible: CGFloat) -> CGFloat {
        min(max(chosen, minHeight), visible)
    }

    /// The automatic height: the content plus the header and padding, never
    /// below `minHeight`, never above the configured limit or 80 % of the
    /// screen.
    static func autoHeight(content: CGFloat, chrome: CGFloat, minHeight: CGFloat,
                           maxHeight: CGFloat, visible: CGFloat) -> CGFloat {
        let limit = max(minHeight, min(maxHeight, visible * 0.8))
        return min(max(minHeight, content + chrome), limit)
    }

    /// Fit a frame to the screen while keeping its BOTTOM edge where it is.
    ///
    /// The generic clamp pushed the whole window down when growth took its top
    /// past the screen, which reads as a jump; here the height is trimmed
    /// instead. `respectMargin` is false only for a width the user dragged, who
    /// may legitimately want the bubble edge to edge.
    static func clamp(_ rect: NSRect, into visible: NSRect,
                      margin: CGFloat, respectMargin: Bool) -> NSRect {
        var f = rect
        let side = respectMargin ? max(0, margin) : 0
        f.size.width = max(0, min(f.width, visible.width - side * 2))
        // Guard the degenerate case rather than trusting it cannot happen: if the
        // width ever did equal the usable span, `min(max(…))` collapses to a
        // single legal x and the bubble sits hard against one edge. Centring is a
        // far better answer than pinning.
        let lower = visible.minX + side
        let upper = visible.maxX - f.width - side
        f.origin.x = upper <= lower ? visible.midX - f.width / 2
                                    : min(max(f.minX, lower), upper)
        f.origin.y = min(max(f.minY, visible.minY), visible.maxY)
        if f.maxY > visible.maxY { f.size.height = visible.maxY - f.minY }
        return f
    }

    /// Pull a saved frame back onto a screen that still exists. Shrink before
    /// moving, so a frame saved on a big display cannot end up wider than the
    /// laptop panel you just undocked to.
    static func restore(_ saved: NSRect, into visible: NSRect) -> NSRect {
        var f = saved
        f.size.width = min(f.width, visible.width)
        f.size.height = min(f.height, visible.height)
        f.origin.x = min(max(f.minX, visible.minX), visible.maxX - f.width)
        f.origin.y = min(max(f.minY, visible.minY), visible.maxY - f.height)
        return f
    }

    // MARK: - Resizing

    /// Where on the bubble a resize starts: one of four edges or four corners.
    struct Zone: OptionSet, Hashable, CaseIterable, Sendable {
        let rawValue: Int
        static let left = Zone(rawValue: 1)
        static let right = Zone(rawValue: 2)
        static let bottom = Zone(rawValue: 4)
        static let top = Zone(rawValue: 8)
        static let topLeft: Zone = [.top, .left]
        static let topRight: Zone = [.top, .right]
        static let bottomLeft: Zone = [.bottom, .left]
        static let bottomRight: Zone = [.bottom, .right]

        static let allCases: [Zone] = [.left, .right, .bottom, .top,
                                       .topLeft, .topRight, .bottomLeft, .bottomRight]

        /// The matching system cursor position.
        var cursorPosition: NSCursor.FrameResizePosition {
            switch self {
            case .left: .left
            case .right: .right
            case .top: .top
            case .bottom: .bottom
            case .topLeft: .topLeft
            case .topRight: .topRight
            case .bottomLeft: .bottomLeft
            default: .bottomRight
            }
        }
    }

    /// The zone under `p` in a view of `bounds` (y up), or nil away from the
    /// edges. `edge` is the band along each side; `corner` the square at each
    /// corner, larger so a diagonal is easy to grab.
    static func zone(at p: NSPoint, in bounds: NSRect, edge: CGFloat, corner: CGFloat) -> Zone? {
        guard bounds.insetBy(dx: -0.5, dy: -0.5).contains(p) else { return nil }
        let nearLeft = p.x < bounds.minX + edge, nearRight = p.x > bounds.maxX - edge
        let nearBottom = p.y < bounds.minY + edge, nearTop = p.y > bounds.maxY - edge
        let cornerLeft = p.x < bounds.minX + corner, cornerRight = p.x > bounds.maxX - corner
        let cornerBottom = p.y < bounds.minY + corner, cornerTop = p.y > bounds.maxY - corner
        if (nearLeft || nearBottom) && cornerLeft && cornerBottom { return .bottomLeft }
        if (nearRight || nearBottom) && cornerRight && cornerBottom { return .bottomRight }
        if (nearLeft || nearTop) && cornerLeft && cornerTop { return .topLeft }
        if (nearRight || nearTop) && cornerRight && cornerTop { return .topRight }
        if nearLeft { return .left }
        if nearRight { return .right }
        if nearBottom { return .bottom }
        if nearTop { return .top }
        return nil
    }

    /// `frame` resized from `zone` by the pointer having moved `delta` since
    /// the drag began (y up). The edges the zone does not name stay exactly
    /// where they are; the moving edges stop at the screen edge and at
    /// `minSize`, and the size never exceeds the screen.
    ///
    /// `frame` is expected on screen and at least `minSize` (the bubble always
    /// is); a minimum larger than the screen gives way to the screen.
    static func resize(_ frame: NSRect, zone: Zone, by delta: CGSize,
                       minSize: CGSize, visible: NSRect) -> NSRect {
        let minW = min(minSize.width, visible.width)
        let minH = min(minSize.height, visible.height)
        var f = frame
        if zone.contains(.left) {
            let fixed = frame.maxX
            let lowest = max(visible.minX, fixed - visible.width)
            let x = min(max(frame.minX + delta.width, lowest), fixed - minW)
            f.origin.x = x
            f.size.width = fixed - x
        } else if zone.contains(.right) {
            let fixed = frame.minX
            let highest = min(visible.maxX, fixed + visible.width)
            let maxX = max(min(frame.maxX + delta.width, highest), fixed + minW)
            f.size.width = maxX - fixed
        }
        if zone.contains(.bottom) {
            let fixed = frame.maxY
            let lowest = max(visible.minY, fixed - visible.height)
            let y = min(max(frame.minY + delta.height, lowest), fixed - minH)
            f.origin.y = y
            f.size.height = fixed - y
        } else if zone.contains(.top) {
            let fixed = frame.minY
            let highest = min(visible.maxY, fixed + visible.height)
            let maxY = max(min(frame.maxY + delta.height, highest), fixed + minH)
            f.size.height = maxY - fixed
        }
        return f
    }

    // MARK: - Display configurations

    /// A name for the set of displays attached right now, so a size chosen
    /// on the laptop alone and one chosen with the monitor attached are
    /// remembered separately. Order-independent.
    static func displayKey(_ screens: [NSRect]) -> String {
        screens.map { r in
            [r.minX, r.minY, r.width, r.height].map { String(Int($0.rounded())) }.joined(separator: ",")
        }
        .sorted()
        .joined(separator: ";")
    }
}
