import AppKit
import SwiftUI

/// The AppKit primitive under every kit control: it takes the pointer, the
/// keyboard focus and the accessibility role, and reports hover / press /
/// focus back so the SwiftUI drawing can follow. Controls draw themselves in
/// SwiftUI and put this on top with `.controlSurface(…)`.
///
/// Why AppKit: it gives every control the same, testable behaviour: Tab and
/// Full Keyboard Access reach it through the window's key view loop, Space and
/// Return press it, VoiceOver reads its role, label and value and can press,
/// increment or decrement it, and the hover state flips with no fade.
struct ControlState: Equatable {
    var hovered = false
    var pressed = false
    var focused = false
}

/// What a control tells AppKit about itself and how it reacts.
struct ControlBehavior {
    var role: NSAccessibility.Role = .button
    var subrole: NSAccessibility.Subrole?
    var label: String
    var value: String?
    var help: String?
    /// Shown when the pointer rests on the control; icon-only buttons name
    /// themselves here.
    var tooltip: String?
    var enabled = true
    /// Space and Return, a click, and VoiceOver's press.
    var press: (() -> Void)?
    /// Instead of `press`, for controls that open something anchored to
    /// themselves (a select's menu): receives the surface view.
    var present: ((NSView) -> Void)?
    /// Arrow keys and VoiceOver increment / decrement (sliders, segments).
    var step: ((_ by: Int) -> Void)?
    /// Pointer drags, as the fraction of the width under the pointer, with
    /// `done` on release (sliders).
    var drag: ((_ fraction: CGFloat, _ done: Bool) -> Void)?
}

extension View {
    /// Makes this view a control: `behavior` handles input and accessibility,
    /// `state` receives hover, press and focus. The view's own content is
    /// hidden from accessibility; the surface speaks for it.
    func controlSurface(_ behavior: ControlBehavior, state: Binding<ControlState>) -> some View {
        accessibilityHidden(true)
            .overlay(ControlSurfaceRepresentable(behavior: behavior, state: state))
    }
}

private struct ControlSurfaceRepresentable: NSViewRepresentable {
    let behavior: ControlBehavior
    @Binding var state: ControlState

    /// A control inside `.disabled(true)` (a window under a dialog) is
    /// disabled however it was built.
    private func effective(_ context: Context) -> ControlBehavior {
        var behavior = behavior
        behavior.enabled = behavior.enabled && context.environment.isEnabled
        return behavior
    }

    func makeNSView(context: Context) -> ControlSurfaceView {
        let view = ControlSurfaceView()
        view.behavior = effective(context)
        view.onState = { new in if state != new { state = new } }
        return view
    }

    func updateNSView(_ view: ControlSurfaceView, context: Context) {
        let behavior = effective(context)
        view.behavior = behavior
        view.onState = { new in if state != new { state = new } }
        if !behavior.enabled, view.window?.firstResponder === view {
            view.window?.makeFirstResponder(nil)
        }
    }
}

/// The NSView behind `controlSurface`. Internal so tests can drive it.
final class ControlSurfaceView: NSView {
    var behavior = ControlBehavior(label: "") {
        didSet {
            if toolTip != behavior.tooltip { toolTip = behavior.tooltip }
            if !behavior.enabled { setState { $0.hovered = false; $0.pressed = false } }
        }
    }
    var onState: ((ControlState) -> Void)?
    private(set) var state = ControlState()

    private func setState(_ change: (inout ControlState) -> Void) {
        var next = state
        change(&next)
        guard next != state else { return }
        state = next
        onState?(next)
    }

    override var isFlipped: Bool { true }

    // MARK: Focus

    override var acceptsFirstResponder: Bool { behavior.enabled }
    override var canBecomeKeyView: Bool {
        behavior.enabled && NSApp.isFullKeyboardAccessEnabled
    }
    override func becomeFirstResponder() -> Bool {
        setState { $0.focused = true }
        return true
    }
    override func resignFirstResponder() -> Bool {
        setState { $0.focused = false; $0.pressed = false }
        return true
    }
    // The SwiftUI layer draws the ring in `border_focus`.
    override var focusRingType: NSFocusRingType { get { .none } set {} }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        guard behavior.enabled else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 49, 36, 76: // Space, Return, keypad Enter; a held key presses once
            if event.isARepeat { return }
            if canActivate {
                setState { $0.pressed = true }
                activate()
                return
            }
        case 123, 125: // Left, Down
            if let step = behavior.step { step(-1); return }
        case 124, 126: // Right, Up
            if let step = behavior.step { step(1); return }
        default:
            break
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if [49, 36, 76].contains(event.keyCode) { setState { $0.pressed = false } }
        super.keyUp(with: event)
    }

    // MARK: Pointer

    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if behavior.enabled { setState { $0.hovered = true } }
    }

    override func mouseExited(with event: NSEvent) {
        setState { $0.hovered = false }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard behavior.enabled else { return }
        setState { $0.pressed = true }
        dragged(event, done: false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard behavior.enabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if behavior.drag == nil { setState { $0.pressed = inside } }
        dragged(event, done: false)
    }

    override func mouseUp(with event: NSEvent) {
        guard behavior.enabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        setState { $0.pressed = false }
        if behavior.drag != nil {
            dragged(event, done: true)
        } else if inside {
            activate()
        }
    }

    private func dragged(_ event: NSEvent, done: Bool) {
        guard let drag = behavior.drag, bounds.width > 0 else { return }
        let x = convert(event.locationInWindow, from: nil).x
        drag(min(1, max(0, x / bounds.width)), done)
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { behavior.role }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { behavior.subrole }
    override func accessibilityLabel() -> String? { behavior.label }
    override func accessibilityValue() -> Any? { behavior.value }
    override func accessibilityHelp() -> String? { behavior.help }
    override func isAccessibilityEnabled() -> Bool { behavior.enabled }
    override func isAccessibilityFocused() -> Bool { state.focused }

    override func accessibilityPerformPress() -> Bool {
        guard behavior.enabled, canActivate else { return false }
        activate()
        return true
    }

    private var canActivate: Bool { behavior.press != nil || behavior.present != nil }

    /// Presses the control as a click, Space, Return or VoiceOver would.
    func activate() {
        if let present = behavior.present { present(self) } else { behavior.press?() }
    }

    override func accessibilityPerformIncrement() -> Bool {
        guard behavior.enabled, let step = behavior.step else { return false }
        step(1)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        guard behavior.enabled, let step = behavior.step else { return false }
        step(-1)
        return true
    }
}

extension View {
    /// The kit's keyboard focus ring: 2 pt of `border_focus`, 2 pt outside
    /// the control's rounded silhouette, shown while `focused`.
    func kitFocusRing(_ focused: Bool, radius: CGFloat, offset: CGFloat = 2) -> some View {
        modifier(FocusRingModifier(focused: focused, radius: radius, offset: offset))
    }
}

private struct FocusRingModifier: ViewModifier {
    @Environment(\.kitTheme) private var theme
    let focused: Bool
    let radius: CGFloat
    let offset: CGFloat

    func body(content: Content) -> some View {
        content.overlay {
            if focused {
                RoundedRectangle(cornerRadius: radius + offset, style: .continuous)
                    .strokeBorder(theme.borderFocus, lineWidth: 2)
                    .padding(-offset)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct PreviewStateKey: EnvironmentKey {
    static let defaultValue: ControlState? = nil
}

extension EnvironmentValues {
    /// Draws every kit control below in this state instead of its live one,
    /// so a gallery can show hover, press and focus side by side.
    var kitPreviewState: ControlState? {
        get { self[PreviewStateKey.self] }
        set { self[PreviewStateKey.self] = newValue }
    }
}
