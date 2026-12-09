import AppKit
import Sparkle

/// The menu-bar item: its icon, its menu, and the actions the menu offers.
/// Everything it shows is read from the caption pipeline when the menu is
/// built; it holds no caption state of its own.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let captions: CaptionPipeline
    private var overlay: OverlayWindow { captions.overlay }
    private var statusItem: NSStatusItem?
    /// Sparkle. The standard controller drives the whole flow — check, consent,
    /// download, staged install — against the appcast in Info.plist. Automatic
    /// checks are off until the user opts in.
    // An unbundled test/CLI host has no appcast or updateable app identity.
    private lazy var updater = SPUStandardUpdaterController(startingUpdater: Bundle.main.bundleURL.pathExtension == "app",
                                                            updaterDelegate: nil,
                                                            userDriverDelegate: nil)
    /// A rebuild was requested and not yet done. Held while the status menu is
    /// tracking and honoured in `menuDidClose`.
    private var menuRebuildPending = false
    private var menuIsTracking = false

    init(captions: CaptionPipeline) {
        self.captions = captions
        super.init()
    }

    /// Put the item in the menu bar. Called once, at launch.
    func install() {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = statusItem
        updateIcon()
        // Deliberately not localised: a two-glyph fallback that only appears if
        // icon rendering fails, and a stable marker beats a per-locale one.
        if statusItem.button?.image == nil { statusItem.button?.title = "CC" }
        statusItem.button?.toolTip = String(localized: "Syllivra — live subtitles")
    }

    @objc private func performFailureAction() {
        switch captions.failureAction {
        case .openPrivacySettings:
            AppPermission.screenRecording.openSettings()
        case .openStorageSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
                NSWorkspace.shared.open(url)
            }
        case .redownloadSpeechModel:
            let asset = ASREngine.effective.assetDescriptors.first { $0.id == ASREngine.effective.activeAssetID }
            captions.failureAction = nil
            if let asset {
                Task { @MainActor in await SettingsWindowController.state.redownload(asset) }
            }
        case nil:
            break
        }
    }

    /// Template symbols for menu items: monochrome, sized by the system, so
    /// they render like the OS's own menus in every appearance.
    private static func menuSymbol(_ name: String) -> NSImage? {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        img?.isTemplate = true
        return img
    }

    func rebuild() {
        let menu = NSMenu()
        // The engine's full name ("NVIDIA Nemotron (streaming, on-device)")
        // used to head the menu. It never changes while you work and it is on
        // the Captions page anyway; the status line below says the thing that
        // actually varies.
        if let rl = recordingLine {
            let r = NSMenuItem(title: rl, action: nil, keyEquivalent: "")
            r.isEnabled = false
            menu.addItem(r)
        }
        let s = NSMenuItem(title: captions.statusLine, action: nil, keyEquivalent: "")
        s.isEnabled = false
        menu.addItem(s)
        if let failureAction = captions.failureAction {
            let title = switch failureAction {
            case .openPrivacySettings: String(localized: "Open System Settings")
            case .openStorageSettings: String(localized: "Open Storage Settings")
            case .redownloadSpeechModel: String(localized: "Re-download")
            }
            menu.addItem(NSMenuItem(title: title, action: #selector(performFailureAction), keyEquivalent: ""))
        }
        menu.addItem(.separator())
        if Onboarding.needsRun {
            let setup = NSMenuItem(title: String(localized: "Finish setup…"),
                                   action: #selector(openSetup), keyEquivalent: "")
            setup.image = Self.menuSymbol("checklist")
            menu.addItem(setup)
            menu.addItem(.separator())
        }
        let state = captions.state
        let toggleItem = NSMenuItem(title: state == .stopping ? String(localized: "Stopping…")
                                    : state.isActive ? String(localized: "Stop captions") : String(localized: "Start captions"),
                                    action: #selector(toggle), keyEquivalent: "")
        toggleItem.isEnabled = state != .stopping
        if let sc = HotKeyCenter.shortcut(for: .toggleCaptions), sc.isUsable {
            // Shown for discoverability. The real binding is the global hot key —
            // a menu keyEquivalent only fires while this app is frontmost, which
            // a menu-bar app never is.
            // Glue only. The modifier glyphs and the brackets read the same in every
            // locale, so this deliberately does not go through the catalog.
            toggleItem.title += "  (\(sc.displayString))"
        }
        toggleItem.image = Self.menuSymbol("captions.bubble")
        menu.addItem(toggleItem)

        let clearItem = NSMenuItem(title: String(localized: "Clear the caption"),
                                   action: #selector(clearCaptionFromMenu),
                                   keyEquivalent: "")
        if let sc = HotKeyCenter.shortcut(for: .clearCaption), sc.isUsable {
            // Shown for discoverability, same as Start/Stop. The real binding
            // is the global hot key; a menu key equivalent only fires while
            // this menu-bar app is frontmost, which it is not.
            clearItem.title += "  (\(sc.displayString))"
        }
        clearItem.image = Self.menuSymbol("xmark.circle")
        clearItem.tag = Self.clearCaptionMenuTag
        clearItem.isEnabled = CaptionLatencyCopy.clearEnabled(
            showingCaption: overlay.hasVisibleCaption)
        menu.addItem(clearItem)

        let latest = NSMenuItem(title: String(localized: "Jump to latest"),
                                action: #selector(jumpToLatestCaption), keyEquivalent: "")
        latest.tag = Self.jumpToLatestMenuTag
        latest.isHidden = !overlay.isReviewingHistory
        menu.addItem(latest)

        // Translation, transcript export, and model choices live in Settings.
        // The menu stays focused on actions needed while captions are running.

        menu.addItem(.separator())
        // "Settings…" with ⌘, — the name and the shortcut every Mac app uses
        // for this command. "Open Syllivra…" described the window, not the verb.
        let settings = NSMenuItem(title: String(localized: "Settings…"), action: #selector(openMainWindow),
                                  keyEquivalent: ",")
        settings.image = Self.menuSymbol("gear")
        menu.addItem(settings)
        let update = NSMenuItem(title: String(localized: "Check for Updates…"),
                                action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                                keyEquivalent: "")
        update.target = updater
        menu.addItem(update)
        // terminate(_:) lives on NSApplication, not on this controller. Without
        // an explicit target, assignTargets below would point it here, which
        // does not implement it — and the item silently does nothing.
        let quit = NSMenuItem(title: String(localized: "Quit Syllivra"), action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        assignTargets(menu)
        menu.delegate = self
        guard let statusItem else { return }
        statusItem.menu = menu
    }

    /// Caption text arrives without rebuilding the menu. Refresh Clear when
    /// the menu opens so it is disabled when the bubble has nothing on it.
    func menuWillOpen(_ menu: NSMenu) {
        // A status change rebuilds the whole menu, including the download
        // progress ticks that fire several times a second. Doing that while
        // the menu is tracking dismisses it under the cursor, because
        // `statusItem.menu = …` replaces the very menu NSStatusItem is showing.
        // So: coalesce the rebuild, and never replace the menu that is open.
        menuIsTracking = true
        menuRebuildPending = false
        menu.item(withTag: Self.jumpToLatestMenuTag)?.isHidden = !overlay.isReviewingHistory
        guard let item = menu.item(withTag: Self.clearCaptionMenuTag) else { return }
        item.isEnabled = CaptionLatencyCopy.clearEnabled(
            showingCaption: overlay.hasVisibleCaption)
    }

    /// The rebuild `scheduleRebuild` held back. Doing it here rather than
    /// waiting for the next status change means the line the user just read was
    /// not stale, without ever swapping the menu out from under them.
    func menuDidClose(_ menu: NSMenu) {
        menuIsTracking = false
        guard menuRebuildPending else { return }
        menuRebuildPending = false
        rebuild()
    }

    @objc private func clearCaptionFromMenu(_ sender: Any?) {
        captions.clearCaption()
    }

    @objc private func jumpToLatestCaption() { overlay.jumpToLatest() }

    private static let clearCaptionMenuTag = 174
    private static let jumpToLatestMenuTag = 176

    /// Only claim items that have not already chosen a target — otherwise this
    /// steals actions meant for NSApp.
    private func assignTargets(_ menu: NSMenu) {
        for item in menu.items where item.action != nil && item.target == nil {
            item.target = self
        }
    }

    /// A model download reports progress several times a second, and each report
    /// used to build a fresh `NSMenu` and hand it to the status item. That is a
    /// full menu construction — every item, every localized title, every
    /// `DateFormatter` for the recording line — several times a second, on the
    /// main actor, for a string the user can only see by opening the menu.
    ///
    /// Two guards. One rebuild per runloop turn, however many reports land in
    /// it. And none at all while a menu is tracking, because
    /// `statusItem.menu = …` replaces the very menu NSStatusItem is showing and
    /// dismisses it under the cursor; the pending flag is honoured in
    /// `menuDidClose` instead.
    func scheduleRebuild() {
        menuRebuildPending = true
        guard !menuIsTracking else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.menuRebuildPending, !self.menuIsTracking else { return }
            self.rebuild()
        }
    }

    /// Prefixed to the status line so "this is being written down" is the first
    /// thing the menu says.
    private var recordingLine: String? {
        guard let since = captions.recorder.recordingSince else { return nil }
        let m = Int(Date().timeIntervalSince(since) / 60)
        return String(localized: "● Recording · \(m) min · \(captions.recorder.recordedLines) lines")
    }

    /// The menu-bar icon fills in while a transcript is being written, so the
    /// state is never ambiguous.
    /// The menu-bar icon: the app's own icon, drawn down to menu-bar size.
    ///
    /// The only place the icon is set — it used to be assigned here AND at
    /// launch, so changing it meant changing both and the launch one silently
    /// won until the first recording toggle.
    ///
    /// Recording adds a red dot rather than swapping the glyph. The app icon is
    /// colour art, so there is no filled/outline pair to switch between, and a
    /// dot is what the rest of the app already uses for this.
    /// What VoiceOver says for the menu bar icon: whether captions run, and
    /// whether they are being recorded.
    static func statusItemDescription(running: Bool, recording: Bool) -> String {
        if recording { return String(localized: "Syllivra, recording") }
        return running ? String(localized: "Syllivra, captions on") : "Syllivra"
    }

    func updateIcon() {
        let side: CGFloat = 18
        let recording = overlay.isRecording
        // applicationIconImage is what the Dock and Finder show; asking for it
        // by name depends on CFBundleIconFile resolving, which it does not in a
        // bare SwiftPM build.
        let source = NSApp.applicationIconImage ?? NSImage(named: "AppIcon")

        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            if let source {
                source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            } else if let sym = NSImage(systemSymbolName: "captions.bubble",
                                        accessibilityDescription: nil) {
                sym.draw(in: rect)
            }
            if recording {
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 7, y: rect.maxY - 7,
                                            width: 6, height: 6)).fill()
            }
            return true
        }
        // Never a template: templates are flattened to a silhouette, which would
        // throw away the whole point of using the app icon.
        img.isTemplate = source == nil
        img.accessibilityDescription = Self.statusItemDescription(running: captions.state.isActive,
                                                                  recording: recording)
        // There is no status item before launch finishes — the quit flush ends
        // recording, and ending recording repaints the icon.
        guard let statusItem else { return }
        statusItem.button?.image = img
    }

    @objc private func openMainWindow() {
        Task { @MainActor in SettingsWindowController.show() }
    }

    @objc private func openSetup() {
        Task { @MainActor in
            OnboardingWindowController.shared.show(state: SettingsWindowController.state)
        }
    }

    @objc private func toggle() {
        captions.toggle()
    }
}
