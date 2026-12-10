import AppKit

/// Shared background surface for the two floating bubbles.
///
/// Liquid Glass owns its content through `contentView`; keeping that contract
/// explicit avoids the hierarchy churn that previously made the native view
/// unstable on macOS 27. The older AppKit surface remains the fallback for the
/// existing styles and accessibility settings.
@MainActor
final class BubbleSurfaceView: NSView {
    let content: NSView
    let visual = NSVisualEffectView()
    let liquid = NSGlassEffectView()
    private(set) var renderedStyle = CaptionStyle.regularGlass
    /// What the last `apply` drew: how much of the container is visible.
    private(set) var renderedBackdrop = BubbleBackdrop(style: CaptionStyle())

    init(contentView: NSView) {
        content = contentView
        super.init(frame: .zero)

        autoresizingMask = [.width, .height]
        visual.wantsLayer = true
        visual.autoresizingMask = [.width, .height]
        liquid.autoresizingMask = [.width, .height]
        addSubview(visual)
        addSubview(liquid)
        visual.frame = bounds
        liquid.frame = bounds
        liquid.isHidden = true
        apply(style: CaptionStyle())
    }

    required init?(coder: NSCoder) { fatalError() }

    func apply(style: CaptionStyle, forceSolid: Bool = false) {
        let requested = forceSolid ? CaptionStyle.solidGlass : style.glassStyle
        let next = [CaptionStyle.regularGlass, CaptionStyle.clearGlass,
                    CaptionStyle.solidGlass, CaptionStyle.liquidGlass].contains(requested)
            ? requested : CaptionStyle.regularGlass
        renderedStyle = next
        var drawn = style
        drawn.glassStyle = next
        // Forcing the solid surface is the system's answer; it keeps the
        // whole background, like `CaptionStyle.adjusted` does.
        if forceSolid { drawn.backgroundOpacity = 1 }
        let backdrop = BubbleBackdrop(style: drawn)
        renderedBackdrop = backdrop

        // The scrim is drawn by the content view itself, inside whichever
        // material hosts it, so every translucent surface gets the same
        // minimum darkness under the text (see `BubbleLegibility`).
        (content as? BubbleContentView)?.applySurface(backdrop: backdrop,
                                                     cornerRadius: style.cornerRadius)

        visual.layer?.cornerRadius = style.cornerRadius
        visual.layer?.masksToBounds = true
        visual.blendingMode = .behindWindow
        visual.state = .active
        // The Background setting fades the material views only. The content
        // is never inside a faded view (see `hostContentAboveMaterial`), so
        // the text, the controls and VoiceOver's elements keep full alpha.
        visual.alphaValue = backdrop.materialAlpha
        liquid.alphaValue = backdrop.materialAlpha

        if next == CaptionStyle.liquidGlass {
            if backdrop.isFull {
                content.translatesAutoresizingMaskIntoConstraints = true
                if liquid.contentView !== content {
                    // NSGlassEffectView owns the handoff between its content view
                    // and the previous superview. Removing the view first can
                    // leave the native glass hierarchy without drawable content
                    // until a later style change.
                    liquid.contentView = content
                }
                // AppKit does not guarantee a non-zero frame when a content view
                // is first handed to NSGlassEffectView. Keep the host sized with
                // the glass surface so its controls remain drawable immediately.
                content.frame = liquid.bounds
                content.autoresizingMask = [.width, .height]
            } else {
                hostContentAboveMaterial()
            }
            liquid.cornerRadius = style.cornerRadius
            liquid.style = .regular
            liquid.tintColor = style.tintColor
            visual.isHidden = true
            liquid.isHidden = false
            return
        }

        liquid.contentView = nil
        if !backdrop.isFull {
            hostContentAboveMaterial()
        } else if content.superview !== visual {
            content.translatesAutoresizingMaskIntoConstraints = true
            visual.addSubview(content)
            content.frame = visual.bounds
            content.autoresizingMask = [.width, .height]
        }

        switch next {
        case CaptionStyle.clearGlass:
            visual.material = .underWindowBackground
            visual.layer?.backgroundColor = NSColor.clear.cgColor
        case CaptionStyle.solidGlass:
            visual.material = .hudWindow
            visual.layer?.backgroundColor = (style.tintColor
                                              ?? NSColor(white: 0.06, alpha: 1)).cgColor
        default:
            visual.material = .hudWindow
            visual.layer?.backgroundColor = NSColor.clear.cgColor
        }
        visual.isHidden = false
        liquid.isHidden = true
    }

    /// The Background setting below 100 %: the content leaves the material
    /// and sits directly on this view, above both material views, so fading
    /// them cannot fade it. At 100 % the content goes back inside the
    /// material exactly as before, so the full look is unchanged. The move
    /// happens only when the setting crosses 100 %, never per slider step.
    private func hostContentAboveMaterial() {
        guard content.superview !== self else { return }
        content.translatesAutoresizingMaskIntoConstraints = true
        if liquid.contentView === content {
            liquid.contentView = nil
        }
        addSubview(content, positioned: .above, relativeTo: nil)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
    }
}
