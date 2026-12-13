import AppKit
import SwiftUI

// MARK: - Model

/// The menu-bar panel's navigation over `StatusMenuModel`'s entries: which
/// page shows (the root or a pushed submenu), which row is highlighted, and
/// what a key does. No AppKit; the panel and the tests drive it.
@MainActor
@Observable
final class StatusPanelModel {
    typealias Entry = StatusMenuModel.Entry

    /// A pushed submenu: its title, found again by title when entries change.
    struct Page: Equatable {
        let title: String
        var entries: [Entry]
    }

    private(set) var entries: [Entry]
    private(set) var pushed: Page?
    /// Index into `rows`. Nil until the pointer or a key picks a row.
    var highlighted: Int?
    /// When the captioning session started, for the header's clock.
    private(set) var startedAt: Date?

    @ObservationIgnored private var typed = ""
    @ObservationIgnored private var typedAt = Date.distantPast

    init(entries: [Entry], startedAt: Date? = nil) {
        self.entries = entries
        self.startedAt = startedAt
    }

    /// The header: the leading status entry, on one line.
    var status: (title: String, recording: Bool)? {
        guard case let .status(title, recording) = entries.first else { return nil }
        return (title, recording)
    }

    /// The rows of the current page, without the header's status line.
    var rows: [Entry] {
        if let pushed { return pushed.entries }
        var body = entries
        if case .status = body.first { body.removeFirst() }
        if case .separator = body.first { body.removeFirst() }
        return body
    }

    /// New entries from the app (a status change, a download tick): the open
    /// page and the highlight stay where they are.
    func update(_ entries: [Entry], startedAt: Date?) {
        self.entries = entries
        self.startedAt = startedAt
        if let title = pushed?.title {
            pushed = submenu(titled: title).map { Page(title: title, entries: $0) }
        }
        if let highlighted, !isSelectable(highlighted) { self.highlighted = nil }
    }

    private func submenu(titled title: String) -> [Entry]? {
        for entry in entries {
            if case let .submenu(t, children) = entry, t == title { return children }
        }
        return nil
    }

    func isSelectable(_ index: Int) -> Bool {
        guard rows.indices.contains(index) else { return false }
        switch rows[index] {
        case let .action(_, _, _, enabled, _): return enabled
        case .submenu: return true
        case .status, .separator: return false
        }
    }

    private var selectable: [Int] { rows.indices.filter(isSelectable) }

    /// ↓ (+1) and ↑ (−1), wrapping like a menu. From nothing, ↓ picks the
    /// first row and ↑ the last.
    func move(_ by: Int) {
        let choices = selectable
        guard !choices.isEmpty else { highlighted = nil; return }
        guard let current = highlighted, let at = choices.firstIndex(of: current) else {
            highlighted = by > 0 ? choices.first : choices.last
            return
        }
        highlighted = choices[(at + by + choices.count) % choices.count]
    }

    /// Home and End.
    func moveToEnd(last: Bool) {
        highlighted = last ? selectable.last : selectable.first
    }

    /// Type-ahead: the next row whose title starts with what was typed
    /// within the last second.
    func typeAhead(_ text: String, now: Date = Date()) {
        if now.timeIntervalSince(typedAt) > MenuModel.typeaheadReset { typed = "" }
        typedAt = now
        typed += text.lowercased()
        let choices = selectable
        // A first letter moves past the current row; more letters refine it.
        var rotated = choices
        if let start = highlighted.flatMap({ choices.firstIndex(of: $0) }) {
            let from = typed.count == 1 ? start + 1 : start
            rotated = Array(choices[from...] + choices[..<from])
        }
        if let hit = rotated.first(where: { (rows[$0].title ?? "").lowercased().hasPrefix(typed) }) {
            highlighted = hit
        }
    }

    enum Outcome: Equatable {
        case perform(StatusMenuModel.Action)
        case pushed
        case nothing
    }

    /// Return, Space, a click: an action runs (and the panel closes); a
    /// submenu opens in place.
    func activate(_ index: Int? = nil) -> Outcome {
        guard let index = index ?? highlighted, isSelectable(index) else { return .nothing }
        switch rows[index] {
        case let .action(action, _, _, _, _):
            return .perform(action)
        case let .submenu(title, children):
            pushed = Page(title: title, entries: children)
            highlighted = selectable.first { if case let .action(_, _, _, _, checked) = rows[$0] { checked } else { false } }
                ?? selectable.first
            return .pushed
        default:
            return .nothing
        }
    }

    /// → on a submenu row opens it.
    func openSubmenu() -> Bool {
        guard let highlighted, case .submenu = rows[highlighted] else { return false }
        return activate(highlighted) == .pushed
    }

    /// ← and Esc on a submenu: back to the root, on the row that opened it.
    /// False at the root (Esc then closes the panel).
    @discardableResult
    func back() -> Bool {
        guard let title = pushed?.title else { return false }
        pushed = nil
        highlighted = rows.firstIndex { if case let .submenu(t, _) = $0 { t == title } else { false } }
        return true
    }

    /// The action a key equivalent names (⌘, for Settings), on any page.
    func action(forKey character: String, modifiers: NSEvent.ModifierFlags) -> StatusMenuModel.Action? {
        let flags = modifiers.intersection([.command, .option, .control, .shift])
        func search(_ entries: [Entry]) -> StatusMenuModel.Action? {
            for entry in entries {
                switch entry {
                case let .action(action, _, key?, enabled, _)
                    where enabled && key.character.lowercased() == character.lowercased() && key.modifiers == flags:
                    return action
                case let .submenu(_, children):
                    if let hit = search(children) { return hit }
                default: continue
                }
            }
            return nil
        }
        return search(entries)
    }
}

// MARK: - Placement

enum StatusPanelPlacement {
    /// Gap between the menu bar item and the panel's capsule.
    static let gap: CGFloat = 2

    /// The panel's frame for `size` under `anchor` (the status item, in
    /// screen coordinates), kept inside `visible` (that screen's visible
    /// frame): left-aligned with the item like a menu, pushed left near the
    /// right edge, never above the menu bar or below the Dock.
    static func frame(size: NSSize, anchor: NSRect, visible: NSRect) -> NSRect {
        let inset = KitCapsule.windowInset
        var x = anchor.minX - inset
        x = min(x, visible.maxX - size.width + inset)
        x = max(x, visible.minX - inset)
        var y = min(anchor.minY, visible.maxY) - gap - size.height + inset
        y = max(y, visible.minY)
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }
}

// MARK: - Panel

/// A borderless panel that takes key focus without activating the app, so
/// the app the user is in stays frontmost while the menu is open.
final class StatusPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    var onKeyEquivalent: ((NSEvent) -> Bool)?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false   // the capsule draws its own elevation
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace, .fullScreenAuxiliary]
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        onKeyEquivalent?(event) == true || super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        _ = onKey?(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                    windowNumber: windowNumber, context: nil, characters: "\u{1b}",
                                    charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!)
    }
}

/// The panel's root view: VoiceOver reads it as a menu.
final class StatusPanelContainer: NSView {
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .menu }
    override func accessibilityLabel() -> String? { "Syllivra" }
}

/// Opens, places, drives and closes the panel.
@MainActor
final class StatusPanelController {
    let model: StatusPanelModel
    private let panel = StatusPanel()
    private let host: NSHostingView<AnyView>
    private var anchor: (() -> (rect: NSRect, screen: NSRect)?)?
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    /// Runs an action; the panel is already closed.
    var perform: ((StatusMenuModel.Action) -> Void)?
    var onClose: (() -> Void)?

    var isOpen: Bool { panel.isVisible }

    init(entries: [StatusMenuModel.Entry]) {
        model = StatusPanelModel(entries: entries)
        host = NSHostingView(rootView: AnyView(EmptyView()))
        host.rootView = AnyView(StatusPanelView(model: model) { [weak self] index in self?.choose(index) })
        host.sizingOptions = [.intrinsicContentSize]
        let container = StatusPanelContainer()
        container.addSubview(host)
        host.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
            host.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        panel.contentView = container
        panel.onKey = { [weak self] in self?.handleKey($0) ?? false }
        panel.onKeyEquivalent = { [weak self] in self?.handleKeyEquivalent($0) ?? false }
    }

    /// When it last closed: a click on the status item that closed it (by
    /// taking key focus) must not open it again.
    private var closedAt = Date.distantPast

    /// Shows the panel under `anchor`, or closes it if it is open.
    func toggle(anchor: @escaping () -> (rect: NSRect, screen: NSRect)?) {
        if isOpen { close(); return }
        guard Date().timeIntervalSince(closedAt) > 0.3 else { return }
        open(anchor: anchor)
    }

    func open(anchor: @escaping () -> (rect: NSRect, screen: NSRect)?) {
        self.anchor = anchor
        model.highlighted = nil
        model.back()
        place()
        panel.makeKeyAndOrderFront(nil)
        installDismissal()
        NSAccessibility.post(element: panel, notification: .created)
    }

    func close() {
        guard isOpen else { return }
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers = []
        panel.orderOut(nil)
        closedAt = Date()
        onClose?()
    }

    func update(_ entries: [StatusMenuModel.Entry], startedAt: Date?) {
        model.update(entries, startedAt: startedAt)
        if isOpen { place() }
    }

    private func place() {
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard let anchor = anchor?() else { return }
        panel.setFrame(StatusPanelPlacement.frame(size: size, anchor: anchor.rect, visible: anchor.screen),
                       display: true)
    }

    /// Outside clicks, losing key focus and the app going inactive close it.
    private func installDismissal() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window !== self.panel else { return event }
                // A click on the status item toggles through its own action.
                if event.window?.className.contains("StatusBar") == true { return event }
                self.close()
                return event
            }
        }) { monitors.append(local) }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: panel,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
        // The panel does not activate the app, so another app coming
        // forward (⌘Tab) is the deactivation that matters.
        let workspace = NSWorkspace.shared.notificationCenter
        let activated = workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
        workspaceObservers.append(activated)
    }

    private func choose(_ index: Int) {
        switch model.activate(index) {
        case let .perform(action):
            close()
            perform?(action)
        case .pushed:
            place()
        case .nothing:
            break
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        switch Int(event.keyCode) {
        case 125: model.move(+1)
        case 126: model.move(-1)
        case 115, 116: model.moveToEnd(last: false)
        case 119, 121: model.moveToEnd(last: true)
        case 124: if model.openSubmenu() { place() }
        case 123: if model.back() { place() }
        case 53:
            if model.back() { place() } else { close() }
        case 36, 76, 49:
            if let index = model.highlighted { choose(index) }
        default:
            guard let text = event.charactersIgnoringModifiers, !text.isEmpty,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  text.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return false }
            model.typeAhead(text)
        }
        return true
    }

    /// A key equivalent shown in the panel. One that is also a global hot
    /// key can arrive twice; `HotKeyCenter.claim` drops the second.
    private func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        guard let character = event.charactersIgnoringModifiers,
              let action = model.action(forKey: character, modifiers: event.modifierFlags) else { return false }
        if let hotKey = action.hotKey, !HotKeyCenter.shared.claim(hotKey) { return true }
        close()
        perform?(action)
        return true
    }
}

// MARK: - View

/// The panel's drawing: a capsule with the status header and 44 pt rows.
struct StatusPanelView: View {
    let model: StatusPanelModel
    let choose: (Int) -> Void

    @Environment(\.kitTheme) private var theme

    var body: some View {
        CapsuleShell {
            VStack(spacing: 0) {
                header
                Rectangle().fill(theme.borderMuted).frame(height: KitMetrics.hair)
                VStack(spacing: KitCapsule.rowGap) {
                    ForEach(Array(model.rows.enumerated()), id: \.offset) { index, entry in
                        row(index, entry)
                    }
                }
                .padding(KitCapsule.rowInset)
            }
            .frame(width: KitCapsule.panelWidth)
        }
        .padding(KitCapsule.windowInset)
        .fixedSize()
    }

    @ViewBuilder
    private var header: some View {
        HStack(spacing: KitSpace.s) {
            if let page = model.pushed {
                PanelBackButton { model.back() }
                Text(verbatim: page.title).kitType(.label).foregroundStyle(theme.textBase).lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            } else if let status = model.status {
                StatusDot(color: status.recording ? theme.danger.fg
                              : (model.startedAt != nil ? theme.success.fg : theme.iconFaint),
                          pulsing: model.startedAt != nil)
                Text(verbatim: status.title)
                    .kitType(.label)
                    .foregroundStyle(theme.textBase)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(status.title)
                Spacer(minLength: KitSpace.s)
                if let started = model.startedAt {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text(verbatim: Self.clock(context.date.timeIntervalSince(started)))
                            .kitType(TypeRole.meta.tabularFigures)
                            .foregroundStyle(theme.textMuted)
                    }
                    .accessibilityLabel(Text(verbatim: String(localized: "Session time")))
                }
            }
        }
        .padding(.horizontal, KitCapsule.rowX + KitCapsule.rowInset)
        .frame(height: KitCapsule.headerHeight)
    }

    /// Elapsed session time: "4:12", "1:04:12".
    static func clock(_ seconds: TimeInterval) -> String {
        let t = max(0, Int(seconds))
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }

    @ViewBuilder
    private func row(_ index: Int, _ entry: StatusMenuModel.Entry) -> some View {
        switch entry {
        case .separator:
            Rectangle().fill(theme.borderMuted).frame(height: KitMetrics.hair)
                .padding(.horizontal, KitCapsule.rowX)
                .padding(.vertical, KitSpace.xs)
        case .status(let title, _):
            Text(verbatim: title).kitType(.description).foregroundStyle(theme.textMuted)
                .padding(.horizontal, KitCapsule.rowX)
        case let .action(action, title, key, enabled, checked):
            PanelRow(model: model, index: index, title: title,
                     symbol: model.pushed == nil ? action.symbol : nil,
                     lead: action == .toggleCaptions || action == .toggleBubble, enabled: enabled, checked: model.pushed != nil ? checked : nil,
                     trailing: nil, keys: key.map(Self.keycaps) ?? [], submenu: false) { choose(index) }
        case let .submenu(title, children):
            let current = children.first { if case let .action(_, _, _, _, checked) = $0 { checked } else { false } }
            PanelRow(model: model, index: index, title: title, symbol: "character.bubble",
                     lead: false, enabled: true, checked: nil, trailing: current?.title,
                     keys: [], submenu: true) { choose(index) }
        }
    }

    static func keycaps(_ key: StatusMenuModel.KeyEquivalent) -> [String] {
        var caps: [String] = []
        if key.modifiers.contains(.control) { caps.append("⌃") }
        if key.modifiers.contains(.option) { caps.append("⌥") }
        if key.modifiers.contains(.shift) { caps.append("⇧") }
        if key.modifiers.contains(.command) { caps.append("⌘") }
        caps.append(key.character.uppercased())
        return caps
    }
}

/// One 44 pt row: 16 pt glyph, title, and a trailing value, check or keys.
private struct PanelRow: View {
    let model: StatusPanelModel
    let index: Int
    let title: String
    let symbol: String?
    /// The lead action: `strong`, full ink. The rest are muted.
    let lead: Bool
    let enabled: Bool
    /// Nil: not a choice. True/false: a choice in a submenu.
    let checked: Bool?
    let trailing: String?
    let keys: [String]
    let submenu: Bool
    let action: () -> Void

    @Environment(\.kitTheme) private var theme
    @State private var live = ControlState()

    var body: some View {
        let highlighted = model.highlighted == index && enabled
        HStack(spacing: KitSpace.s) {
            if let checked {
                KitIcon("checkmark", color: theme.iconBase, size: 12)
                    .frame(width: KitMetrics.icon)
                    .opacity(checked ? 1 : 0)
            } else if let symbol {
                KitIcon(symbol, color: lead || highlighted ? theme.iconBase : theme.iconMuted, size: KitMetrics.icon)
                    .frame(width: KitMetrics.icon)
            }
            Text(verbatim: title)
                .kitType(lead ? .strong : .rowTitle)
                .foregroundStyle(lead || highlighted ? theme.textBase : theme.textMuted)
                .lineLimit(1)
            Spacer(minLength: KitSpace.s)
            if let trailing {
                Text(verbatim: trailing).kitType(.description).foregroundStyle(theme.textFaint).lineLimit(1)
            }
            if !keys.isEmpty {
                HStack(spacing: 2) { ForEach(keys, id: \.self) { KitKeycap($0) } }
                    .scaleEffect(0.85, anchor: .trailing)
            }
            if submenu {
                KitIcon("chevron.right", color: theme.iconMuted, size: 11)
            }
        }
        .padding(.horizontal, KitCapsule.rowX)
        .frame(height: KitCapsule.rowHeight)
        .background {
            if highlighted {
                RoundedRectangle(cornerRadius: KitCapsule.radius - KitCapsule.rowInset, style: .continuous)
                    .fill(live.pressed ? theme.pressed : theme.hover)
            }
        }
        .opacity(enabled ? 1 : 0.4)
        .controlSurface(ControlBehavior(role: .menuItem, label: title,
                                        value: checked == true ? String(localized: "Selected") : trailing,
                                        help: keys.isEmpty ? nil : keys.joined(),
                                        enabled: enabled, press: action), state: $live)
        .onChange(of: live.hovered) { _, hovered in
            if hovered && enabled { model.highlighted = index }
        }
    }
}

/// The submenu page's way back.
private struct PanelBackButton: View {
    let action: () -> Void
    var body: some View {
        KitIconButton("chevron.left", label: String(localized: "Back"), kind: .ghostMuted, action: action)
    }
}
