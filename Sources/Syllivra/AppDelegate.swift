import AppKit
import Sparkle
import AVFoundation
import CoreGraphics
import Foundation
import NaturalLanguage
import UniformTypeIdentifiers

/// Menu-bar app with native setup/settings windows and floating speech bubbles.
///
/// Isolated to the main actor as a whole. Everything here is AppKit or drives
/// AppKit, and the alternative — a nonisolated class with `assumeIsolated` at
/// each entry point — let `beginRecording()` and `endRecording()` mutate an
/// NSView hierarchy and the status-item image from a cooperative-pool thread
/// after their first `await`. The compiler warned about it; nothing enforced it.
/// Class-level isolation makes that a build error instead.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    /// Launch Services may deliver an open URL before AppKit has finished
    /// launching the delegate. Queue it until the status item and menu exist.
    private var launchFinished = false
    private var pendingOpenURLs: [URL] = []
    /// Sparkle. The standard controller drives the whole flow — check, consent,
    /// download, staged install — against the appcast in Info.plist. Automatic
    /// checks are off until the user opts in.
    // An unbundled test/CLI host has no appcast or updateable app identity.
    private lazy var updater = SPUStandardUpdaterController(startingUpdater: Bundle.main.bundleURL.pathExtension == "app",
                                                            updaterDelegate: nil,
                                                            userDriverDelegate: nil)
    /// The caption session the menu, hot keys and URLs drive.
    let captions: CaptionPipeline
    private var overlay: OverlayWindow { captions.overlay }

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

    /// Setup has the model and the permission; begin the first session.
    func startCaptionsAfterSetup() { captions.startAfterSetup() }

    override init() {
        captions = CaptionPipeline()
        super.init()
        captions.onStatusChanged = { [weak self] in self?.scheduleMenuRebuild() }
        captions.onMenuRebuild = { [weak self] in self?.rebuildMenu() }
        captions.onIndicatorChanged = { [weak self] in self?.updateStatusItemIcon() }
    }

    /// Quiesce runtime-backed models before Settings removes an incomplete
    /// selected asset. See `CaptionPipeline.prepareForModelCleanup()`.
    @discardableResult
    func prepareForModelCleanup() async -> Bool { await captions.prepareForModelCleanup() }

    /// The one gate every native translation call passes through, including
    /// re-translating a saved transcript, which runs with no caption session.
    var translationInferenceGate: TranslationInferenceGate { captions.translation.inferenceGate }

    /// A rebuild was requested and not yet done. Held while the status menu is
    /// tracking and honoured in `menuDidClose`.
    private var menuRebuildPending = false
    private var menuIsTracking = false

    func applicationDidFinishLaunching(_ note: Notification) {
        // First, before permissions or onboarding can be keyed to the wrong
        // path: an app running off the DMG or out of Downloads should move
        // home. If the user says yes the process relaunches from
        // /Applications and nothing below this line matters for this one.
        MoveToApplications.offerIfNeeded()
        LegacyDefaults.removeIfNeeded()
        // Apply the retention policy before anything can list transcripts, so
        // an expired session never appears and then vanishes — then keep
        // applying it, because this app is left running for weeks.
        Task { await TranscriptRetention.sweep() }
        TranscriptRetention.startPeriodicSweep()
        // Before anything can allocate: cap MLX's buffer pool, and start
        // listening for the system asking for memory back. See MemoryPolicy —
        // this app can hold several gigabytes of models, and on a 16 GB machine
        // that is the difference between working and taking the Mac down with it.
        MemoryPolicy.startMonitoring { [weak self] level in
            self?.captions.translation.handleMemoryPressure(level)
        }
        // The pool owns the backend. The sink stays empty until a caption lease
        // has been acquired, so an idle app cannot keep an ASR model reachable.
        captions.resources.sink.point(at: nil)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusItemIcon()
        // Deliberately not localised: a two-glyph fallback that only appears if
        // icon rendering fails, and a stable marker beats a per-locale one.
        if statusItem.button?.image == nil { statusItem.button?.title = "CC" }
        statusItem.button?.toolTip = String(localized: "Syllivra — live subtitles")
        overlay.onCopy = { [weak self] in self?.captions.copyCurrentLine() }
        overlay.onSaveTranscript = { [weak self] in
            Task { @MainActor in _ = await self?.captions.saveSubtitlesTranscript() }
        }
        overlay.onClear = { [weak self] in self?.captions.clearCaption() }
        NotificationCenter.default.addObserver(
            self, selector: #selector(saveTranscriptChangedExternally(_:)),
            name: .syllivraSaveTranscriptChanged, object: nil)
        // The gap threshold decides where sentences break, so a change should
        // land on the session the user is watching rather than the next one.
        NotificationCenter.default.addObserver(
            forName: .syllivraSpeechGapChanged, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.captions.applySpeechGapSettings() }
            }
        rebuildMenu()

        // Lets the Settings window stop the session and drop loaded models
        // before it deletes their files.
        CaptionSession.shared.releaseModels = { [weak self] in await self?.captions.releaseModels() }
        NSLog("Syllivra launch: screenCapture=\(CGPreflightScreenCaptureAccess())")

        NotificationCenter.default.addObserver(forName: .syllivraResetBubble, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.overlay.resetPosition() }
        }
        NotificationCenter.default.addObserver(forName: .syllivraMicSettingChanged, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.captions.applyMicSetting() }
        }

        HotKeyCenter.shared.register(.toggleCaptions) { [weak self] in
            self?.toggle()
        }
        HotKeyCenter.shared.register(.copyLastLine) { [weak self] in
            self?.captions.copyCurrentLine()
        }
        HotKeyCenter.shared.register(.toggleBubble) { [weak self] in
            self?.toggleBubbleHidden()
        }
        HotKeyCenter.shared.register(.recentCaptions) { [weak self] in
            self?.captions.showRecentCaptions()
        }
        HotKeyCenter.shared.register(.clearCaption) { [weak self] in
            self?.captions.clearCaption()
        }
        // Keep the menu-bar picker and the window in step — they write the same
        // preference, so without this they silently disagree.
        NotificationCenter.default.addObserver(forName: .syllivraTranslateTargetChanged, object: nil,
                                               queue: .main) { [weak self] note in
            let t = note.userInfo?["target"] as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.captions.setTranslationTarget(t)
                self.rebuildMenu()
                // Releases the outgoing model before loading its replacement,
                // and collapses a burst of changes into one load.
                self.captions.translation.swapTranslator()
            }
        }

        NotificationCenter.default.addObserver(forName: .syllivraEngineChanged, object: nil,
                                               queue: .main) { [weak self] note in
            guard let raw = note.userInfo?["engine"] as? String,
                  let parsed = ASREngine(rawValue: raw),
                  let e = ASREngine.visibleSelection(parsed) else { return }
            // Delivered on .main, but the closure itself is nonisolated. Hop
            // explicitly instead of assuming the dispatch queue is the actor.
            Task { @MainActor [weak self] in self?.captions.engineChanged(to: e) }
        }

        // Settings → Captions now offers a Start/Stop control, because that pane
        // configures captioning but had no way to begin it. Routed to the same
        // `toggle()` the hot key and the menu bar item use, so there is still one
        // way in rather than three that can disagree.
        NotificationCenter.default.addObserver(forName: .syllivraToggleCaptions, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.toggle() }
        }
        NotificationCenter.default.addObserver(forName: .syllivraCaptionTranslationTimingChanged, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.captions.translationTimingChanged() }
        }

        // Nemotron is one multilingual model that identifies the language from
        // audio, so there is no locale to choose and nothing to query. This used
        // to round-trip the system speech daemon on every launch. The status
        // line starts as "Captions off".
        rebuildMenu()
        // First run: explain, get the permission, and download deliberately —
        // rather than the old behaviour of doing all three silently behind a
        // "Start captions" click and then failing.
        //
        // Skipped under SYLLIVRA_AUTOSTART, which is the headless/e2e path and
        // must not put a window on screen.
        let autostart = TestHooks.autostart
        if Onboarding.needsRun && !autostart {
            OnboardingWindowController.shared.show(state: SettingsWindowController.state)
        }
        if autostart { captions.start() }
        // Sibling of SYLLIVRA_AUTOSTART: this is a menu-bar app, so there is no
        // way to reach the settings window from a script, which makes checking
        // its layout after a change needlessly manual.
        if TestHooks.openSettings {
            SettingsWindowController.show()
        }
        // Photographs the settings window from inside the app, which is the only
        // way to see it without Screen Recording permission. See SelfCapture for
        // why `screencapture` and `ImageRenderer` are both unusable here. Guarded
        // because SelfCapture does not exist in a release build.
        #if SYLLIVRA_TEST_HOOKS
        if SelfCapture.directory != nil {
            Self.scheduleAfterLaunch { SelfCapture.runAfterLaunch() }
        }
        #endif
        if TestHooks.preview {
            // The window server can drop an order request made in the first
            // applicationDidFinishLaunching pass. Use the settled-launch
            // boundary so the preview exercises the real overlay rather than
            // a window that exists but is not drawn.
            Self.scheduleAfterLaunch { [weak self] in
                self?.overlay.showPreview()
            }
        }
        launchFinished = true
        let pending = pendingOpenURLs
        pendingOpenURLs.removeAll(keepingCapacity: true)
        if !pending.isEmpty { handleOpenURLs(pending) }
    }

    /// AppKit can accept a panel order request during application launch while
    /// still dropping it before the window server has settled. Run the action
    /// after a short post-launch grace period.
    static func scheduleAfterLaunch(_ action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            action()
        }
    }

    /// Launching an already-running menu-bar app (double-clicking it in Finder,
    /// or `open -a`) otherwise does nothing at all, which reads as broken.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SettingsWindowController.show()
        return true
    }

    /// Quitting has to wait for the transcript, and this is the only place it
    /// can: the process is gone the moment `applicationWillTerminate` returns,
    /// while a line's append may still be queued.
    ///
    /// `.terminateLater` is the AppKit way to say "not yet" — the reply comes
    /// from the flush itself, once the last sentence is on disk. The previous
    /// shape could not do this at all: a semaphore wait on the main thread for
    /// main-actor work, which is either a deadlock or a 2-second freeze.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A backstop reply, so a flush that somehow never finishes cannot make
        // the app unquittable — the one failure mode worse than losing a line.
        let deadline = Task { @MainActor in
            try? await Task.sleep(for: .seconds(15))
            sender.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor in
            await self.captions.flushOnQuit()
            deadline.cancel()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Close the transcript cleanly on quit, otherwise the last lines are on
    /// disk but meta.json still says the session never ended.
    func applicationWillTerminate(_ note: Notification) {
        // The backstop for a quit that never asked: closing the sentence is
        // idempotent, and `end()` returns on an already-closed handle. The real
        // flush happens in `applicationShouldTerminate`, which is where the
        // process can still be held open for it.
        captions.closeForTermination()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            try? await TranscriptStore.shared.end()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2)
    }

    // MARK: - Menu

    /// Template symbols for menu items: monochrome, sized by the system, so
    /// they render like the OS's own menus in every appearance.
    private static func menuSymbol(_ name: String) -> NSImage? {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        img?.isTemplate = true
        return img
    }

    private func rebuildMenu() {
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
        // terminate(_:) lives on NSApplication, not on this delegate. Without an
        // explicit target, assignTargets below would point it at AppDelegate,
        // which does not implement it — and the item silently does nothing.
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

    /// The rebuild `scheduleMenuRebuild` held back. Doing it here rather than
    /// waiting for the next status change means the line the user just read was
    /// not stale, without ever swapping the menu out from under them.
    func menuDidClose(_ menu: NSMenu) {
        menuIsTracking = false
        guard menuRebuildPending else { return }
        menuRebuildPending = false
        rebuildMenu()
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
    private func scheduleMenuRebuild() {
        menuRebuildPending = true
        guard !menuIsTracking else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.menuRebuildPending, !self.menuIsTracking else { return }
            self.rebuildMenu()
        }
    }

    /// Prefixed to the status line so "this is being written down" is the first
    /// thing the menu says.
    private var recordingLine: String? {
        guard let since = captions.recorder.recordingSince else { return nil }
        let m = Int(Date().timeIntervalSince(since) / 60)
        return String(localized: "● Recording · \(m) min · \(captions.recorder.recordedLines) lines")
    }

    // MARK: - Actions

    @objc private func saveTranscriptChangedExternally(_ note: Notification) {
        guard let on = note.userInfo?["on"] as? Bool, on != captions.recorder.saveTranscript else { return }
        applySaveTranscript(on)
    }

    /// The single place recording is turned on or off, wherever the request
    /// came from.
    private func applySaveTranscript(_ on: Bool) {
        captions.recorder.setSaveTranscript(on)

        // Say the quiet part once, the first time it is switched on.
        if captions.recorder.saveTranscript, !UserDefaults.standard.bool(forKey: "recordingNoticeShown") {
            UserDefaults.standard.set(true, forKey: "recordingNoticeShown")
            let a = NSAlert()
            a.messageText = String(localized: "Transcripts are saved to this Mac")
            a.informativeText = String(localized: """
                Sessions are written to ~/Library/Application Support/de.aiity.saiity \
                and never leave the device.

                System audio includes everyone on a call — and with "Include my \
                microphone" switched on, your own side as well. Recording other \
                people may require their consent, or be regulated where you are — \
                it is worth telling them.
                """)
            a.addButton(withTitle: String(localized: "OK"))
            a.alertStyle = .informational
            a.runModal()
        }

        if captions.state.isActive {
            Task { @MainActor in
                await captions.applyRecordingPreference()
                rebuildMenu()
            }
        } else {
            rebuildMenu()
        }
    }

    @objc private func copyCurrentLine() { captions.copyCurrentLine() }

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

    private func updateStatusItemIcon() {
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

    /// Mirror of Settings → Captions → "Show the caption bubble", reachable
    /// without opening Settings. Hiding the subtitles when a scene needs the
    /// bottom of the screen is the one thing a viewer wants mid-film, and it
    /// used to require the Settings window — while captions kept playing over
    /// the video. Recognition keeps running either way.
    private func toggleBubbleHidden() {
        var st = CaptionStyle.current
        st.hidden.toggle()
        CaptionStyle.current = st
        if !st.hidden { overlay.reveal() }
    }


    /// `saiity://` automation: Shortcuts' Open-URL action, Raycast, and
    /// script runners all drive URL schemes for free. App Intents would be
    /// the nicer surface, but this bundle is hand-assembled from `swift
    /// build` — appintentsmetadataprocessor never runs, so Shortcuts would
    /// not discover intents. The URL scheme is the route that actually works
    /// under this build system.
    ///
    /// Verbs are idempotent where they can be: `start` on a running session
    /// and `stop` on an idle one do nothing, so an automation that fires
    /// twice cannot invert the user's intent the way a bare toggle would.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard launchFinished else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        handleOpenURLs(urls)
    }

    private func handleOpenURLs(_ urls: [URL]) {
        for url in urls where url.scheme == "saiity" {
            let verb = (url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased()
            NSLog("Syllivra url: \(verb)")
            switch verb {
            case "toggle": toggle()
            case "start": if !captions.state.isActive { captions.start() }
            case "stop": if captions.state.isActive { captions.stop() }
            case "copy": captions.copyCurrentLine()
            // The whole running session, which no other surface can reach: it
            // has not been written to disk yet, and will not be at all unless
            // saving is on. Off the menu, still scriptable.
            case "copyall": captions.copyWholeSession()
            case "bubble": toggleBubbleHidden()
            case "recent": captions.showRecentCaptions()
            // A deterministic preview is useful for Shortcuts and for checking
            // the overlay after a display or macOS update without starting ASR.
            case "preview": overlay.showPreview()
            default:
                NSLog("Syllivra url: unknown verb \(verb)")
            }
        }
    }

}

