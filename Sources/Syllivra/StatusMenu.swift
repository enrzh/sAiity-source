import AppKit
import Carbon.HIToolbox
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
        // Settings → General has its own Check Now button; the updater lives here.
        NotificationCenter.default.addObserver(forName: .syllivraCheckForUpdates, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updater.checkForUpdates(nil) }
        }
        // Deliberately not localised: a two-glyph fallback that only appears if
        // icon rendering fails, and a stable marker beats a per-locale one.
        if statusItem.button?.image == nil { statusItem.button?.title = "CC" }
        statusItem.button?.toolTip = String(localized: "Syllivra — live subtitles")
    }

    private func performFailureAction(_ failure: CaptionPipeline.StartFailureAction) {
        switch failure {
        case .openPrivacySettings:
            AppPermission.screenRecording.openSettings()
        case .openStorageSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
                NSWorkspace.shared.open(url)
            }
        case .redownloadSpeechModel:
            captions.failureAction = nil
            Task { @MainActor in await SettingsWindowController.state.redownload(SpeechModel.asset()) }
        }
    }

    /// Everything the menu shows, read from the app in one place.
    private var menuInput: StatusMenuModel.Input {
        let state = SettingsWindowController.state
        let since = captions.recorder.recordingSince
        return StatusMenuModel.Input(
            session: captions.state,
            statusLine: captions.statusLine,
            recordingMinutes: since.map { Int(Date().timeIntervalSince($0) / 60) },
            bubbleHidden: CaptionStyle.current.hidden,
            translateTo: state.translateTo,
            targets: state.recentTargetsForMenu,
            needsSetup: Onboarding.needsRun,
            failureAction: captions.failureAction,
            toggleShortcut: HotKeyCenter.shortcut(for: .toggleCaptions),
            bubbleShortcut: HotKeyCenter.shortcut(for: .toggleBubble))
    }

    /// The bubble's context menu, built fresh each time it opens.
    func bubbleMenu() -> NSMenu {
        let menu = Self.fixedMenu()
        for entry in StatusMenuModel.bubbleEntries(menuInput) { menu.addItem(makeItem(entry)) }
        return menu
    }

    func rebuild() {
        let menu = Self.fixedMenu()
        for entry in StatusMenuModel.entries(menuInput) {
            menu.addItem(makeItem(entry))
        }
        menu.delegate = self
        guard let statusItem else { return }
        statusItem.menu = menu
        updateIcon()
    }

    /// The model's entries as AppKit menu items. The model is tested; this is
    /// only the mapping.
    private func makeItem(_ entry: StatusMenuModel.Entry) -> NSMenuItem {
        switch entry {
        case .separator:
            return .separator()
        case let .status(title, recording):
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            if recording { item.image = Self.recordingDot }
            return item
        case let .submenu(title, entries):
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = Self.fixedMenu(title: title)
            for child in entries { sub.addItem(makeItem(child)) }
            item.submenu = sub
            return item
        case let .action(action, title, key, enabled, checked):
            let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            item.state = checked ? NSControl.StateValue.on : NSControl.StateValue.off
            item.representedObject = StatusMenuModel.ActionBox(action)
            if let key {
                item.keyEquivalent = key.character
                item.keyEquivalentModifierMask = key.modifiers
            }
            switch action {
            case .checkForUpdates:
                item.target = updater
                item.action = #selector(SPUStandardUpdaterController.checkForUpdates(_:))
            case .quit:
                // terminate(_:) lives on NSApplication, not on this controller.
                item.target = NSApp
                item.action = #selector(NSApplication.terminate(_:))
            default:
                break
            }
            return item
        }
    }

    /// A menu whose items stay as the model enabled them. AppKit's default
    /// re-enables every item whose target answers its action, which made
    /// "Stopping…" clickable.
    static func fixedMenu(title: String = "") -> NSMenu {
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        return menu
    }

    /// The model's entries as built menu items, for tests.
    func builtMenu(_ entries: [StatusMenuModel.Entry]) -> NSMenu {
        let menu = Self.fixedMenu()
        for entry in entries { menu.addItem(makeItem(entry)) }
        return menu
    }

    /// The red dot the bubble and the icon use for a transcript being saved.
    private static let recordingDot: NSImage = {
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.accessibilityDescription = String(localized: "Recording a transcript")
        return image
    }()

    @objc private func performMenuAction(_ sender: NSMenuItem) {
        guard let action = (sender.representedObject as? StatusMenuModel.ActionBox)?.action else { return }
        // A shortcut shown in the menu is also a global hot key. With the menu
        // open, one key press can reach both; whichever comes second is dropped.
        if NSApp.currentEvent?.type == .keyDown, let hotKey = action.hotKey,
           !HotKeyCenter.shared.claim(hotKey) {
            return
        }
        switch action {
        case .toggleCaptions:
            captions.toggle()
        case .toggleBubble:
            overlay.toggleHidden()
            scheduleRebuild()
        case let .translate(code):
            SettingsWindowController.state.translateTo = code
            scheduleRebuild()
        case .otherLanguage:
            SettingsWindowController.show(pane: .captions)
            SettingsWindowController.state.showTranslationPicker = true
        case let .failure(failure):
            performFailureAction(failure)
        case .finishSetup:
            OnboardingWindowController.shared.show(state: SettingsWindowController.state)
        case .transcripts:
            SettingsWindowController.show(pane: .transcripts)
        case .settings:
            SettingsWindowController.show()
        case .saveSession:
            Task { @MainActor in _ = await captions.saveSubtitlesTranscript() }
        case .resetPosition:
            overlay.resetPosition()
        case .checkForUpdates, .quit:
            break
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        // A status change rebuilds the whole menu, including the download
        // progress ticks that fire several times a second. Doing that while
        // the menu is tracking dismisses it under the cursor, because
        // `statusItem.menu = …` replaces the very menu NSStatusItem is showing.
        // So: coalesce the rebuild, and never replace the menu that is open.
        menuIsTracking = true
        menuRebuildPending = false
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

    /// The menu-bar icon: the app's own icon, drawn down to menu-bar size.
    ///
    /// The only place the icon is set. Captions off draws it dimmed, the way
    /// the system draws an inactive item; captions on draws it at full
    /// strength; saving a transcript adds the red dot the bubble also shows.
    /// The app icon is colour art, so there is no filled/outline pair to
    /// switch between.
    /// What VoiceOver says for the menu bar icon: whether captions run, and
    /// whether they are being recorded.
    static func statusItemDescription(running: Bool, recording: Bool) -> String {
        if recording { return String(localized: "Syllivra, recording") }
        return running ? String(localized: "Syllivra, captions on") : String(localized: "Syllivra, captions off")
    }

    /// How strongly the icon is drawn: dimmed while captions are off.
    static func iconOpacity(running: Bool) -> CGFloat { running ? 1 : 0.5 }

    func updateIcon() {
        let side: CGFloat = 18
        let recording = overlay.isRecording
        let running = captions.state.isActive
        let opacity = Self.iconOpacity(running: running)
        // applicationIconImage is what the Dock and Finder show; asking for it
        // by name depends on CFBundleIconFile resolving, which it does not in a
        // bare SwiftPM build.
        let source = NSApp.applicationIconImage ?? NSImage(named: "AppIcon")

        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            if let source {
                source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: opacity)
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
        img.accessibilityDescription = Self.statusItemDescription(running: running,
                                                                  recording: recording)
        // There is no status item before launch finishes — the quit flush ends
        // recording, and ending recording repaints the icon.
        guard let statusItem else { return }
        statusItem.button?.image = img
    }
}

/// The menu-bar menu as data: which entries, in which order, for which state.
/// `StatusMenu` turns it into `NSMenuItem`s; tests read it directly.
enum StatusMenuModel {
    enum Action: Equatable {
        case toggleCaptions, toggleBubble
        case translate(String?), otherLanguage
        case failure(CaptionPipeline.StartFailureAction), finishSetup
        case transcripts, settings, checkForUpdates, quit
        case saveSession, resetPosition

        /// The global hot key that does the same thing, if any.
        var hotKey: HotKeyCenter.Action? {
            switch self {
            case .toggleCaptions: .toggleCaptions
            case .toggleBubble: .toggleBubble
            default: nil
            }
        }
    }

    /// Hot keys the menu shows as key equivalents.
    static let menuShownHotKeys: Set<HotKeyCenter.Action> = [.toggleCaptions, .toggleBubble]

    /// `NSMenuItem.representedObject` needs a class.
    final class ActionBox: NSObject {
        let action: Action
        init(_ action: Action) { self.action = action }
    }

    struct KeyEquivalent: Equatable {
        let character: String
        let modifiers: NSEvent.ModifierFlags
    }

    indirect enum Entry: Equatable {
        case status(String, recording: Bool)
        case separator
        case action(Action, String, key: KeyEquivalent?, enabled: Bool, checked: Bool)
        case submenu(String, [Entry])

        var title: String? {
            switch self {
            case let .status(t, _), let .action(_, t, _, _, _), let .submenu(t, _): t
            case .separator: nil
            }
        }
    }

    struct Input {
        var session: CaptionSessionState
        var statusLine: String
        /// Minutes since the transcript started, while one is being saved.
        var recordingMinutes: Int?
        var bubbleHidden: Bool
        var translateTo: String?
        var targets: [String]
        var needsSetup: Bool
        var failureAction: CaptionPipeline.StartFailureAction?
        var toggleShortcut: Shortcut?
        var bubbleShortcut: Shortcut?
    }

    static func entries(_ input: Input) -> [Entry] {
        var out: [Entry] = []
        // One status line. While a transcript is being saved that is the
        // news, because it is a permanent record of what is said.
        if let minutes = input.recordingMinutes, input.session == .running {
            out.append(.status(String(localized: "Saving transcript · \(minutes) min"), recording: true))
        } else {
            out.append(.status(wrapped(input.statusLine), recording: false))
        }
        out.append(.separator)

        let toggleTitle = switch input.session {
        case .stopping: String(localized: "Stopping…")
        case .starting, .running: String(localized: "Stop Captions")
        default: String(localized: "Start Captions")
        }
        out.append(.action(.toggleCaptions, toggleTitle, key: keyEquivalent(for: input.toggleShortcut),
                           enabled: input.session != .stopping, checked: false))
        out.append(.action(.toggleBubble,
                           input.bubbleHidden ? String(localized: "Show Captions") : String(localized: "Hide Captions"),
                           key: keyEquivalent(for: input.bubbleShortcut), enabled: true, checked: false))

        var languages: [Entry] = [
            .action(.translate(nil), String(localized: "Off"), key: nil, enabled: true,
                    checked: input.translateTo == nil),
        ]
        var targets = input.targets
        if let current = input.translateTo, !targets.contains(current) { targets.insert(current, at: 0) }
        if !targets.isEmpty { languages.append(.separator) }
        for code in targets.prefix(6) {
            languages.append(.action(.translate(code), AppLanguage(code: code).displayName, key: nil,
                                     enabled: true, checked: code == input.translateTo))
        }
        languages.append(.separator)
        languages.append(.action(.otherLanguage, String(localized: "Other Language…"), key: nil,
                                 enabled: true, checked: false))
        out.append(.submenu(String(localized: "Translate To"), languages))
        out.append(.separator)

        // At most one conditional action: the fix for the last failure, or
        // finishing setup. Never both, never a list.
        if let failure = input.failureAction {
            let title = switch failure {
            case .openPrivacySettings: String(localized: "Open System Settings")
            case .openStorageSettings: String(localized: "Open Storage Settings")
            case .redownloadSpeechModel: String(localized: "Re-download")
            }
            out.append(.action(.failure(failure), title, key: nil, enabled: true, checked: false))
        } else if input.needsSetup {
            out.append(.action(.finishSetup, String(localized: "Finish Setup…"), key: nil, enabled: true, checked: false))
        }
        out.append(.action(.transcripts, String(localized: "Transcripts…"), key: nil, enabled: true, checked: false))
        out.append(.action(.settings, String(localized: "Settings…"),
                           key: KeyEquivalent(character: ",", modifiers: .command), enabled: true, checked: false))
        out.append(.action(.checkForUpdates, String(localized: "Check for Updates…"), key: nil,
                           enabled: true, checked: false))
        out.append(.separator)
        out.append(.action(.quit, String(localized: "Quit Syllivra"),
                           key: KeyEquivalent(character: "q", modifiers: .command), enabled: true, checked: false))
        return out
    }

    /// The bubble's own menu (right-click or Control-click): what is useful
    /// while looking at the captions, including saving the session, which has
    /// no other keyboard path because the bubble never takes key focus.
    static func bubbleEntries(_ input: Input) -> [Entry] {
        let all = entries(input)
        func pick(_ action: Action) -> Entry? {
            all.first { if case let .action(a, _, _, _, _) = $0 { a == action } else { false } }
        }
        let translate = all.first { if case .submenu = $0 { true } else { false } }
        return [
            .action(.saveSession, String(localized: "Save This Session"), key: nil,
                    enabled: input.session.isActive, checked: false),
            .separator,
            pick(.toggleBubble), translate,
            .action(.resetPosition, String(localized: "Reset Position"), key: nil, enabled: true, checked: false),
            .separator,
            pick(.toggleCaptions),
            .action(.settings, String(localized: "Settings…"), key: nil, enabled: true, checked: false),
        ].compactMap { $0 }
    }

    /// A status sentence broken into lines, so a long error does not stretch
    /// the whole menu across the screen. Breaks at spaces only; text without
    /// spaces (Japanese) is left to the menu.
    static func wrapped(_ text: String, width: Int = 44) -> String {
        guard text.count > width else { return text }
        var lines: [String] = []
        var line = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            if !line.isEmpty, line.count + 1 + word.count > width {
                lines.append(line)
                line = String(word)
            } else {
                line += line.isEmpty ? String(word) : " " + word
            }
        }
        if !line.isEmpty { lines.append(line) }
        return lines.joined(separator: "\n")
    }

    /// A recorded shortcut as a menu key equivalent, shown at the right of
    /// the item. Nil when the key has no menu representation, so nothing
    /// misleading is drawn.
    static func keyEquivalent(for shortcut: Shortcut?) -> KeyEquivalent? {
        guard let shortcut, shortcut.isUsable, let character = shortcut.menuCharacter else { return nil }
        var flags: NSEvent.ModifierFlags = []
        if shortcut.modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if shortcut.modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if shortcut.modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if shortcut.modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        return KeyEquivalent(character: character, modifiers: flags)
    }
}
