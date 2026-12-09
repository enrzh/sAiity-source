import AppKit
import Foundation
import SwiftUI

extension Notification.Name {
    /// The caption translation target (or translation engine) changed. A
    /// broadcast: every AppState follows it, and the caption session swaps
    /// its translator.
    static let syllivraTranslateTargetChanged = Notification.Name("SyllivraTranslateTargetChanged")
    static let syllivraSelectSettingsPane = Notification.Name("SyllivraSelectSettingsPane")
    static let syllivraToggleSettingsSidebar = Notification.Name("SyllivraToggleSettingsSidebar")
}

// MARK: - Window

/// The window's own translucency, as the OS draws it.
///
/// This is deliberately NOT a painted background. The app used to wash its
/// windows in an accent gradient, which is the thing that made them read as a
/// web page wearing a Mac costume. `NSVisualEffectView` blending *behind the
/// window* is the real effect: it samples the desktop and windows underneath,
/// reacts to the window becoming inactive, and follows light/dark and the
/// accessibility settings without being told. The grouped form's rounded
/// section cards then float on it, which is exactly the composition System
/// Settings uses.
struct VibrantBackground: NSViewRepresentable {
    /// `.windowBackground`, not `.underWindowBackground`. The latter is the
    /// most transparent material AppKit has — measured on screen, text in the
    /// window *behind* Settings stayed readable through the gaps between the
    /// section cards, which is a legibility problem dressed up as a design.
    /// This one still tints and blurs what is behind it; it just does not
    /// compete with the settings on top of it.
    var material: NSVisualEffectView.Material = .windowBackground

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        // Not `.active`: an inactive window whose background keeps sampling
        // live content looks wrong next to every other window on the Mac.
        v.state = .followsWindowActiveState
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        v.material = material
    }
}

extension NSWindow {
    /// Settings and setup use an opaque semantic base so the titlebar cannot
    /// sample a bright window behind it. The content can still use its own
    /// system materials without turning the window chrome into a see-through
    /// layer.
    func makeOpaqueSettingsSurface() {
        isOpaque = true
        backgroundColor = .windowBackgroundColor
        titlebarAppearsTransparent = false
    }
}

@MainActor
private final class SettingsToolbarTarget: NSObject, NSToolbarDelegate {
    static let sidebarIdentifier = NSToolbarItem.Identifier("Syllivra.sidebar")

    @objc func toggleSidebar() {
        NotificationCenter.default.post(name: .syllivraToggleSettingsSidebar, object: nil)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sidebarIdentifier]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sidebarIdentifier]
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard itemIdentifier == Self.sidebarIdentifier else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        let sidebarVisible = SettingsWindowController.state.preferences.settingsSidebarVisible
        let label = sidebarVisible ? String(localized: "Hide sidebar") : String(localized: "Show sidebar")
        item.label = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: label)
        item.isNavigational = true
        item.target = self
        item.action = #selector(toggleSidebar)
        return item
    }
}

/// The settings window keeps the standard AppKit title bar and window
/// controls. The AppKit toolbar owns the sidebar action; the system owns
/// resizing, minimizing, full screen, and the traffic-light state.
final class SettingsChromeWindow: NSWindow {}

@MainActor
enum SettingsWindowController {
    private static var window: NSWindow?
    private static let toolbarTarget = SettingsToolbarTarget()
    static let settingsWindowIdentifier = NSUserInterfaceItemIdentifier("syllivra.settings")
    /// Shared, so the menu bar can raise a specific sheet in this window.
    static let state = AppState(preferences: .standard)
    static var selectedPane: SettingsPane = .captions

    static func openTranscript(_ session: SessionRef) {
        state.openTranscript(session)
        selectedPane = .transcripts
        NotificationCenter.default.post(name: .syllivraSelectSettingsPane,
                                        object: SettingsPane.transcripts.rawValue)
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
        let w = SettingsChromeWindow(
            contentRect: NSRect(x: 0, y: 0, width: defaultSize.width, height: defaultSize.height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        // Keep the titlebar and window controls on a stable semantic surface;
        // only the content cards should carry the visual treatment.
        w.makeOpaqueSettingsSurface()
        let host = NSHostingController(
            rootView: SettingsRootView(state: state,
                                        initialPane: selectedPane)
                .frame(minWidth: 760, minHeight: 480)
                .background(VibrantBackground()))
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = .clear
        w.contentViewController = host
        w.identifier = settingsWindowIdentifier
        let toolbar = NSToolbar(identifier: "Syllivra.SettingsToolbar")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = toolbarTarget
        toolbar.insertItem(withItemIdentifier: SettingsToolbarTarget.sidebarIdentifier, at: 0)
        w.toolbar = toolbar
        // Keep the system titlebar opaque so the window controls sit on a
        // stable surface instead of showing the settings content through it.
        w.titlebarAppearsTransparent = false
        w.toolbarStyle = .unified
        w.titleVisibility = .visible
        w.setContentSize(defaultSize)
        w.contentMinSize = NSSize(width: 760, height: 480)
        window = w
        w.center()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        applyChrome(to: w)
        Task { await state.refresh() }
    }

    /// The title follows the pane on screen. The legacy Models destination
    /// maps to the Models page, and the old General destination lives inside Setup.
    static func applyChrome(to window: NSWindow? = nil) {
        guard let w = window ?? self.window else { return }
        w.title = presentedPane.windowTitle
    }

    static func updateSidebarToolbarLabel(_ sidebarVisible: Bool) {
        guard let item = window?.toolbar?.items.first(where: {
            $0.itemIdentifier == SettingsToolbarTarget.sidebarIdentifier
        }) else { return }
        let label = sidebarVisible ? String(localized: "Hide sidebar") : String(localized: "Show sidebar")
        item.label = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: label)
    }

    /// One size for every page. The window used to grow and shrink as pages
    /// and disclosures changed, so controls moved under the pointer.
    static let defaultSize = NSSize(width: 880, height: 660)

    private static var presentedPane: SettingsPane {
        switch selectedPane {
        case .models: .library
        case .general: .setup
        default: selectedPane
        }
    }

    static func selectModelsPane() {
        selectedPane = .models
        show()
        NotificationCenter.default.post(name: .syllivraSelectSettingsPane,
                                        object: SettingsPane.models.rawValue)
    }
}

// MARK: - Views

enum SettingsPane: String, CaseIterable, Hashable, Identifiable {
    case setup, captions, library, transcripts

    // Legacy destinations remain valid for menu notifications and older tests,
    // but are deliberately not presented as top-level navigation items.
    case models, general

    static var allCases: [SettingsPane] {
        [.setup, .captions, .library, .transcripts]
    }

    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .setup: "General"
        case .captions: "Captions"
        case .library: "Models"
        case .models: "Models"
        case .transcripts: "Transcripts"
        case .general: "General"
        }
    }
    var windowTitle: String {
        switch self {
        case .setup: String(localized: "General")
        case .captions: String(localized: "Captions")
        case .library: String(localized: "Models")
        case .models: String(localized: "Models")
        case .transcripts: String(localized: "Transcripts")
        case .general: String(localized: "General")
        }
    }
    var symbol: String {
        switch self {
        case .setup: "gearshape"
        case .captions: "captions.bubble"
        case .library: "shippingbox"
        case .models: "shippingbox"
        case .transcripts: "text.document"
        case .general: "gearshape"
        }
    }
}

/// The settings window is a work surface, not a collection of unrelated tabs.
/// Keep navigation visible so a user can see where model, caption, and
/// transcript decisions live without opening and closing panes repeatedly.
struct SettingsRootView: View {
    @Bindable var state: AppState
    @State private var selection: SettingsPane
    private var sidebarVisible: Bool {
        get { state.preferences.settingsSidebarVisible }
        nonmutating set { state.preferences.settingsSidebarVisible = newValue }
    }

    private let sidebarWidth: CGFloat = 200

    init(state: AppState, initialPane: SettingsPane = .captions) {
        self.state = state
        _selection = State(initialValue: Self.primaryPane(for: initialPane))
    }

    var body: some View {
        HStack(spacing: 0) {
            if sidebarVisible {
                VStack(spacing: 0) {
                    List(selection: $selection) {
                        ForEach(SettingsPane.allCases) { pane in
                            navigationRow(pane)
                        }
                    }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                }
                .frame(width: sidebarWidth)
                .background(.regularMaterial)
            }

            if sidebarVisible {
                Divider()
            }

            detailView(for: selection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.clear)
        .onAppear {
            SettingsWindowController.updateSidebarToolbarLabel(sidebarVisible)
        }
        .onChange(of: selection) { _, value in
            SettingsWindowController.selectedPane = value
            SettingsWindowController.applyChrome()
        }
        .onReceive(NotificationCenter.default.publisher(for: .syllivraToggleSettingsSidebar)) { _ in
            sidebarVisible.toggle()
            SettingsWindowController.updateSidebarToolbarLabel(sidebarVisible)
        }
        .onReceive(NotificationCenter.default.publisher(for: .syllivraSelectSettingsPane)) { note in
            guard let raw = note.object as? String,
                  let pane = SettingsPane(rawValue: raw) else { return }
            selection = Self.primaryPane(for: pane)
        }
    }

    private func navigationRow(_ pane: SettingsPane) -> some View {
        Label(pane.title, systemImage: pane.symbol)
        .tag(pane)
    }

    private static func primaryPane(for pane: SettingsPane) -> SettingsPane {
        switch pane {
        case .models: .library
        case .general: .setup
        default: pane
        }
    }

    @ViewBuilder
    private func detailView(for pane: SettingsPane) -> some View {
        switch pane {
        case .setup:
            SettingsPage(isRefreshing: state.isRefreshing) { GeneralView(state: state) }
        case .captions:
            SettingsPage(isRefreshing: state.isRefreshing) { CaptionsView(state: state) }
        case .library:
            SettingsPage(isRefreshing: state.isRefreshing) { ModelsView(state: state) }
        case .transcripts:
            SettingsPage(isRefreshing: state.isRefreshing) {
                TranscriptsView(state: state)
                    .task { await state.refreshLibraryAsync() }
            }
        case .models, .general:
            EmptyView()
        }
    }
}

struct SettingsPage<Content: View>: View {
    let isRefreshing: Bool
    let content: Content

    init(isRefreshing: Bool = false,
         @ViewBuilder content: () -> Content) {
        self.isRefreshing = isRefreshing
        self.content = content()
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .bottomTrailing) {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .padding(12)
                        .accessibilityLabel("Refreshing settings")
                }
            }
    }
}
