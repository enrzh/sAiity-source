import AppKit
import SwiftUI

/// The history's document view: rows are placed top-down.
final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Rows never take clicks; the bubble drags or passes them through.
        let hit = super.hitTest(point)
        return hit is BubbleRowView ? self : hit
    }
}

/// The capsule: paints its fill and hairline, holds the header strip and the
/// caption history, and owns the pointer — hover, dragging, the eight resize
/// zones and the context menu.
///
/// The central constraint: `ignoresMouseEvents` is a whole-window property —
/// a window cannot be click-through in one region and interactive in another.
/// But an `NSTrackingArea` keeps firing *even while the window is
/// click-through* (with `.activeAlways`), so hover is tracked for free and the
/// flag flipped to `false` only while the pointer is over a part that takes
/// clicks: the header strip, the resize band, and — unless clicks pass
/// through — the text. The caption text therefore never eats a click meant for
/// the video underneath.
final class BubbleContentView: NSView {
    enum ResizePhase { case began, changed, ended }

    let header = BubbleHeaderModel()
    private(set) lazy var headerView = BubbleHeaderHostingView(rootView: BubbleHeader(model: header))
    let scrollView = NSScrollView()
    let historyStack = FlippedDocumentView()
    private let outline = BubbleOutlineView()
    private let grip = BubbleGripView()

    private(set) var backdrop = BubbleBackdrop(style: CaptionStyle())
    private(set) var theme = Theme.dark
    private var accessibility = BubbleAccessibility()

    /// Room either side of the text for the glyph halo, inside the scroll view.
    static let haloRoom: CGFloat = KitSpace.s

    var onResize: ((BubbleGeometry.Zone, CGSize, ResizePhase) -> Void)?
    var onResetSize: (() -> Void)?
    var onDragEnded: (() -> Void)?
    /// The app's menu for the bubble; the bubble appends its own items.
    var contextMenu: (() -> NSMenu?)?
    var bubbleMenuItems: (() -> [NSMenuItem])?

    /// When true, only the header strip (and the resize band) take clicks;
    /// clicks on the caption text pass through to what is underneath.
    var clickThroughText: Bool { Preferences.shared.captionClickThrough }

    /// Drawn in Settings: no pointer handling, nothing to click.
    var isPreview = false

    private var tracking: NSTrackingArea?
    private(set) var pointerInside = false
    private(set) var isDraggingBubble = false
    private(set) var isResizingBubble = false
    private var voiceOverObservation: NSKeyValueObservation?

    override init(frame: NSRect) {
        super.init(frame: frame)
        historyStack.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScrollElasticity = .automatic
        scrollView.horizontalScrollElasticity = .none
        scrollView.documentView = historyStack
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)
        addSubview(headerView)
        grip.alphaValue = 0
        addSubview(grip)
        outline.alphaValue = 0
        addSubview(outline)
        layoutParts()
        voiceOverObservation = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateReveal() }
        }
        updateReveal()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Geometry

    var capsuleRect: NSRect { BubbleGeometry.capsuleFrame(in: bounds) }

    /// The header strip along the capsule's top.
    var headerRect: NSRect {
        let c = capsuleRect
        return NSRect(x: c.minX, y: c.maxY - Tokens.Bubble.headerHeight, width: c.width,
                      height: Tokens.Bubble.headerHeight)
    }

    /// Where the caption text goes: under the header, on the text rail.
    var textRect: NSRect {
        let c = capsuleRect
        let top = c.maxY - Tokens.Bubble.headerHeight
        let bottom = c.minY + Tokens.Bubble.bottomPadding
        return NSRect(x: c.minX + Tokens.Bubble.textRail, y: bottom,
                      width: max(1, c.width - Tokens.Bubble.textRail * 2), height: max(1, top - bottom))
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        layoutParts()
    }

    private func layoutParts() {
        let text = textRect
        scrollView.frame = text.insetBy(dx: -Self.haloRoom, dy: 0)
        headerView.frame = headerRect
        outline.frame = bounds
        let g = Tokens.Bubble.gripSize
        // On the corner's concentric arc: as far in as the header buttons.
        grip.frame = NSRect(x: capsuleRect.maxX - Tokens.Bubble.buttonInset + 2 - g,
                            y: capsuleRect.minY + Tokens.Bubble.buttonInset - 2, width: g, height: g)
        if needsDisplay == false { needsDisplay = true }
    }

    // MARK: Appearance

    func apply(backdrop: BubbleBackdrop, theme: Theme, accessibility: BubbleAccessibility) {
        self.backdrop = backdrop
        self.theme = theme
        self.accessibility = accessibility
        appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        header.theme = theme
        header.backingAlpha = backdrop.controlBackingAlpha
        header.reduceMotion = accessibility.reduceMotion
        grip.color = theme.iconFaint.nsColor
        updateOutline(animated: false)
        needsDisplay = true
    }

    /// The hit floor everywhere, grab band included; then the capsule's fill
    /// and its hairline border, both faded with the Background setting.
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(Tokens.Bubble.hitFloorAlpha).setFill()
        bounds.fill(using: .copy)
        let shape = NSBezierPath(roundedRect: capsuleRect, xRadius: Tokens.Bubble.radius,
                                 yRadius: Tokens.Bubble.radius)
        if backdrop.surfaceAlpha > 0 {
            theme.bgBase.nsColor.withAlphaComponent(backdrop.surfaceAlpha).setFill()
            shape.fill()
        }
        if backdrop.chromeAlpha > 0 {
            let border = NSBezierPath(roundedRect: capsuleRect.insetBy(dx: KitMetrics.hair / 2, dy: KitMetrics.hair / 2),
                                      xRadius: Tokens.Bubble.radius, yRadius: Tokens.Bubble.radius)
            border.lineWidth = KitMetrics.hair
            // Increase Contrast: the strong border, at full strength.
            let color = accessibility.increaseContrast ? theme.borderStrong : theme.borderBase
            color.nsColor.withAlphaComponent(CGFloat(color.opacity) * backdrop.chromeAlpha).setStroke()
            border.stroke()
        }
    }

    // MARK: Hover

    /// Whether the outline shows: the pointer is over the bubble, or it is
    /// being moved or resized.
    var showsHoverOutline: Bool { pointerInside || isDraggingBubble || isResizingBubble }

    /// The outline's target alpha: 0 at rest and at the full background,
    /// whose own edge already shows the extent.
    var hoverOutlineAlpha: CGFloat { showsHoverOutline ? backdrop.hoverOutlineAlpha : 0 }

    /// Sets the pointer-inside state the tracking area normally reports; the
    /// snapshot harness and tests use it to show the hover state.
    func setPointerInside(_ inside: Bool, animated: Bool = true) {
        pointerInside = inside
        updateOutline(animated: animated)
        updateReveal()
    }

    /// The header shows on hover, during a move or resize, and always while
    /// VoiceOver runs, so its buttons can be found without a pointer.
    private func updateReveal() {
        let reveal = showsHoverOutline || NSWorkspace.shared.isVoiceOverEnabled
        if header.revealed != reveal { header.revealed = reveal }
        grip.alphaValue = showsHoverOutline ? 1 : 0
    }

    private func updateOutline(animated: Bool) {
        let target = hoverOutlineAlpha
        guard outline.alphaValue != target else { return }
        // Hover is instant in the kit; only the outline's leaving fades.
        let duration = animated && target == 0 && !accessibility.reduceMotion ? 0.14 : 0
        guard duration > 0 else {
            outline.alphaValue = target
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            outline.animator().alphaValue = target
        }
    }

    private func pointerIsInsideNow() -> Bool {
        guard let window else { return false }
        return bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isPreview ? nil : super.hitTest(point)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        guard !isPreview else { return }
        // .activeAlways fires while the app is inactive and the window is
        // click-through; .inVisibleRect follows every resize.
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved,
                                                      .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) {
        setPointerInside(true)
    }

    override func mouseExited(with event: NSEvent) {
        setPointerInside(false)
        NSCursor.arrow.set()
        // Always fall back to click-through when the pointer leaves.
        window?.ignoresMouseEvents = true
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let interactive = isInteractive(at: p)
        if window?.ignoresMouseEvents != !interactive {
            window?.ignoresMouseEvents = !interactive
        }
        guard interactive else { return }
        if let zone = resizeZone(at: p) {
            NSCursor.frameResize(position: zone.cursorPosition, directions: .all).set()
        } else if headerView.hitTest(convert(p, to: headerView.superview)) != nil {
            NSCursor.arrow.set()
        } else {
            NSCursor.openHand.set()
        }
    }

    // MARK: Hit regions

    /// Arm interactivity slightly before the pointer reaches the strip: there
    /// is a measurable few-ms race between the toggle and the click.
    private let armSlack: CGFloat = KitSpace.m

    /// Everything the bubble can be picked up by.
    private var dragRegion: NSRect { clickThroughText ? headerRect : capsuleRect }

    /// Whether a click at `p` belongs to the bubble rather than to the app
    /// below: the header strip, the resize band, and the text unless clicks
    /// pass through. Geometry only: the Background setting never changes it.
    func isInteractive(at p: NSPoint) -> Bool {
        dragRegion.insetBy(dx: -armSlack, dy: -armSlack).intersection(bounds).contains(p)
            || resizeZone(at: p) != nil
    }

    /// The resize zone under `p`: the band along the window's edges, which
    /// straddles the capsule's edge (the transparent margin plus a few points
    /// of the capsule).
    func resizeZone(at p: NSPoint) -> BubbleGeometry.Zone? {
        BubbleGeometry.zone(at: p, in: bounds, edge: Tokens.Bubble.edgeGrab + Tokens.Bubble.windowInset / 2,
                            corner: Tokens.Bubble.cornerGrab)
    }

    // MARK: Click, drag, resize

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let zone = resizeZone(at: p) {
            // A double-click on an edge returns to automatic sizing.
            if event.clickCount >= 2 {
                onResetSize?()
                return
            }
            trackResize(zone)
            return
        }
        guard dragRegion.insetBy(dx: -armSlack, dy: -armSlack).contains(p) else { return }
        // Option-drag is macOS's own window-tiling accelerator — letting it
        // through relocates the bubble to a screen edge after mouseUp.
        guard !event.modifierFlags.contains(.option) else { return }
        // performDrag hands the gesture to the window server: exact, and it
        // works with isMovable = false, which kills accidental background drags.
        isDraggingBubble = true
        updateOutline(animated: true)
        updateReveal()
        window?.performDrag(with: event)
        isDraggingBubble = false
        pointerInside = pointerIsInsideNow()
        updateOutline(animated: true)
        updateReveal()
        onDragEnded?()
    }

    /// Our own tracking loop rather than the system's live resize: the system
    /// resizes from the window's edge, not the capsule's, and has no
    /// double-click. Queued drags are coalesced so the bubble reflows at most
    /// once per batch of pointer events, which arrive once per display frame.
    private func trackResize(_ zone: BubbleGeometry.Zone) {
        guard let window else { return }
        isResizingBubble = true
        updateOutline(animated: true)
        updateReveal()
        let start = NSEvent.mouseLocation
        onResize?(zone, .zero, .began)
        let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp]
        while var event = window.nextEvent(matching: mask) {
            while event.type == .leftMouseDragged,
                  let newer = window.nextEvent(matching: mask, until: .distantPast, inMode: .eventTracking,
                                               dequeue: true) {
                event = newer
            }
            let now = NSEvent.mouseLocation
            let delta = CGSize(width: now.x - start.x, height: now.y - start.y)
            let done = event.type == .leftMouseUp
            onResize?(zone, delta, done ? .ended : .changed)
            if done { break }
        }
        isResizingBubble = false
        pointerInside = pointerIsInsideNow()
        updateOutline(animated: true)
        updateReveal()
    }

    // MARK: Menu

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = contextMenu?() ?? NSMenu()
        let own = bubbleMenuItems?() ?? []
        if !own.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            own.forEach(menu.addItem)
        }
        menu.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        return menu.items.isEmpty ? nil : menu
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else { return super.rightMouseDown(with: event) }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}

/// A menu item that runs a closure.
final class BubbleMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, enabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}
