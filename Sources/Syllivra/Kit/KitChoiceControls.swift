import AppKit
import SwiftUI

/// On/off, a value on a range, and a few exclusive choices.
///
/// `KitSwitch` is a free-standing switch with its own label for VoiceOver.
/// Inside a settings row use `ToggleRow` instead: the whole row presses and
/// the switch only shows the state. `KitSlider` is a track with its value
/// after it, for a row that already names it. `KitSegmented` holds two to
/// four short, exclusive choices in equal segments sized to the longest.
struct KitSwitch: View {
    @Binding var isOn: Bool
    let label: String

    init(isOn: Binding<Bool>, label: String) {
        _isOn = isOn
        self.label = label
    }

    @Environment(\.isEnabled) private var enabled
    @State private var live = ControlState()
    @Environment(\.kitPreviewState) private var preview
    private var state: ControlState { preview ?? live }

    var body: some View {
        SwitchTrack(isOn: isOn, state: state)
            .opacity(enabled ? 1 : 0.5)
            .kitFocusRing(state.focused, radius: SwitchTrack.height / 2)
            .controlSurface(.toggle(label: label, isOn: $isOn, enabled: enabled), state: $live)
    }
}

extension ControlBehavior {
    /// A switch: VoiceOver reads "switch", on or off, and presses to flip it.
    static func toggle(label: String, isOn: Binding<Bool>, enabled: Bool, help: String? = nil) -> ControlBehavior {
        ControlBehavior(role: .checkBox, subrole: .switch, label: label, value: isOn.wrappedValue ? "1" : "0",
                        help: help, enabled: enabled, press: { isOn.wrappedValue.toggle() })
    }
}

/// The switch's drawing: a 36×16 capsule track with a 21×14 knob 1 pt in
/// (the size of macOS's mini `NSSwitch`, which the reference measures). The
/// knob stretches toward the middle under the pointer and further while
/// pressed.
struct SwitchTrack: View {
    static let width: CGFloat = 36
    static let height: CGFloat = 16
    static let knobWidth: CGFloat = 21
    static let knobHeight: CGFloat = 14
    static let inset: CGFloat = 1

    let isOn: Bool
    let state: ControlState

    @Environment(\.kitTheme) private var theme

    var body: some View {
        let stretch: CGFloat = state.pressed ? 5 : state.hovered ? 2 : 0
        let base = isOn ? theme.bgAccent : theme.layer04
        let overlay = isOn ? theme.contrastHover : theme.hover
        let knob = isOn ? theme.knobOn : theme.knob
        let w = Self.knobWidth + stretch
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule().fill(base)
            Capsule().fill(LinearGradient(colors: [theme.white(0).color, theme.white(isOn ? 0.1 : 0.2).color],
                                          startPoint: .top, endPoint: .bottom))
            if state.hovered || state.pressed { Capsule().fill(overlay) }
            Capsule()
                .fill(LinearGradient(colors: [theme.white(1).color, knob.color], startPoint: .top, endPoint: .bottom))
                .overlay(Capsule().strokeBorder(theme.white(1), lineWidth: 0.5))
                .frame(width: w, height: Self.knobHeight)
                .kitElevation(.elements, radius: Self.knobHeight / 2)
                .padding(Self.inset)
        }
        .frame(width: Self.width, height: Self.height)
        .kitElevation(isOn ? .switchOn : .switchOff, radius: Self.height / 2)
        .kitAnimation(KitMotion.control, value: isOn)
        .kitAnimation(KitMotion.control, value: stretch)
    }
}

/// A slider for a row that already names it: the track, then the value.
struct KitSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let label: String
    /// The value as the row shows and VoiceOver reads it ("60 %").
    let display: String
    /// What VoiceOver reads instead of `display`, when the short form is
    /// not a word ("60 %" → "60 percent").
    var spoken: String?
    var width: CGFloat = 160
    /// Arrow keys and VoiceOver move by this much.
    var step: Double

    init(value: Binding<Double>, in range: ClosedRange<Double> = 0...1, label: String, display: String,
         spoken: String? = nil, width: CGFloat = 160, step: Double? = nil) {
        _value = value
        self.range = range
        self.label = label
        self.display = display
        self.spoken = spoken
        self.width = width
        self.step = step ?? (range.upperBound - range.lowerBound) / 20
    }

    static let knob: CGFloat = 14
    static let rail: CGFloat = 4

    @Environment(\.kitTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @State private var live = ControlState()
    @Environment(\.kitPreviewState) private var preview
    private var state: ControlState { preview ?? live }

    var body: some View {
        let span = range.upperBound - range.lowerBound
        let fraction = span > 0 ? CGFloat((value - range.lowerBound) / span).clamped : 0
        let travel = width - Self.knob
        HStack(spacing: KitSpace.s) {
            ZStack(alignment: .leading) {
                Capsule().fill(theme.layer03).frame(height: Self.rail)
                Capsule().fill(theme.textAccent).frame(width: travel * fraction + Self.knob / 2, height: Self.rail)
                Circle()
                    .fill(theme.knob)
                    .overlay(Circle().strokeBorder(theme.borderStrong, lineWidth: KitMetrics.hair))
                    .frame(width: Self.knob, height: Self.knob)
                    .overlay { if state.hovered || state.pressed { Circle().fill(theme.hover) } }
                    .kitFocusRing(state.focused, radius: Self.knob / 2)
                    .offset(x: travel * fraction)
            }
            .frame(width: width, height: 22)
            .contentShape(Rectangle())
            .controlSurface(ControlBehavior(
                role: .slider, label: label, value: spoken ?? display, enabled: enabled,
                step: { by in value = (value + Double(by) * step).clamped(to: range) },
                drag: { x, _ in
                    let knobFraction = (x * width - Self.knob / 2) / max(1, travel)
                    value = range.lowerBound + Double(knobFraction.clamped) * span
                }), state: $live)
            Text(verbatim: display)
                .kitType(TypeRole.description.tabularFigures)
                .foregroundStyle(theme.textFaint)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 44, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .opacity(enabled ? 1 : 0.5)
    }
}

/// Two to four exclusive choices.
struct KitSegmented<ID: Hashable>: View {
    let label: String
    let options: [(id: ID, title: String)]
    @Binding var selection: ID

    init(label: String, options: [(id: ID, title: String)], selection: Binding<ID>) {
        self.label = label
        self.options = options
        _selection = selection
    }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        EqualWidthRow {
            ForEach(options.indices, id: \.self) { index in
                Segment(title: options[index].title, selected: options[index].id == selection, groupLabel: label,
                        select: { selection = options[index].id },
                        step: { by in
                            let next = min(options.count - 1, max(0, index + by))
                            selection = options[next].id
                        })
            }
        }
        .background(RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous).fill(theme.layer01))
        .overlay(RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous)
            .strokeBorder(theme.borderBase, lineWidth: KitMetrics.hair))
    }

    private struct Segment: View {
        let title: String
        let selected: Bool
        let groupLabel: String
        let select: () -> Void
        let step: (Int) -> Void

        @Environment(\.kitTheme) private var theme
        @Environment(\.isEnabled) private var enabled
        @State private var live = ControlState()
        @Environment(\.kitPreviewState) private var preview
        private var state: ControlState { preview ?? live }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous)
            Text(verbatim: title)
                .kitType(.rowTitle)
                .lineLimit(1)
                .foregroundStyle(selected || state.hovered ? theme.textBase : theme.textMuted)
                .padding(.horizontal, KitSpace.m)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background {
                    if selected {
                        shape.fill(theme.bgBase).overlay(shape.strokeBorder(theme.borderStrong, lineWidth: KitMetrics.hair))
                    } else if state.hovered {
                        shape.fill(theme.hover)
                    }
                }
                .opacity(enabled ? 1 : 0.45)
                .kitFocusRing(state.focused, radius: KitRadius.md - 2, offset: -2)
                .controlSurface(ControlBehavior(role: .radioButton, label: title, value: selected ? "1" : "0",
                                                help: groupLabel, enabled: enabled, press: select, step: step),
                                state: $live)
        }
    }
}

/// Lays its children out side by side, each as wide as the widest.
private struct EqualWidthRow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let width = sizes.map(\.width).max() ?? 0
        return CGSize(width: width * CGFloat(subviews.count), height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: bounds.minX + CGFloat(index) * width, y: bounds.minY),
                          proposal: ProposedViewSize(width: width, height: bounds.height))
        }
    }
}

extension CGFloat {
    var clamped: CGFloat { Swift.min(1, Swift.max(0, self)) }
}

extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double { Swift.min(range.upperBound, Swift.max(range.lowerBound, self)) }
}
