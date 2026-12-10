import AppKit
import SwiftUI

/// Settings content: titled sections of raised cards whose rows are split by
/// hairlines on the row inset.
///
/// A page is `KitSection`s 24 apart on the page's edge. Each row is one of:
/// - `SettingRow`: title (and optional description) with any control on the
///   right; 48 pt, or 60 pt with a description. Give the description a tone
///   for errors or progress.
/// - `ToggleRow`: a row that is one switch: the whole row presses and takes
///   focus, the switch shows the state. A row never paints a hover fill.
/// - `LinkRow`: a value that opens something else (a sheet, a pane), drawn as
///   the value and a trailing chevron.
/// Every row can lead with a 16 pt icon that sits on the title's line.
struct KitCard<Content: View>: View {
    @ViewBuilder var content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { rows in
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { KitDivider().padding(.horizontal, KitMetrics.rowX) }
                    row
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: KitRadius.lg, style: .continuous).fill(theme.bgBase))
        .kitElevation(.raised, radius: KitRadius.lg)
    }
}

/// A hairline in `border_muted`.
struct KitDivider: View {
    @Environment(\.kitTheme) private var theme

    var body: some View {
        Rectangle().fill(theme.borderMuted).frame(height: KitMetrics.hair).accessibilityHidden(true)
    }
}

/// A section label above its card, with an optional control on the label's
/// line (a status, an Add button). VoiceOver moves between sections by it.
struct KitSection<Content: View, Accessory: View>: View {
    let title: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title
        self.accessory = accessory()
        self.content = content()
    }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: KitMetrics.labelGap) {
            HStack(spacing: KitSpace.s) {
                Text(verbatim: title)
                    .kitType(.label)
                    .foregroundStyle(theme.textMuted)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                accessory
            }
            .frame(height: 16)
            KitCard { content }
        }
    }
}

extension KitSection where Accessory == EmptyView {
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.init(title, accessory: { EmptyView() }, content: content)
    }
}

/// Title, optional description and a control, on the row's rails.
struct SettingRow<Control: View>: View {
    let symbol: String?
    let title: String
    let description: String?
    var descriptionTone: Tone = .neutral
    @ViewBuilder var control: Control

    init(symbol: String? = nil, title: String, description: String? = nil, descriptionTone: Tone = .neutral,
         @ViewBuilder control: () -> Control) {
        self.symbol = symbol
        self.title = title
        self.description = description
        self.descriptionTone = descriptionTone
        self.control = control()
    }

    var body: some View {
        RowLayout(symbol: symbol, title: title, description: description, descriptionTone: descriptionTone) {
            control
        }
    }
}

/// A row that is one switch.
struct ToggleRow: View {
    let symbol: String?
    let title: String
    let description: String?
    @Binding var isOn: Bool

    init(symbol: String? = nil, title: String, description: String? = nil, isOn: Binding<Bool>) {
        self.symbol = symbol
        self.title = title
        self.description = description
        _isOn = isOn
    }

    @Environment(\.isEnabled) private var enabled
    @State private var live = ControlState()
    @Environment(\.kitPreviewState) private var preview
    private var state: ControlState { preview ?? live }

    var body: some View {
        RowLayout(symbol: symbol, title: title, description: description, descriptionTone: .neutral) {
            SwitchTrack(isOn: isOn, state: state)
                .opacity(enabled ? 1 : 0.5)
                .kitFocusRing(state.focused, radius: SwitchTrack.height / 2)
        }
        .contentShape(Rectangle())
        .controlSurface(.toggle(label: title, isOn: $isOn, enabled: enabled, help: description), state: $live)
    }
}

/// A row whose value opens something else.
struct LinkRow: View {
    let symbol: String?
    let title: String
    let value: String
    let action: () -> Void

    init(symbol: String? = nil, title: String, value: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.title = title
        self.value = value
        self.action = action
    }

    @Environment(\.kitTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @State private var live = ControlState()
    @Environment(\.kitPreviewState) private var preview
    private var state: ControlState { preview ?? live }

    var body: some View {
        RowLayout(symbol: symbol, title: title, description: nil, descriptionTone: .neutral) {
            HStack(spacing: KitSpace.xs) {
                Text(verbatim: value).kitType(.label).foregroundStyle(theme.textBase).lineLimit(1)
                KitIcon("chevron.right", color: theme.iconMuted, size: 12)
                    .frame(width: KitMetrics.icon, height: KitMetrics.icon)
            }
            .padding(.leading, KitSpace.s)
            .padding(.trailing, KitSpace.xs)
            .frame(height: KitMetrics.rowControlHeight)
            .background {
                if state.hovered || state.pressed {
                    RoundedRectangle(cornerRadius: KitRadius.sm, style: .continuous)
                        .fill(state.pressed ? theme.pressed : theme.hover)
                }
            }
            .opacity(enabled ? 1 : 0.5)
            .kitFocusRing(state.focused, radius: KitRadius.sm)
            .controlSurface(ControlBehavior(label: title, value: value, enabled: enabled, press: action), state: $live)
            .padding(.trailing, -KitSpace.s)
        }
    }
}

/// The shared row geometry: 16 pt inset, icon column 28, text, then the
/// control; 48 pt high, 60 with a description. The icon sits on the
/// title's line, a little below its middle, never between title and
/// description.
private struct RowLayout<Control: View>: View {
    let symbol: String?
    let title: String
    let description: String?
    let descriptionTone: Tone
    @ViewBuilder var control: Control

    @Environment(\.kitTheme) private var theme

    var body: some View {
        let described = description != nil
        HStack(alignment: .center, spacing: KitSpace.xl) {
            HStack(alignment: described ? .top : .center, spacing: KitMetrics.iconLead - KitMetrics.icon) {
                if let symbol {
                    KitIcon(symbol, color: theme.iconBase)
                        .padding(.top, described ? 4 : 1)
                }
                VStack(alignment: .leading, spacing: KitMetrics.titleGap) {
                    Text(verbatim: title).kitType(.rowTitle).foregroundStyle(theme.textBase)
                    if let description {
                        Text(verbatim: description)
                            .kitType(.description)
                            .foregroundStyle(descriptionTone == .neutral ? theme.textMuted : descriptionTone.ink(theme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            .frame(minWidth: KitMetrics.copyMinWidth, maxWidth: .infinity, alignment: .leading)
            control
        }
        .padding(.horizontal, KitMetrics.rowX)
        .padding(.vertical, KitMetrics.rowY)
        .frame(minHeight: described ? KitMetrics.rowHeightDescribed : KitMetrics.rowHeight)
    }
}
