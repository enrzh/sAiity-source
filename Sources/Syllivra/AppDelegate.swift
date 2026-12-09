import AppKit
import CoreGraphics
import Foundation

/// Menu-bar app with native setup/settings windows and floating speech bubbles.
///
/// Isolated to the main actor as a whole. Everything here is AppKit or drives
/// AppKit, and the alternative — a nonisolated class with `assumeIsolated` at
/// each entry point — let `beginRecording()` and `endRecording()` mutate an
/// NSView hierarchy and the status-item image from a cooperative-pool thread
/// after their first `await`. The compiler warned about it; nothing enforced it.
/// Class-level isolation makes that a build error instead.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Launch Services may deliver an open URL before AppKit has finished
    /// launching the delegate. Queue it until the status item and menu exist.
    private var launchFinished = false
    private var pendingOpenURLs: [URL] = []
    /// The caption session the menu, hot keys and URLs drive.
    let captions: CaptionPipeline
    private var overlay: OverlayWindow { captions.overlay }

    /// The status item, its menu and the updater behind "Check for Updates…".
    private let statusMenu: StatusMenu

    override init() {
        captions = CaptionPipeline()
        statusMenu = StatusMenu(captions: captions)
        super.init()
        captions.onStatusChanged = { [weak statusMenu] in statusMenu?.scheduleRebuild() }
        captions.onMenuRebuild = { [weak statusMenu] in statusMenu?.rebuild() }
        captions.onIndicatorChanged = { [weak statusMenu] in statusMenu?.updateIcon() }
    }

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

        statusMenu.install()
        overlay.onCopy = { [weak self] in self?.captions.copyCurrentLine() }
        overlay.onSaveTranscript = { [weak self] in
            Task { @MainActor in _ = await self?.captions.saveSubtitlesTranscript() }
        }
        overlay.onClear = { [weak self] in self?.captions.clearCaption() }
        statusMenu.rebuild()

        // Settings, setup and re-translation reach the session through this,
        // including stopping it and dropping loaded models before a delete.
        CaptionSession.shared.attach(captions)
        NSLog("Syllivra launch: screenCapture=\(CGPreflightScreenCaptureAccess())")

        HotKeyCenter.shared.register(.toggleCaptions) { [weak self] in
            self?.captions.toggle()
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
                self.statusMenu.rebuild()
                // Releases the outgoing model before loading its replacement,
                // and collapses a burst of changes into one load.
                self.captions.translation.swapTranslator()
            }
        }

        // Nemotron is one multilingual model that identifies the language from
        // audio, so there is no locale to choose and nothing to query. This used
        // to round-trip the system speech daemon on every launch. The status
        // line starts as "Captions off".
        statusMenu.rebuild()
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
            case "toggle": captions.toggle()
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

