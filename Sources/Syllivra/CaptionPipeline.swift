import AppKit
import AVFoundation
import Foundation

/// One caption session at a time: capture, the leased recogniser, the state
/// machine that starts and stops them, sentence assembly into the overlay,
/// and the hand-off of each closed sentence to translation and the transcript.
///
/// The menu bar, hot keys, URL scheme and Settings all drive this through
/// `start()`, `stop()`/`stopAsync()`, `toggle()` and the few setters below;
/// none of them reach into its state.
///
/// Isolated to the main actor as a whole. The alternative — a nonisolated
/// class with `assumeIsolated` at each entry point — let `beginRecording()` and
/// the recorder's `endRecording()` mutate an NSView hierarchy and the
/// status-item image from a cooperative-pool thread after their first `await`.
/// The compiler warned about it; nothing enforced it. Class-level isolation
/// makes that a build error instead.
@MainActor
final class CaptionPipeline {
    /// The menu-bar status line changed, or the failed-start action did.
    var onStatusChanged: () -> Void = {}
    /// Something the menu shows changed and it should be rebuilt now.
    var onMenuRebuild: () -> Void = {}
    /// Captions started or stopped, or recording did: the status item's icon
    /// and description follow both.
    var onIndicatorChanged: () -> Void = {}

    /// Captured at construction, so callbacks that run outside the creating
    /// task still read the same preferences.
    let preferences = Preferences.shared

    /// The caption translator. See `TranslationCoordinator`.
    let translation = TranslationCoordinator()

    /// How a start checks and asks for Screen Recording. See `ScreenRecordingAccess`.
    let screenRecording: ScreenRecordingAccess

    init(overlay: OverlayWindow = OverlayWindow(),
         makeBackend: @escaping () -> TranscriptionBackend = { SpeechModel.makeBackend() },
         screenRecording: ScreenRecordingAccess = .system) {
        self.overlay = overlay
        self.resources = CaptionSessionResources(makeBackend: makeBackend)
        self.screenRecording = screenRecording
        recorder.onRecordingChanged = { [weak self] on in
            guard let self else { return }
            self.overlay.isRecording = on
            self.onIndicatorChanged()
        }
        recorder.onStatus = { [weak self] text in self?.setStatus(text) }
        translation.host = self
    }

    let overlay: OverlayWindow
    /// The recogniser stays warm between sessions and is leased while it is
    /// fed audio.
    let resources: CaptionSessionResources

    /// The one thing to do about the last failed start, offered in the menu.
    enum StartFailureAction: Equatable {
        case openPrivacySettings, openStorageSettings, redownloadSpeechModel
    }
    var failureAction: StartFailureAction? {
        didSet { if failureAction != oldValue { onStatusChanged() } }
    }

    /// What a failed start says, and the single action that fixes it. Nil
    /// action: starting captions again is the fix, and the menu offers that.
    static func startFailure(for error: Error,
                             speechModelDamaged: Bool) -> (message: String, action: StartFailureAction?) {
        if error is ScreenRecordingPermission.Missing {
            return (error.localizedDescription, .openPrivacySettings)
        }
        if isOffline(error) {
            return (String(localized: "Couldn't download the speech model. Check your internet connection, then start captions again."), nil)
        }
        if speechModelDamaged {
            return (String(localized: "The speech model needs to be downloaded again."), .redownloadSpeechModel)
        }
        if case BackendError.notPrepared = error {
            return (String(localized: "Captions could not start. Try again."), nil)
        }
        // The specific message, without an "Error:" prefix (ux-plan §6).
        return (error.localizedDescription, nil)
    }

    private static func isOffline(_ error: Error) -> Bool {
        let offline: Set<Int> = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                                 NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                                 NSURLErrorTimedOut, NSURLErrorDataNotAllowed,
                                 NSURLErrorInternationalRoamingOff, NSURLErrorDNSLookupFailed]
        var current: NSError? = error as NSError
        while let e = current {
            if e.domain == NSURLErrorDomain, offline.contains(e.code) { return true }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// The download Start would begin, refused up front when the disk cannot
    /// hold it, with the same words as the Settings download button.
    static func diskShortfall(for asset: ModelAsset, available: Int64?) -> String? {
        guard let required = asset.advertisedBytes, let available, available < required else { return nil }
        return String(localized: "Not enough free space for \(asset.title). Need about \(ModelRegistry.format(required)); only \(ModelRegistry.format(available)) is available.")
    }

    /// Setup has the model and the permission; begin the first session.
    func startAfterSetup() {
        if state == .idle { start() }
    }

    var captionSpeakerTimeline = CaptionSpeakerTimeline()
    var captionSentenceIDs: [Int: Int] = [:]
    /// The session's lines and their opt-in on-disk copy.
    let recorder = TranscriptRecorder()

    /// Quiesce runtime-backed models before Settings removes an incomplete
    /// selected asset. The caller has already established that no transfer is
    /// active; this is the second safety door for a model that was prewarmed
    /// outside a visible caption session.
    @discardableResult
    func prepareForModelCleanup() async -> Bool {
        guard state == .idle,
              // A re-translation is a live session of its own, holding a
              // translator this is about to stop and files it is about to
              // unlink. It reports through the same global flag captions do, so
              // the check belongs here as much as in the window.
              !CaptionSession.shared.isProcessingTranscript,
              translation.isQuiescent else { return false }
        await releaseModels()
        return true
    }

    var state: CaptionSessionState = .idle {
        didSet {
            guard state != oldValue else { return }
            // The Settings window gates model deletion on this, and the
            // Captions pane labels its Start/Stop button from it.
            CaptionSession.shared.pipelineStateChanged(self)
            if state.isActive != oldValue.isActive { onIndicatorChanged() }
        }
    }

    /// The in-flight start. Held so `stopAsync()` can cancel it and wait for it
    /// to actually leave the engine before tearing anything down.
    /// Coalesces repeated gap callbacks and is cancelled by teardown. The
    /// callback itself runs on the capture queue; only this task touches the
    /// main-actor sentence state.

    /// The source language translation prepares for before the recogniser
    /// has identified one.
    private let fallbackSourceLanguage = "en-US"
    private(set) var statusLine = String(localized: "Captions off")

    var showedAnyCaption = false
    var captionFirstTextLogged = false
    var captionFirstFinalLogged = false
    var captionWarmStart = false
    private var captionStartInstant: ContinuousClock.Instant?
    var captionCaptureStartedAt: ContinuousClock.Instant?
    var clearCaptionInstant: ContinuousClock.Instant?
    /// Clauses assembled into the sentence on screen. See `SentenceAssembler`.
    var sentence = SentenceAssembler()
    /// Which sentence the translation on screen belongs to, so a stale one can
    /// be dimmed rather than cleared, and cleared only once it is two sentences
    /// behind. Nil when the row is empty.
    var shownTranslationID: Int?

    /// Identifies the sentence whose original is on screen right now.
    ///
    /// A translation takes a second or two, by which time the speaker may have
    /// started the next sentence. Without this the translation line kept
    /// whatever arrived last regardless of what was above it — measured: the
    /// bubble read "direkt auf dem Gerät" over "This application generates
    /// subtitles for everything that is played on Mac", two different
    /// sentences stacked as if they were a pair. A translation is now only
    /// shown while its own original is still displayed.
    var displayLifecycle = CaptionDisplayLifecycle()

    /// Bumped by start(), so an async result from the previous session cannot
    /// patch a line of this one that happens to share an index.
    private(set) var sessionGeneration = 0

    // Auto language detection. The detected language is always tracked,
    // because translation needs a real source language rather than whatever
    // locale happens to be selected.
    var detector = LanguageDetector()
    var detectedLanguage: String?
    /// The PCM format the capture stream is currently converting into. If a
    /// language switch changes it, capture has to be restarted too or we would
    /// feed the new engine buffers in the old engine's format.
    private var captureFormat: AVAudioFormat?

    // MARK: - Status

    /// The menu-bar status line.
    ///
    /// Takes a `String.LocalizationValue` rather than a `String` on purpose: a
    /// bare literal at a call site then goes through the catalog automatically,
    /// and forgetting one becomes a compile-time question instead of something
    /// you only discover by launching in German. Every status the user reads
    /// while captions start, run and fail comes through here.
    func setStatus(_ text: String.LocalizationValue) {
        setStatus(localized: String(localized: text))
    }

    /// For text that is already localised — the ASR and translator progress
    /// sinks, whose messages carry runtime percentages and so are localised at
    /// the producer.
    func setStatus(localized text: String) {
        statusLine = text
        onStatusChanged()
    }

    // MARK: - Commands

    func toggle() {
        state.isActive ? stop() : start()
    }

    /// The gap threshold decides where sentences break, so a change should
    /// land on the session the user is watching rather than the next one.
    func applySpeechGapSettings() {
        resources.capture.applySpeechGapSettings()
    }

    /// "Include my microphone" changed; a running capture acts on it now.
    func applyMicSetting() async {
        await resources.capture.applyMicSetting()
        // Say what happened: turning it off mid-session is exactly
        // the moment someone wants confirmation that it is off.
        switch resources.capture.micStatus {
        case .off where state.isActive:
            setStatus("Microphone released — captions continue from system audio")
        case .mixing:
            setStatus("Microphone added to the captions")
        case .denied:
            setStatus("Captions run without your microphone — allow Syllivra under System Settings → Privacy & Security → Microphone")
        case .failed:
            setStatus("Captions run without your microphone — it could not be started")
        default:
            break
        }
    }

    /// A new translation target from the menu bar or Settings. The caller
    /// swaps the translator afterwards.
    func setTranslationTarget(_ target: String?) {
        translation.translateTo = target
        // Hold the row open for as long as translation is on, so the
        // bubble does not change height every time a translation
        // lands and clears.
        overlay.reservesTranslationRow =
            target != nil && preferences.captionStyle.showTranslation
        if target == nil { overlay.applyStyle(preferences.captionStyle) }
    }

    /// Live/at-sentence-end changed: drop what live mode had queued and
    /// translate the open sentence under the new rule.
    func translationTimingChanged() {
        translation.invalidateLiveTranslation()
        kickLiveTranslation(of: sentence.liveText,
                            sentenceID: displayLifecycle.sentenceID)
    }

    /// The single place recording is turned on or off, wherever the request
    /// came from.
    func setSaveTranscript(_ on: Bool) {
        guard on != recorder.saveTranscript else { return }
        recorder.setSaveTranscript(on)

        // Say the quiet part once, the first time it is switched on.
        if recorder.saveTranscript, !preferences.recordingNoticeShown {
            preferences.recordingNoticeShown = true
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

        if state.isActive {
            Task { @MainActor in
                await self.applyRecordingPreference()
                onMenuRebuild()
            }
        } else {
            onMenuRebuild()
        }
    }

    /// Recording was switched on or off while a session runs.
    private func applyRecordingPreference() async {
        if recorder.saveTranscript { await beginRecording() } else { await recorder.endRecording() }
    }

    /// The backstop for a quit that never asked: closing the sentence is
    /// idempotent. The real flush is `flushOnQuit()`.
    func closeForTermination() {
        translation.invalidateLiveTranslation()
        closeSentence()
    }

    /// Everything a quit owes the transcript: the sentence in progress, the
    /// write it queues, and the handle.
    @MainActor
    func flushOnQuit() async {
        // The sentence the recogniser is still assembling at ⌘Q is real speech.
        // Nothing else ever closes it — `closeSentence()` runs on punctuation, a
        // speech gap, the length cap, and teardown — so quitting dropped the
        // last line of every session that ended with the app rather than with
        // punctuation, even though the words were recognised and on screen.
        closeSentence()
        // That sentence queued a transcript write, and the store drops an append
        // that arrives after `end()`.
        await drainTranscriptWrites(within: .seconds(2))
        await recorder.endRecording()
    }

    /// Wait for every queued transcript write to reach the store, or for the
    /// budget to run out. See `TranscriptRecorder.drainWrites(within:)`.
    @MainActor
    func drainTranscriptWrites(within budget: Duration) async {
        await recorder.drainWrites(within: budget)
    }

    func beginRecording() async {
        // Unknown until speech is heard; the store adopts the first line's.
        await recorder.beginRecording(locale: detectedLanguage ?? TranscriptStore.unknownLocale,
                                      translateTo: translation.translateTo)
    }

    /// The running "what did I miss" flash. See `showRecentCaptions()`.
    var recentFlashTask: Task<Void, Never>?
    func start() {
        guard !CaptionSession.shared.isRemovingModels else {
            setStatus("Model files are being removed. Wait for that to finish.")
            return
        }
        // Ignore a second Start while one is already in flight. Without this,
        // two starts each brought up their own SCStream and their own ASR pump,
        // and two pumps calling process() concurrently is the exact overlap
        // StreamingASRBackend documents as a reproduced crash.
        guard state == .idle else {
            // Silently returning here is what made the wedge invisible: during a
            // teardown the menu said Idle and offered Start, and every press did
            // nothing at all.
            if state == .stopping { setStatus("Still stopping — try again in a moment") }
            return
        }
        // The other half of "one translator at a time". Re-translation refuses
        // to start during a session; without this, a session was free to start
        // during a re-translation — the same two multi-gigabyte models in
        // memory at once, by the other route, on a machine this app has
        // already been taught not to push into swap.
        guard !CaptionSession.shared.isProcessingTranscript else {
            setStatus(CaptionSession.shared.transcriptWorkMessage)
            overlay.show(text: String(localized: CaptionSession.shared.transcriptWorkMessage),
                         isFinal: true)
            return
        }
        // There is one speech engine. Missing bytes before setup is done mean
        // setup explains the download first; after setup, Start downloads
        // them and says so.
        let needsDownload = !SpeechModel.isInstalled()
        if needsDownload, Onboarding.needsRun {
            OnboardingWindowController.shared.show(state: SettingsWindowController.state)
            return
        }
        failureAction = nil
        if needsDownload {
            if let shortfall = Self.diskShortfall(for: SpeechModel.asset(), available: ModelRegistry.availableDiskBytes()) {
                setStatus(localized: shortfall)
                overlay.show(text: shortfall, isFinal: true)
                failureAction = .openStorageSettings
                return
            }
            setStatus("Downloading speech model…")
        }
        state = .starting
        // A translator written off in an earlier session gets a fresh chance.
        translation.startSession()
        resources.gapTask?.cancel()
        resources.gapTask = nil
        showedAnyCaption = false
        captionFirstTextLogged = false
        captionFirstFinalLogged = false
        captionWarmStart = resources.pool.isPrepared
        captionStartInstant = .now
        captionCaptureStartedAt = nil
        clearCaptionInstant = nil
        overlay.reservesTranslationRow =
            translation.translateTo != nil && preferences.captionStyle.showTranslation
        recorder.startSession()
        captionSpeakerTimeline = CaptionSpeakerTimeline()
        captionSentenceIDs.removeAll()
        shownTranslationID = nil
        displayLifecycle = CaptionDisplayLifecycle()
        // A recap flash from the previous session has nothing to restore into
        // this one; its generation guard would drop it anyway, but a pending
        // task that outlives its subject is worth ending outright.
        recentFlashTask?.cancel()
        recentFlashTask = nil
        sessionGeneration += 1
        sentence.reset()
        detector.reset()
        detectedLanguage = nil
        setStatus("Starting…")
        overlay.show(text: String(localized: "starting…"), isFinal: false)

        // The asset this load's outcome — damage or health — is recorded for.
        let asrAssetID = AssetID.speech

        resources.startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let backend = resources.pool.currentBackend
                NSLog("Syllivra engine: preparing \(backend.name)")
                let prepareStarted = self.captionStartInstant ?? .now
                // Before any download or model load: without Screen Recording
                // they would all end in a capture that cannot start.
                guard await screenRecording.probe() else {
                    screenRecording.request()
                    throw ScreenRecordingPermission.Missing()
                }
                try Task.checkCancellation()
                do {
                    let acquired = try await resources.pool.acquire { [weak self] msg in
                        Task { @MainActor [weak self] in
                            guard let self, self.state == .starting else { return }
                            self.setStatus(localized: msg)
                            self.overlay.show(text: msg, isFinal: false)
                        }
                    }
                    resources.backend = acquired
                    resources.sink.point(at: acquired)
                    let generation = sessionGeneration
                    acquired.setFailureHandler { [weak self, weak acquired] reason in
                        Task { @MainActor in
                            guard let self, let acquired,
                                  self.sessionGeneration == generation,
                                  self.resources.backend === acquired,
                                  self.state.isActive else { return }
                            Diagnostics.recordFailure(operation: "captions.asr", reason: reason)
                            await self.stopAsync()
                            self.setStatus(localized: reason)
                            self.overlay.show(text: reason, isFinal: true)
                        }
                    }
                    Diagnostics.recordTiming(operation: "captions.asr.prepare",
                                             seconds: Diagnostics.elapsedSeconds(since: prepareStarted),
                                             cold: !self.captionWarmStart)
                    // Every await below is a place the user may have pressed
                    // Stop — prepare() alone can be a multi-gigabyte download.
                    // Bail before touching the microphone-equivalent, not after.
                    try Task.checkCancellation()

                    let backendStart = ContinuousClock.now
                    try await acquired.start { [weak self] chunk in
                        Task { @MainActor [weak self] in self?.render(chunk) }
                    }
                    Diagnostics.recordTiming(operation: "captions.backend.start",
                                             seconds: Diagnostics.elapsedSeconds(since: backendStart),
                                             cold: !self.captionWarmStart)
                } catch {
                    // The inner catch exists to scope damage-recording to the
                    // MODEL failing: everything after this point (capture,
                    // permissions) fails for reasons no re-download fixes.
                    if LoadHealth.shouldRecordLoadFailure(error) {
                        LoadHealth.recordFailureIfInstalled(
                            asrAssetID, reason: DiagnosticsRedactor.redact(error.localizedDescription))
                    }
                    throw error
                }
                LoadHealth.clear(asrAssetID)
                try Task.checkCancellation()

                guard let backend = resources.backend,
                      let fmt = await backend.inputFormat else {
                    throw BackendError.notPrepared
                }

                if preferences.captionIdentifySpeakers, fmt.sampleRate == 16_000 {
                    prepareCaptionSpeakers()
                    await resources.speakerPreparation?.value
                    try Task.checkCancellation()
                }
                try Task.checkCancellation()
                captureFormat = fmt
                let captureStart = ContinuousClock.now
                try await resources.capture.start(
                    targetFormat: fmt,
                    // Capture the backend we are starting WITH, rather than
                    // reading self.backend on each buffer. This closure runs on
                    // the capture queue ~50×/s while the main actor may be
                    // reassigning that property during an engine swap — an
                    // unsynchronised read/write of a class reference. Binding it
                    // once also guarantees the audio goes to the engine the
                    // stream was configured for.
                    onBuffer: { [captureSink = resources.sink, speakerSink = resources.speakerSink] buf in
                        captureSink.feed(buf)
                        speakerSink.feed(buf)
                    },
                    onState: { audio in
                        Task { @MainActor [self] in self.captureStateChanged(audio) }
                    })
                self.captionCaptureStartedAt = .now
                Diagnostics.recordTiming(operation: "captions.capture.start",
                                         seconds: Diagnostics.elapsedSeconds(since: captureStart),
                                         cold: !self.captionWarmStart)
                // Commit on a pause, which is what makes a finished sentence
                // translate when the speaker stops rather than when a 3.5 s
                // budget runs out.
                resources.capture.onSpeechGap = { [weak self] range in
                    Task { @MainActor in self?.scheduleSpeechGapCommit(range) }
                }

                if recorder.saveTranscript { await beginRecording() }
                // Stop may have arrived while capture or recording was starting.
                try Task.checkCancellation()
                state = .running
                setListeningStatus()
                // ASR must be visible while the optional translator warms up.
                overlay.show(text: String(localized: "listening…"), isFinal: false)
                // The global hotkey gives no feedback a screen reader can
                // perceive; a no-op unless one is listening.
                announce(String(localized: "Captions started"))
                // The mic is an addition; its failure is reported, never
                // propagated — but silently running without it would break
                // the transcript the user turned it on for.
                switch resources.capture.micStatus {
                case .denied:
                    setStatus("Captions run without your microphone — allow Syllivra under System Settings → Privacy & Security → Microphone")
                case .failed:
                    setStatus("Captions run without your microphone — it could not be started")
                case .off, .mixing:
                    break
                }
                NSLog("Syllivra engine: started; preparing translator")
                await translation.prepareTranslatorIfNeeded()
                kickLiveTranslation(of: sentence.liveText,
                                    sentenceID: displayLifecycle.sentenceID)
                // Translator preparation may finish after the first caption.
                // Never paint the listening placeholder over that caption.
                if state == .running, !showedAnyCaption {
                    overlay.show(text: String(localized: "listening…"), isFinal: false)
                }
            } catch is CancellationError {
                // stopAsync() is awaiting us; it owns the teardown from here.
                NSLog("Syllivra engine: start cancelled before capture began")
            } catch let e as URLError where e.code == .cancelled {
                // The same event, spelled differently. FluidAudio's downloader
                // cancels the underlying URLSessionDataTask, so a Stop pressed
                // during the first model download surfaces as URLError.cancelled
                // and not CancellationError — which used to fall through to the
                // branch below, stomp `state` back to .idle while stopAsync was
                // mid-teardown holding .stopping, and show the user "Error:
                // cancelled" for something they had just asked for.
                NSLog("Syllivra engine: start cancelled during download")
            } catch {
                let msg = error.localizedDescription
                // Claim the teardown before the first await. `state` is only
                // touched on the main actor, so this pair is atomic against
                // stopAsync — whichever gets here first owns it, and the other
                // sees .stopping and leaves the resources alone.
                let ownsTeardown = (state == .starting)
                if ownsTeardown { state = .stopping }
                // The failure most likely on a first run — Screen Recording not
                // granted, thrown from resources.capture.start — happens AFTER prepare and
                // start have both succeeded, so the model is loaded and the pump
                // is looping. Setting .idle and returning left both running with
                // the menu claiming there was no session.
                if ownsTeardown {
                    await releaseSessionResources()
                    state = .idle
                }
                // The bubble can be switched off entirely (Settings → Captions),
                // and a bare "Error" in the menu is then the only thing a failed
                // first download says. Put the reason where it is always visible.
                // After the teardown, so nothing it does overwrites the reason.
                let failure = Self.startFailure(for: error,
                                                speechModelDamaged: LoadHealth.all[asrAssetID] != nil)
                setStatus(localized: failure.message)
                failureAction = failure.action
                overlay.show(text: failure.message, isFinal: true)
                NSLog("Syllivra start failed: \(msg)")
            }
        }
    }

    /// "Listening", plus the spoken language once it is actually detected.
    /// Never the recogniser's locale hint: that is fixed and says nothing
    /// about the audio.
    func setListeningStatus() {
        guard let code = detectedLanguage else {
            setStatus("Listening")
            return
        }
        let name = Locale.current.localizedString(forLanguageCode: code) ?? code
        setStatus("Listening · \(name)")
    }

    func stop() {
        Task { @MainActor in await stopAsync() }
    }

    /// The awaitable form. `stop()` deliberately returns immediately for the
    /// menu, but anything that needs the models actually released — deleting
    /// them, for one — has to be able to wait for the teardown.
    func stopAsync() async {
        guard state != .stopping else { return }
        // Announce only what actually stopped. stopAsync is also the teardown
        // path releaseEverything() takes when Settings deletes a model with
        // nothing running, and a VoiceOver user was told "Captions stopped"
        // for deleting weights while idle.
        let wasRunning = state.isActive
        state = .stopping
        // Not "Captions off". Cancelling a model download in flight can take a moment,
        // and this await used to sit behind a menu that already said off and
        // offered Start — while `start()` bailed on `guard state == .idle`, so
        // every press was silently ignored.
        setStatus("Stopping…")
        overlay.clear()
        resources.startTask?.cancel()
        translation.cancelSwap()
        await resources.stopCapture()
        if wasRunning { announce(String(localized: "Captions stopped")) }
        await translation.stopLiveTranslation()

        // Cancel an in-flight start and WAIT for it. Cancellation alone is not
        // enough: the start Task may be suspended inside a model download, and
        // if we tore down here without waiting it would resume afterwards and
        // bring the audio stream up behind our back — capture running with the
        // menu reading "Start captions".
        await resources.startTask?.value
        resources.startTask = nil

        // A translator swap is fired and forgotten from the notification, so it
        // can be mid-load right now and would otherwise finish onto a session
        // that no longer exists.
        await translation.finishSwap()

        // Order inside: backend.stop() emits whatever was still volatile, and
        // closeSentence() catches the sentence it lands in, so the last thing
        // said reaches the transcript instead of being dropped with the session.
        // Queued transcript writes then have to land before the recording
        // closes: TranscriptStore is an actor, so once end() has closed the
        // handle a still-pending append is silently dropped.
        await releaseSessionResources()
        overlay.clear()
        state = .idle
        translation.scheduleTranslatorEvictionIfIdle()
        // The status said "Stopping…" for the whole teardown; say what is true
        // now that it has finished.
        setStatus("Captions off")
    }

    /// Hand back everything a session holds.
    ///
    /// Split out of `stopAsync()` so the failed-start path can share it. The
    /// property that makes that safe is what it does NOT do: it never touches
    /// `resources.startTask`. Calling `stopAsync()` from inside the start Task would
    /// make that task await its own `resources.startTask?.value` and never return.
    ///
    /// Every step is safe on a session that never got that far — `resources.capture.stop()`
    /// nils a stream that was never created, `backend.stop()` no-ops on a nil
    /// pump, `TranscriptStore.end()` returns on a nil handle — which is why the
    /// two callers can both run it without coordinating.
    @MainActor
    private func releaseSessionResources() async {
        if let timeline = await resources.stopAudio() {
            captionSpeakerTimeline = timeline
            refreshCaptionSpeakers()
        }
        closeSentence()
        await translation.waitForSentenceTranslations()
        await recorder.finishPendingWrites()
        await recorder.endRecording()
        MemoryPolicy.releaseCaches()
        NSLog("Syllivra memory: session released — \(MemoryPolicy.describeFootprint())")
    }

    /// Stop and drop every loaded model, so their files can be removed for real.
    @MainActor
    func releaseModels() async {
        await stopAsync()
        // A second deletion request can arrive while stopAsync is already in
        // .stopping. Wait for the optional native owner too before unlinking.
        resources.speakerSink.point(at: nil)
        resources.speakerPreparation?.cancel()
        await resources.speakerPreparation?.value
        await resources.speakerTracker?.stop()
        await resources.pool.invalidate()
        await translation.unloadTranslator(reason: "model deletion")
    }

}

extension CaptionPipeline: TranslationCoordinatorHost {
    var captionState: CaptionSessionState { state }
    var preparationSourceLanguage: String { detectedLanguage ?? fallbackSourceLanguage }
    var liveDisplay: CaptionDisplayLifecycle { displayLifecycle }
    var liveSentenceText: String { sentence.liveText }
    func translationStatus(_ text: String.LocalizationValue) { setStatus(text) }
    func translationStatus(localized text: String) { setStatus(localized: text) }
    func showLiveTranslation(_ text: String, sentenceID: Int) {
        overlay.showTranslation(text, forSentenceID: sentenceID)
        shownTranslationID = sentenceID
    }
}
