import AppKit
import SwiftUI

/// The containers every surface sits in.
///
/// - `WindowShell`: OpenCode Desktop's window: a `bg_deep` sidebar of
///   `SidebarItem`s and a raised, rounded `bg_base` content panel. Each pane
///   starts with a `PaneHeader` (52 pt, title, actions at the end, a
///   full-bleed hairline under it) and scrolls in a `KitScrollView`.
/// - `ModalShell`: a dialog over a scrim, entering at 0.96 scale with a fade.
/// - `CapsuleShell`: the floating capsule (menu-bar panel, caption bubble).
struct WindowShell<Sidebar: View, Content: View>: View {
    /// Space above the first sidebar item: room for the traffic lights.
    var sidebarTop: CGFloat = KitMetrics.sidebarTop
    @ViewBuilder var sidebar: Sidebar
    @ViewBuilder var content: Content

    init(sidebarTop: CGFloat = KitMetrics.sidebarTop, @ViewBuilder sidebar: () -> Sidebar,
         @ViewBuilder content: () -> Content) {
        self.sidebarTop = sidebarTop
        self.sidebar = sidebar()
        self.content = content()
    }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: KitMetrics.sidebarGap) { sidebar }
                .padding(.top, sidebarTop)
                .padding(.bottom, KitSpace.m)
                .padding(.horizontal, KitSpace.s)
                .frame(width: KitMetrics.sidebarWidth, alignment: .topLeading)
                .frame(maxHeight: .infinity, alignment: .top)
                .accessibilityElement(children: .contain)
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(RoundedRectangle(cornerRadius: KitRadius.lg, style: .continuous).fill(theme.bgBase))
                .clipShape(RoundedRectangle(cornerRadius: KitRadius.lg, style: .continuous))
                .kitElevation(.raised, radius: KitRadius.lg)
                .padding([.top, .trailing, .bottom], KitMetrics.panelInset)
        }
        .background(theme.bgDeep)
    }
}

/// One navigation row: 28 pt, icon and title, hover fill, `layer_02` while
/// its pane shows.
struct SidebarItem: View {
    let symbol: String
    let title: String
    let selected: Bool
    /// ↑/↓ (and ←/→) on a focused item: −1 moves down the list, +1 up.
    var step: ((Int) -> Void)?
    let action: () -> Void

    init(symbol: String, title: String, selected: Bool, step: ((Int) -> Void)? = nil,
         action: @escaping () -> Void) {
        self.symbol = symbol
        self.title = title
        self.selected = selected
        self.step = step
        self.action = action
    }

    @Environment(\.kitTheme) private var theme
    @State private var live = ControlState()
    @Environment(\.kitPreviewState) private var preview
    private var state: ControlState { preview ?? live }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: KitRadius.sm, style: .continuous)
        HStack(spacing: KitSpace.s) {
            KitIcon(symbol, color: selected ? theme.iconBase : theme.iconMuted)
            Text(verbatim: title)
                .kitType(.rowTitle)
                .foregroundStyle(selected ? theme.textBase : theme.textMuted)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .frame(height: KitMetrics.rowHeightCompact)
        .background {
            if selected { shape.fill(theme.layer02) }
            if state.pressed { shape.fill(theme.pressed) } else if state.hovered { shape.fill(theme.hover) }
        }
        .kitFocusRing(state.focused, radius: KitRadius.sm, offset: 0)
        .controlSurface(ControlBehavior(role: .radioButton, label: title, value: selected ? "1" : "0",
                                        press: action, step: step), state: $live)
    }
}

/// The pane's title bar: title, then actions at the end, between the page
/// edges; a full-bleed hairline below.
struct PaneHeader<Actions: View>: View {
    let title: String
    @ViewBuilder var actions: Actions

    init(_ title: String, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.actions = actions()
    }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: KitSpace.s) {
                Text(verbatim: title)
                    .kitType(.title)
                    .foregroundStyle(theme.textBase)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                actions
            }
            .padding(.horizontal, KitMetrics.edge)
            .frame(height: KitMetrics.headerHeight)
            KitDivider()
        }
    }
}

extension PaneHeader where Actions == EmptyView {
    init(_ title: String) { self.init(title) { EmptyView() } }
}

/// A dialog: scrim, then a `bg_base` panel (radius 10, overlay elevation)
/// with its title and footer on the text rail. Esc calls `dismiss`.
struct ModalShell<Content: View, Footer: View>: View {
    let title: String
    var width: KitModal.Width = .narrow
    let isPresented: Bool
    let dismiss: () -> Void
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    init(_ title: String, width: KitModal.Width = .narrow, isPresented: Bool, dismiss: @escaping () -> Void,
         @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.title = title
        self.width = width
        self.isPresented = isPresented
        self.dismiss = dismiss
        self.content = content()
        self.footer = footer()
    }

    @Environment(\.kitTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if isPresented {
                theme.scrim.color
                    .ignoresSafeArea()
                    .onTapGesture(perform: dismiss)
                    .accessibilityHidden(true)
                    .transition(.opacity)
                VStack(alignment: .leading, spacing: KitModal.gap) {
                    Text(verbatim: title)
                        .kitType(.title)
                        .foregroundStyle(theme.textBase)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, KitMetrics.rowX)
                    content
                    HStack(spacing: KitSpace.s) {
                        Spacer(minLength: 0)
                        footer
                    }
                    .padding(.horizontal, KitMetrics.rowX)
                }
                .padding(.top, KitModal.top)
                .padding(.bottom, KitModal.bottom)
                .padding(.horizontal, KitMetrics.rowX)
                .frame(width: width.rawValue)
                .background(RoundedRectangle(cornerRadius: KitRadius.xl, style: .continuous).fill(theme.bgBase))
                .kitElevation(.overlay, radius: KitRadius.xl)
                .padding(KitModal.margin)
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isModal)
                .onExitCommand(perform: dismiss)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: KitModal.enterScale)))
            }
        }
        .kitAnimation(KitMotion.overlay, value: isPresented)
    }
}

/// The capsule silhouette: radius 14, `bg_base`, a hairline `border_base`
/// and the overlay elevation. Leave `KitCapsule.windowInset` of transparent
/// window around it for the shadow.
struct CapsuleShell<Content: View>: View {
    @ViewBuilder var content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    @Environment(\.kitTheme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: KitCapsule.radius, style: .continuous)
        content
            .background(shape.fill(theme.bgBase))
            .clipShape(shape)
            .overlay(shape.strokeBorder(theme.borderBase, lineWidth: KitMetrics.hair))
            .kitElevation(.overlay, radius: KitCapsule.radius)
    }
}

/// A vertical scroll view whose scroll bar rests hidden, whatever the
/// system's "Show scroll bars" setting, and shows while scrolling or under
/// the pointer.
struct KitScrollView<Content: View>: View {
    @ViewBuilder var content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollView(.vertical) {
            content.background(OverlayScrollers())
        }
    }
}

/// Puts the enclosing `NSScrollView` into overlay scroller style, and again
/// whenever the system preference changes (AppKit resets it then).
private struct OverlayScrollers: NSViewRepresentable {
    func makeNSView(context: Context) -> ScrollerStyleView { ScrollerStyleView() }
    func updateNSView(_ view: ScrollerStyleView, context: Context) { view.apply() }

    final class ScrollerStyleView: NSView {
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            guard observer == nil else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                // AppKit applies the new preference after posting.
                DispatchQueue.main.async { self?.apply() }
            }
        }

        func apply() {
            guard let scroll = enclosingScrollView else { return }
            scroll.scrollerStyle = .overlay
            scroll.autohidesScrollers = true
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
