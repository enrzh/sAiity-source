import AppKit
import SwiftUI

/// A dropdown: the current value and a chevron, no field around it (in rows
/// and modals alike). It opens the kit's own menu under itself, right-aligned:
/// 28 pt rows, a check on the current choice, ↑/↓ to move, Return or Space to
/// choose, Esc or a click outside to close, and typing a name jumps to it.
///
/// `MenuModel` is the menu's keyboard logic, `KitMenuList` its drawing (the
/// gallery renders it open inline) and `KitMenuPanel` the window it floats in.
struct KitOption<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    /// Faint text after the title, such as what a choice resolves to.
    var detail: String?

    init(_ id: ID, _ title: String, detail: String? = nil) {
        self.id = id
        self.title = title
        self.detail = detail
    }
}

struct KitSelect<ID: Hashable>: View {
    /// What the select chooses ("Language"), for VoiceOver.
    let label: String
    let options: [KitOption<ID>]
    @Binding var selection: ID

    init(label: String, options: [KitOption<ID>], selection: Binding<ID>) {
        self.label = label
        self.options = options
        _selection = selection
    }

    @Environment(\.kitTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var colorScheme
    @State private var live = ControlState()
    @Environment(\.kitPreviewState) private var preview
    private var state: ControlState { preview ?? live }
    @State private var open = false

    private var current: String { options.first { $0.id == selection }?.title ?? "" }

    var body: some View {
        SelectTrigger(title: current, open: open, state: state)
            .opacity(enabled ? 1 : 0.5)
            .kitFocusRing(state.focused, radius: KitRadius.sm)
            .controlSurface(ControlBehavior(
                role: .popUpButton, label: label, value: current, enabled: enabled,
                present: { anchor in present(from: anchor) },
                step: { by in
                    // Arrows on a closed select step through the choices.
                    guard let index = options.firstIndex(where: { $0.id == selection }) else { return }
                    selection = options[min(options.count - 1, max(0, index + by))].id
                }), state: $live)
            // Ends on the control rail with its chevron, not its hover fill.
            .padding(.trailing, -KitSpace.s)
    }

    private func present(from anchor: NSView) {
        let model = MenuModel(titles: options.map(\.title),
                              selected: options.firstIndex { $0.id == selection })
        open = true
        KitMenuPanel.show(
            anchor: anchor, model: model,
            content: { model in
                KitMenuList(rows: options.map { MenuRow(title: $0.title, detail: $0.detail) }, model: model)
                    .environment(\.colorScheme, colorScheme)
            },
            choose: { index in selection = options[index].id },
            closed: { open = false })
    }
}

/// The closed select: value in `label` type, chevron in `icon_muted`.
struct SelectTrigger: View {
    let title: String
    let open: Bool
    let state: ControlState

    @Environment(\.kitTheme) private var theme

    var body: some View {
        HStack(spacing: KitSpace.xs) {
            Text(verbatim: title).kitType(.label).foregroundStyle(theme.textBase).lineLimit(1)
            KitIcon(open ? "chevron.up" : "chevron.down", color: theme.iconMuted, size: 12)
                .frame(width: KitMetrics.icon, height: KitMetrics.icon)
        }
        .padding(.leading, KitSpace.s)
        .padding(.trailing, KitSpace.xs)
        .frame(height: KitMetrics.rowControlHeight)
        .background {
            if state.hovered || state.pressed || open {
                RoundedRectangle(cornerRadius: KitRadius.sm, style: .continuous)
                    .fill(state.pressed ? theme.pressed : theme.hover)
            }
        }
    }
}

/// Keyboard state of an open menu: the highlighted row and the typed prefix.
@Observable
final class MenuModel {
    let titles: [String]
    let selected: Int?
    var highlighted: Int?
    private var typed = ""
    private var typedAt = Date.distantPast
    /// Typing more than this long after the last key starts a new search.
    static let typeaheadReset: TimeInterval = 1

    init(titles: [String], selected: Int?) {
        self.titles = titles
        self.selected = selected
        highlighted = selected ?? (titles.isEmpty ? nil : 0)
    }

    func move(_ by: Int) {
        guard !titles.isEmpty else { return }
        guard let current = highlighted else { highlighted = by > 0 ? 0 : titles.count - 1; return }
        highlighted = min(titles.count - 1, max(0, current + by))
    }

    func moveToEnd(_ last: Bool) { highlighted = titles.isEmpty ? nil : (last ? titles.count - 1 : 0) }

    /// Type-to-select: highlights the first title starting with what was
    /// typed in quick succession (case- and diacritic-insensitive).
    func type(_ characters: String, at now: Date = Date()) {
        if now.timeIntervalSince(typedAt) > Self.typeaheadReset { typed = "" }
        typedAt = now
        typed += characters
        let match = titles.firstIndex {
            $0.range(of: typed, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
        }
        if let match { highlighted = match }
    }
}

struct MenuRow {
    let title: String
    var detail: String?
    /// A destructive choice: drawn in `danger`, and always the last row.
    var destructive = false
}

/// The open menu's surface and rows.
struct KitMenuList: View {
    let rows: [MenuRow]
    let model: MenuModel

    static let padding: CGFloat = 4

    @Environment(\.kitTheme) private var theme
    @Environment(\.kitMenuChoose) private var choose

    var body: some View {
        let list = VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                row(index)
            }
        }
        .padding(Self.padding)
        Group {
            if rows.count > KitMetrics.menuMaxRows {
                KitScrollView {
                    list
                }
                .frame(height: CGFloat(KitMetrics.menuMaxRows) * KitMetrics.rowHeightCompact + 2 * Self.padding)
            } else {
                list
            }
        }
        .frame(minWidth: KitMetrics.menuMinWidth)
        .background(RoundedRectangle(cornerRadius: KitRadius.md, style: .continuous).fill(theme.bgBase))
        .kitElevation(.floating, radius: KitRadius.md)
    }

    private func row(_ index: Int) -> some View {
        let row = rows[index]
        return HStack(spacing: KitSpace.s) {
            Text(verbatim: row.title).kitType(.rowTitle)
                .foregroundStyle(row.destructive ? theme.danger.fg : theme.textBase).lineLimit(1)
            Spacer(minLength: KitSpace.l)
            if let detail = row.detail {
                Text(verbatim: detail).kitType(.meta).foregroundStyle(theme.textFaint).lineLimit(1)
            }
            KitIcon("checkmark", color: theme.iconBase, size: 12)
                .opacity(index == model.selected ? 1 : 0)
        }
        .padding(.horizontal, KitSpace.s)
        .frame(height: KitMetrics.rowHeightCompact)
        .background {
            if model.highlighted == index {
                RoundedRectangle(cornerRadius: KitRadius.sm, style: .continuous).fill(theme.hover)
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in if inside { model.highlighted = index } }
        .onTapGesture { choose?(index) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: row.title))
        .accessibilityAddTraits(index == model.selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { choose?(index) }
    }
}

/// The borderless window an open menu floats in, under its trigger and
/// right-aligned with it. It takes the keyboard while open, closes on a
/// choice, Esc or a click anywhere else, and gives focus back.
final class KitMenuPanel: NSPanel {
    private var model: MenuModel?
    private var choose: ((Int) -> Void)?
    private var closed: (() -> Void)?
    private weak var anchor: NSView?
    private var outsideClick: Any?
    private static var current: KitMenuPanel?

    override var canBecomeKey: Bool { true }

    static func show<Content: View>(anchor: NSView, model: MenuModel,
                                    content: (MenuModel) -> Content,
                                    choose: @escaping (Int) -> Void, closed: @escaping () -> Void) {
        current?.dismiss()
        guard let window = anchor.window else { return }
        let panel = KitMenuPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.isReleasedWhenClosed = false
        panel.appearance = window.effectiveAppearance
        panel.model = model
        panel.anchor = anchor
        panel.closed = closed
        panel.choose = { [weak panel] index in
            choose(index)
            panel?.dismiss()
        }
        // Room for the floating elevation around the surface.
        let margin: CGFloat = 24
        let list = content(model).environment(\.kitMenuChoose, { [weak panel] in panel?.choose?($0) })
        let host = NSHostingView(rootView: list.padding(margin))
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let anchorRect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        var origin = CGPoint(x: anchorRect.maxX - size.width + margin,
                             y: anchorRect.minY - KitSpace.xs - size.height + margin)
        if let screen = window.screen?.visibleFrame, origin.y < screen.minY - margin {
            origin.y = anchorRect.maxY + KitSpace.xs - margin
        }
        panel.contentView = host
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        panel.outsideClick = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak panel] event in
            if let panel, event.window !== panel { panel.dismiss() }
            return event
        }
        current = panel
    }

    func dismiss() {
        guard isVisible || Self.current === self else { return }
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        outsideClick = nil
        parent?.removeChildWindow(self)
        orderOut(nil)
        if let anchor, let window = anchor.window, anchor.canBecomeKeyView || window.firstResponder === anchor {
            window.makeFirstResponder(anchor)
        }
        anchor?.window?.makeKey()
        if Self.current === self { Self.current = nil }
        closed?()
        closed = nil
    }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }

    override func keyDown(with event: NSEvent) {
        guard let model else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 125: model.move(1)
        case 126: model.move(-1)
        case 115: model.moveToEnd(false)
        case 119: model.moveToEnd(true)
        case 53: dismiss()
        case 36, 76, 49:
            if let index = model.highlighted { choose?(index) }
        default:
            let typed = event.charactersIgnoringModifiers ?? ""
            if !typed.isEmpty, typed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                model.type(typed)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}

private struct MenuChooseKey: EnvironmentKey {
    static let defaultValue: ((Int) -> Void)? = nil
}

extension EnvironmentValues {
    /// Set by `KitMenuPanel` so a `KitMenuList` inside it can report a click.
    var kitMenuChoose: ((Int) -> Void)? {
        get { self[MenuChooseKey.self] }
        set { self[MenuChooseKey.self] = newValue }
    }
}
