import AppKit
import Foundation
import SwiftUI

extension Notification.Name {
    /// The caption translation target (or translation engine) changed. A
    /// broadcast: every AppState follows it, and the caption session swaps
    /// its translator.
    static let syllivraTranslateTargetChanged = Notification.Name("SyllivraTranslateTargetChanged")
    static let syllivraCheckForUpdates = Notification.Name("SyllivraCheckForUpdates")
}

// MARK: - Window

/// The settings and transcripts window: OpenCode Desktop's layout, drawn by
/// the kit edge to edge under a transparent title bar. The traffic lights
/// stay and sit over the sidebar; the window has no toolbar.
///
/// Esc closes an open dialog; ⌘1…⌘5 switch panes.
final class SettingsChromeWindow: NSWindow {
    /// Esc with a dialog up. True when it was handled.
    var onEscape: (() -> Bool)?
    /// ⌘ and a digit: the pane at that place in the sidebar.
    var onPaneShortcut: ((Int) -> Bool)?

    override func cancelOperation(_ sender: Any?) {
        if onEscape?() != true { super.cancelOperation(sender) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, onEscape?() == true { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let digit = event.charactersIgnoringModifiers.flatMap(Int.init),
           onPaneShortcut?(digit) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
enum SettingsWindowController {
    private static var window: SettingsChromeWindow?
    static let settingsWindowIdentifier = NSUserInterfaceItemIdentifier("syllivra.settings")
    /// The frame AppKit saves and restores across launches.
    static let frameAutosaveName = "SyllivraSettingsWindow"
    /// Shared, so the menu bar can raise a specific dialog in this window.
    static let state = AppState(preferences: .standard)
    static let navigation = SettingsNavigation()
    static let modals = ModalCenter()

    static var selectedPane: SettingsPane { navigation.selection }

    static func openTranscript(_ session: SessionRef) {
        state.openTranscript(session)
        show(pane: .transcripts)
    }

    /// Open the window on a given pane.
    static func show(pane: SettingsPane) {
        navigation.selection = pane
        show()
    }

    static func show() {
        if let w = window {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            applyChrome(to: w)
            Task { await state.refresh() }
            return
        }
        let w = makeWindow(root: SettingsRootView(state: state, navigation: navigation, modals: modals))
        w.onEscape = { modals.handleEscape() }
        w.onPaneShortcut = { modals.isPresented ? false : navigation.select(position: $0) }
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        applyChrome(to: w)
        Task { await state.refresh() }
    }

    /// The window around `root`: full-size content, transparent title bar,
    /// saved frame, minimum size.
    static func makeWindow<Root: View>(root: Root) -> SettingsChromeWindow {
        let w = SettingsChromeWindow(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.identifier = settingsWindowIdentifier
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.isMovableByWindowBackground = false
        w.backgroundColor = .kit(\.bgDeep)
        w.contentMinSize = minimumSize
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []
        w.contentViewController = host
        w.setContentSize(defaultSize)
        if !w.setFrameUsingName(frameAutosaveName) { w.center() }
        w.setFrameAutosaveName(frameAutosaveName)
        return w
    }

    /// The title follows the pane on screen (Window menu, Mission Control,
    /// VoiceOver), though the title bar does not draw it.
    static func applyChrome(to window: NSWindow? = nil) {
        guard let w = window ?? self.window else { return }
        w.title = selectedPane.title
    }

    static let defaultSize = NSSize(width: 960, height: 680)
    /// Sidebar plus a transcript list and a readable detail.
    static let minimumSize = NSSize(width: 820, height: 520)
}

// MARK: - Navigation

enum SettingsPane: String, CaseIterable, Hashable, Identifiable {
    // Sidebar order: what is used most first. Raw values are stable names.
    case captions, translation, library, transcripts, general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .captions: String(localized: "Captions")
        case .translation: String(localized: "Translation")
        case .library: String(localized: "Models")
        case .transcripts: String(localized: "Transcripts")
        case .general: String(localized: "General")
        }
    }

    var symbol: String {
        switch self {
        case .captions: "captions.bubble"
        case .translation: "character.bubble"
        case .library: "shippingbox"
        case .transcripts: "text.document"
        case .general: "slider.horizontal.3"
        }
    }
}

/// Which pane shows. Arrow keys on a focused sidebar item and ⌘1…⌘5 move
/// it; the window title follows.
@MainActor
@Observable
final class SettingsNavigation {
    var selection: SettingsPane = .captions {
        didSet { if selection != oldValue { SettingsWindowController.applyChrome() } }
    }

    /// −1 moves down the sidebar, +1 up (a focused item's arrow keys).
    func step(_ by: Int) {
        let panes = SettingsPane.allCases
        guard let index = panes.firstIndex(of: selection) else { return }
        selection = panes[min(panes.count - 1, max(0, index - by))]
    }

    /// ⌘1…⌘5. False for a digit with no pane.
    @discardableResult
    func select(position: Int) -> Bool {
        let panes = SettingsPane.allCases
        guard (1...panes.count).contains(position) else { return false }
        selection = panes[position - 1]
        return true
    }
}

// MARK: - Root

/// The window's content: sidebar, the pane on its raised panel, and the
/// dialogs over both.
struct SettingsRootView: View {
    @Bindable var state: AppState
    @Bindable var navigation: SettingsNavigation
    var modals: ModalCenter

    @Environment(\.kitTheme) private var theme

    var body: some View {
        ModalHost(center: modals, state: state) {
            WindowShell {
                ForEach(SettingsPane.allCases) { pane in
                    SidebarItem(symbol: pane.symbol, title: pane.title, selected: navigation.selection == pane,
                                step: { navigation.step($0) }) {
                        navigation.selection = pane
                    }
                }
                Spacer(minLength: 0)
                SidebarFooter()
            } content: {
                pane(navigation.selection)
            }
        }
        .ignoresSafeArea()
        .frame(minWidth: SettingsWindowController.minimumSize.width,
               minHeight: SettingsWindowController.minimumSize.height)
    }

    @ViewBuilder
    private func pane(_ pane: SettingsPane) -> some View {
        switch pane {
        case .captions: CaptionsPane(state: state)
        case .translation: TranslationPane(state: state)
        case .library: ModelsPane(state: state)
        case .transcripts: TranscriptsPane(state: state)
        case .general: GeneralPane(state: state)
        }
    }
}

/// A settings pane: the 52 pt header, then titled sections of cards that
/// scroll under it.
struct SettingsPage<Actions: View, Content: View>: View {
    let title: String
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder actions: () -> Actions, @ViewBuilder content: () -> Content) {
        self.title = title
        self.actions = actions()
        self.content = content()
    }

    var body: some View {
        PaneHeader(title) { actions }
        KitScrollView {
            VStack(alignment: .leading, spacing: KitMetrics.sectionGap) { content }
                .padding(.horizontal, KitMetrics.edge)
                .padding(.vertical, KitMetrics.sectionGap)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension SettingsPage where Actions == EmptyView {
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.init(title, actions: { EmptyView() }, content: content)
    }
}

/// The sidebar's foot: the version, and Quit.
private struct SidebarFooter: View {
    @Environment(\.kitTheme) private var theme

    static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard let short else { return String(localized: "Development build") }
        return build.map { "\(short) (\($0))" } ?? short
    }

    var body: some View {
        HStack {
            Text(verbatim: Self.version)
                .kitType(TypeRole.meta.tabularFigures)
                .foregroundStyle(theme.textFaint)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .accessibilityLabel(Text(verbatim: String(localized: "Version \(Self.version)")))
            Spacer(minLength: KitSpace.s)
            KitButton(String(localized: "Quit Syllivra"), kind: .ghost, size: .row) {
                NSApp.terminate(nil)
            }
            .fixedSize()
            .layoutPriority(1)
        }
        .padding(.leading, 6)
    }
}
