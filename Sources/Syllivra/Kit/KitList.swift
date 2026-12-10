import AppKit
import SwiftUI

/// List + detail pieces: a search field over a list, the list's two-line
/// items, group labels, and a glyph button that opens a kit menu (a detail
/// header's export and overflow actions).
///
/// Items have no hover fill: they select on press, and the selected item
/// fills with `pressed`. The list itself takes the keyboard (↑/↓ move the
/// selection); see `KitListKeys`.
struct KitSearchField: View {
    let label: String
    @Binding var text: String

    init(label: String, text: Binding<String>) {
        self.label = label
        _text = text
    }

    @Environment(\.kitTheme) private var theme
    @FocusState private var editing: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous)
        HStack(spacing: KitSpace.s) {
            KitIcon("magnifyingglass", color: theme.iconMuted)
            TextField(text: $text, prompt: Text(verbatim: label).foregroundStyle(theme.textFaint)) {
                Text(verbatim: label)
            }
            .textFieldStyle(.plain)
            .font(TypeRole.rowTitle.font)
            .tracking(TypeRole.rowTitle.tracking)
            .foregroundStyle(theme.textBase)
            .focused($editing)
            .focusEffectDisabled()
            .onExitCommand { text = "" }
            if !text.isEmpty {
                KitIconButton("xmark", label: String(localized: "Clear search"), size: .row) { text = "" }
                    .padding(.trailing, -KitSpace.xs)
            }
        }
        .padding(.horizontal, KitSpace.s + 2)
        .frame(height: KitSearchField.height)
        .background(shape.fill(theme.bgBase))
        .kitElevation(.input, radius: KitRadius.md)
        .overlay {
            if editing { shape.strokeBorder(theme.borderFocus, lineWidth: 1).allowsHitTesting(false) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isSearchField)
    }

    static let height: CGFloat = 32
}

/// One two-line item of a list + detail list: title and a time on the first
/// line, meta under it. 52 pt.
struct KitListItem: View {
    let title: String
    let meta: String
    var time: String?
    var metaTone: Tone = .neutral
    let selected: Bool
    /// ↑/↓ on a focused item: −1 is the next item, +1 the previous.
    var step: ((Int) -> Void)?
    let action: () -> Void

    init(title: String, meta: String, time: String? = nil, metaTone: Tone = .neutral, selected: Bool,
         step: ((Int) -> Void)? = nil, action: @escaping () -> Void) {
        self.title = title
        self.meta = meta
        self.time = time
        self.metaTone = metaTone
        self.selected = selected
        self.step = step
        self.action = action
    }

    static let height: CGFloat = 52
    /// Text inset from the fill: under the search field's icon.
    static let textInset: CGFloat = 10

    @Environment(\.kitTheme) private var theme
    @State private var live = ControlState()

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous)
        VStack(alignment: .leading, spacing: KitSpace.xs) {
            HStack(alignment: .firstTextBaseline, spacing: KitSpace.s) {
                Text(verbatim: title).kitType(.strong).foregroundStyle(theme.textBase)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if let time {
                    Text(verbatim: time).kitType(TypeRole.meta.tabularFigures).foregroundStyle(theme.textFaint)
                        .lineLimit(1).fixedSize()
                }
            }
            Text(verbatim: meta).kitType(.description)
                .foregroundStyle(metaTone == .neutral ? theme.textMuted : metaTone.ink(theme))
                .lineLimit(1).truncationMode(.tail)
        }
        .padding(.horizontal, Self.textInset)
        .frame(maxWidth: .infinity, minHeight: Self.height, alignment: .leading)
        .background { if selected { shape.fill(theme.pressed) } }
        .kitFocusRing(live.focused, radius: KitRadius.md, offset: 0)
        .contentShape(shape)
        .controlSurface(ControlBehavior(role: .row, label: title, value: meta, press: action, step: step), state: $live)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A group's name over its items ("Today", "3 matches").
struct KitGroupLabel: View {
    let title: String

    init(_ title: String) { self.title = title }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        Text(verbatim: title)
            .kitType(.smallMedium)
            .foregroundStyle(theme.textFaint)
            .padding(.horizontal, KitListItem.textInset)
            .padding(.top, KitSpace.m)
            .padding(.bottom, KitSpace.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// One choice of a `KitMenuButton`.
struct KitMenuItem {
    let title: String
    var destructive = false
    var checked = false
    var enabled = true
    let action: () -> Void

    init(_ title: String, destructive: Bool = false, checked: Bool = false, enabled: Bool = true,
         action: @escaping () -> Void) {
        self.title = title
        self.destructive = destructive
        self.checked = checked
        self.enabled = enabled
        self.action = action
    }
}

/// A muted glyph button that opens a kit menu under itself (a detail
/// header's Export and overflow actions). Destructive choices go last and
/// draw in `danger`.
struct KitMenuButton: View {
    let symbol: String
    let label: String
    let items: () -> [KitMenuItem]

    init(_ symbol: String, label: String, items: @escaping () -> [KitMenuItem]) {
        self.symbol = symbol
        self.label = label
        self.items = items
    }

    @Environment(\.kitTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var colorScheme
    @State private var live = ControlState()
    @State private var open = false

    var body: some View {
        let skin = ButtonSkin(.ghost, theme)
        KitIcon(symbol, color: live.hovered || live.pressed || open ? theme.iconBase : theme.iconMuted)
            .frame(width: 28, height: 28)
            .background(ButtonSurface(skin: skin, state: open ? ControlState(hovered: true) : live,
                                      radius: KitRadius.md))
            .opacity(enabled ? 1 : skin.disabledOpacity)
            .kitFocusRing(live.focused, radius: KitRadius.md)
            .controlSurface(ControlBehavior(role: .menuButton, label: label, enabled: enabled,
                                            present: { anchor in present(from: anchor) }), state: $live)
    }

    private func present(from anchor: NSView) {
        let choices = items().filter(\.enabled)
        guard !choices.isEmpty else { return }
        let model = MenuModel(titles: choices.map(\.title), selected: choices.firstIndex(where: \.checked))
        open = true
        KitMenuPanel.show(
            anchor: anchor, model: model,
            content: { model in
                KitMenuList(rows: choices.map { MenuRow(title: $0.title, destructive: $0.destructive) },
                            model: model)
                    .environment(\.colorScheme, colorScheme)
            },
            choose: { index in choices[index].action() },
            closed: { open = false })
    }
}
