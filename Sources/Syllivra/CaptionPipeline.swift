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

    init(overlay: OverlayWindow = OverlayWindow()) {
        self.overlay = overlay
        recorder.onRecordingChanged = { [weak self] on in
            guard let self else { return }
            self.overlay.isRecording = on
            self.onIndicatorChanged()
        }
        recorder.onStatus = { [weak self] text in self?.setStatus(text) }
        translation.host = self
    }

    let overlay: OverlayWindow
    /// Each recognition path owns a warm model and leases it while feeding audio.
    private(set) lazy var resources: CaptionSessionResources = CaptionSessionResources(makeBackend: { [weak self] in
        let pool = self?.resources.pool
        return CaptionPipeline.makeActiveBackend(metricScope: { [weak pool] in pool?.metricScope ?? .captions })
    })
    private var engine = ASREngine.effective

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
        return (String(localized: "Error: \(error.localizedDescription)"), nil)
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
        ASREngine.selected = .nemotron
        if state == .idle { start() }
    }

    private var captionSpeakerTimeline = CaptionSpeakerTimeline()
    private var captionSentenceIDs: [Int: Int] = [:]
    /// The session's lines and their opt-in on-disk copy.
    let recorder = TranscriptRecorder()

    @MainActor private func prepareCaptionSpeakers() {
        guard preferences.captionIdentifySpeakers else { return }
        let generation = sessionGeneration
        resources.speakerPreparation = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let engine = try await Task.detached(priority: .userInitiated) {
                    try CaptionSpeakerTracker.installedEngine()
                }.value
                guard !Task.isCancelled, self.sessionGeneration == generation, self.state.isActive else {
                    engine.stop()
                    return
                }
                // Load before audio capture starts so the speaker and ASR clocks
                // both begin at sample zero. A missing model never stops captions.
                let tracker = CaptionSpeakerTracker(engine: engine, onUpdate: { [weak self] timeline in
                    Task { @MainActor in
                        guard let self, self.sessionGeneration == generation,
                              timeline.confirmedThrough >= self.captionSpeakerTimeline.confirmedThrough else { return }
                        self.captionSpeakerTimeline = timeline
                        self.refreshCaptionSpeakers()
                    }
                }, onFailure: { [weak self] reason in
                    Task { @MainActor in
                        guard let self, self.sessionGeneration == generation else { return }
                        Diagnostics.recordFailure(operation: "captions.speakers", reason: reason)
                        self.setStatus("Speaker labels unavailable — captions continue")
                    }
                })
                self.resources.speakerTracker = tracker
                self.resources.speakerSink.point(at: tracker)
            } catch {
                Diagnostics.recordFailure(operation: "captions.speakers", reason: DiagnosticsRedactor.redact(error.localizedDescription))
                self.setStatus("Speaker labels unavailable — captions continue")
            }
        }
    }

    @MainActor private func refreshCaptionSpeakers() {
        for (index, annotation) in recorder.applySpeakers(captionSpeakerTimeline) {
            if let sentenceID = captionSentenceIDs[index] {
                overlay.showSpeaker(CaptionSpeakerAnnotation.label(speaker: annotation.speaker, overlapping: annotation.overlapping),
                                    forSentenceID: sentenceID)
            }
        }
    }

    /// Recognition is always the selected ASR engine.
    static func makeActiveBackend(metricScope: @escaping @Sendable () -> ASRAdaptivePolicy.Scope = { .captions }) -> TranscriptionBackend {
        let selected = ASREngine.effective
        let metrics: @Sendable (StreamingASRMetrics) -> Void = { metrics in
            let scope = metricScope()
            Task { @MainActor in
                Diagnostics.recordTiming(operation: "\(scope.rawValue).asr.rtf",
                                         seconds: metrics.realTimeFactor,
                                         cold: false)
                Diagnostics.recordTiming(operation: "\(scope.rawValue).asr.backlog",
                                         seconds: metrics.peakBacklogSeconds,
                                         cold: false)
                if metrics.droppedAudioSeconds > 0 {
                    ASRAdaptivePolicy.markOverloaded(scope: scope)
                    Diagnostics.recordTiming(operation: "\(scope.rawValue).asr.dropped",
                                             seconds: metrics.droppedAudioSeconds,
                                             cold: false)
                    Diagnostics.recordFailure(
                        operation: "\(scope.rawValue).audio",
                        reason: String(format: "dropped %.3fs of backlog audio",
                                       metrics.droppedAudioSeconds))
                }
            }
        }
        guard selected == .nemotron else {
            return selected.makeBackend(onMetrics: metrics)
        }

        let preferredTier = NemotronEngine.selectedChunkMs
        let installed = Set(NemotronEngine.availableChunkMs.filter {
            NemotronEngine.isDownloaded(chunkMs: $0)
        })
        let tier = NemotronEngine.hasExplicitChunkSelection
            ? preferredTier
            : ASRAdaptivePolicy.chooseRuntimeTier(preferred: preferredTier,
                                                   available: NemotronEngine.availableChunkMs,
                                                   installed: installed,
                                                   scope: .captions)
        let name = String(localized: "NVIDIA Nemotron (streaming, on-device)")
        return StreamingASRBackend(
            name: name,
            engine: NemotronEngine(chunkMs: tier),
            onPerformance: { rtf, _ in
                let scope = metricScope()
                Task { @MainActor in
                    ASRAdaptivePolicy.record(realTimeFactor: rtf, tier: tier, scope: scope)
                }
            },
            onMetrics: metrics,
            onBackpressure: { backlogSeconds in
                let scope = metricScope()
                Task { @MainActor in
                    ASRAdaptivePolicy.markOverloaded(scope: scope)
                    Diagnostics.recordTiming(operation: "\(scope.rawValue).asr.backpressure",
                                             seconds: backlogSeconds,
                                             cold: false)
                }
            })
    }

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

    private(set) var state: CaptionSessionState = .idle {
        didSet {
            guard state != oldValue else { return }
            // The Settings window gates model deletion on this, and the
            // Captions pane labels its Start/Stop button from it.
            CaptionSession.shared.publish(state)
            if state.isActive != oldValue.isActive { onIndicatorChanged() }
        }
    }

    /// The in-flight start. Held so `stopAsync()` can cancel it and wait for it
    /// to actually leave the engine before tearing anything down.
    /// Coalesces repeated gap callbacks and is cancelled by teardown. The
    /// callback itself runs on the capture queue; only this task touches the
    /// main-actor sentence state.

    private var locale = Locale(identifier: "en-US")
    private(set) var statusLine = String(localized: "Captions off")

    private var showedAnyCaption = false
    private var captionFirstTextLogged = false
    private var captionFirstFinalLogged = false
    private var captionWarmStart = false
    private var captionStartInstant: ContinuousClock.Instant?
    private var captionCaptureStartedAt: ContinuousClock.Instant?
    private var clearCaptionInstant: ContinuousClock.Instant?
    /// Clauses assembled into the sentence on screen. See `SentenceAssembler`.
    private(set) var sentence = SentenceAssembler()
    /// Which sentence the translation on screen belongs to, so a stale one can
    /// be dimmed rather than cleared, and cleared only once it is two sentences
    /// behind. Nil when the row is empty.
    private var shownTranslationID: Int?

    /// Identifies the sentence whose original is on screen right now.
    ///
    /// A translation takes a second or two, by which time the speaker may have
    /// started the next sentence. Without this the translation line kept
    /// whatever arrived last regardless of what was above it — measured: the
    /// bubble read "direkt auf dem Gerät" over "This application generates
    /// subtitles for everything that is played on Mac", two different
    /// sentences stacked as if they were a pair. A translation is now only
    /// shown while its own original is still displayed.
    private var displayLifecycle = CaptionDisplayLifecycle()

    /// Bumped by start(), so an async result from the previous session cannot
    /// patch a line of this one that happens to share an index.
    private var sessionGeneration = 0

    // Auto language detection. `autoLanguage` controls whether a confident
    // detection also SWITCHES the recogniser; the detected language is always
    // tracked, because translation needs a real source language rather than
    // whatever locale happens to be selected.
    private var detector = LanguageDetector()
    private var detectedLanguage: String?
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
            target != nil && CaptionStyle.current.showTranslation
        if target == nil { overlay.applyStyle(CaptionStyle.current) }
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
        if recorder.saveTranscript, !UserDefaults.standard.bool(forKey: "recordingNoticeShown") {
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

    func copyCurrentLine() {
        let line = sentence.lastFinalText.isEmpty
            ? CaptionVocabulary.preservingSpelling(in: sentence.lastVolatileText) : sentence.lastFinalText
        guard !line.isEmpty else { return }
        Clipboard.copy(line)
        setStatus("Line copied")
    }

    func copyWholeSession() {
        let lines = recorder.lines
        guard !lines.isEmpty else { return }
        Clipboard.copy(Export.txt(lines))
        setStatus("Session copied (\(lines.count) lines)")
    }

    /// Save the current live session directly into the transcript library. This
    /// is intentionally independent of the opt-in persistent recorder.
    func saveSubtitlesTranscript() async -> SessionRef? {
        guard !recorder.isSavingCopy else { return nil }
        overlay.showTranscriptSaveStatus(String(localized: "Saving transcript…"))
        // The recorder freezes the tapped session and library before waiting
        // for translations.
        switch await recorder.saveCopy(translations: translation.sentenceTasks,
                                       targets: translation.sentenceTargets,
                                       translateTo: translation.translateTo,
                                       detectedLanguage: detectedLanguage) {
        case .busy:
            return nil
        case .empty:
            setStatus("That transcript has no lines.")
            overlay.showTranscriptSaveStatus(String(localized: "That transcript has no lines."))
            return nil
        case .saved(let session):
            SessionCatalog.invalidate()
            setStatus("Transcript saved to library")
            overlay.showTranscriptSaveStatus(String(localized: "Saved to Transcripts")) {
                SettingsWindowController.openTranscript(session)
            }
            return session
        case .failed(let error):
            NSLog("Syllivra transcript library save failed: \(error.localizedDescription)")
            setStatus("Could not save transcript")
            overlay.showTranscriptSaveStatus(String(localized: "Could not save transcript"))
            return nil
        }
    }

    func beginRecording() async {
        // Unknown until speech is heard; the store adopts the first line's.
        await recorder.beginRecording(locale: detectedLanguage ?? TranscriptStore.unknownLocale,
                                      translateTo: translation.translateTo)
    }

    /// Swap engines live. Recognition restarts; capture keeps running, so no
    /// audio is lost beyond the model-load gap.
    private var engineTier = NemotronEngine.selectedChunkMs

    func engineChanged(to new: ASREngine) {
        // The tier is part of the engine's identity: same enum case, different
        // tier means a different model on disk and a different backend.
        let newTier = NemotronEngine.selectedChunkMs
        guard new != engine || newTier != engineTier else { return }
        engine = new
        engineTier = newTier
        ASREngine.selected = new
        // `.running`, not `isActive`. `isActive` includes `.starting`, so
        // changing engine while the first download was in flight spawned this
        // untracked task to stop and rebuild the backend the start Task was at
        // that moment loading into.
        let wasRunning = state == .running
        Task { @MainActor in
            if state.isActive { await stopAsync() }
            let pool = resources.pool
            await pool.replace(with: Self.makeActiveBackend(metricScope: { [weak pool] in pool?.metricScope ?? .captions }))
            if wasRunning, state == .idle { start() }
            onMenuRebuild()
        }
    }

    /// "What did I miss": flash the last few closed sentences in the bubble,
    /// then hand the display back to the live caption. Recognition already
    /// holds them — sessionLines is the in-memory session record whether or
    /// not saving is on — the overlay just never looked back. A new chunk
    /// arriving mid-flash simply overwrites it; live always wins.
    private var recentFlashTask: Task<Void, Never>?
    func showRecentCaptions() {
        guard state == .running else { return }
        let recent = recorder.lines.suffix(3).enumerated().map { index, segment in
            CaptionHistoryEntry(sentenceID: -1_000_000 - index,
                                 original: segment.text,
                                 translation: segment.tr,
                                 speakerLabel: segment.speakerLabel)
        }
        guard !recent.isEmpty else { return }
        recentFlashTask?.cancel()
        overlay.showHistory(recent)
        let generation = sessionGeneration
        recentFlashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            // The generation guard, not just `.running`: Stop-then-Start
            // inside the flash window leaves a NEW session running, and this
            // task would otherwise paint the previous session's snapshot over
            // its "listening…" line.
            guard let self, !Task.isCancelled, self.state == .running,
                  self.sessionGeneration == generation else { return }
            var parts = self.sentence.parts
            if !self.sentence.lastVolatileText.isEmpty { parts.append(self.sentence.lastVolatileText) }
            let live = SentenceAssembler.trimmedForDisplay(parts)
            // Falling back to lastFinalText is what keeps the display contract:
            // between a closed sentence and the next one's first volatile,
            // BOTH sentenceParts and lastVolatileText are empty, and showing
            // that emptied the bubble — erasing the sentence that is supposed
            // to stay on screen until its successor replaces it.
            self.overlay.clearHistory()
            if live.isEmpty {
                guard !self.sentence.lastFinalText.isEmpty else { return }
                self.overlay.show(text: self.sentence.lastFinalText, isFinal: true,
                                 sentenceID: self.displayLifecycle.sentenceID)
            } else {
                self.overlay.show(text: live, isFinal: self.sentence.lastVolatileText.isEmpty,
                                 sentenceID: self.displayLifecycle.sentenceID)
            }
        }
    }

    /// Wipe what is on screen, and keep it wiped until the next sentence.
    ///
    /// Display only: the sentence being assembled still reaches the transcript,
    /// and the recogniser is untouched. Without the suppression the very next
    /// volatile chunk would redraw the whole assembled sentence — including the
    /// words just cleared — which makes the button look broken. Recording it
    /// against the sentence ID means normal captions resume by themselves when
    /// the speaker starts the next one; there is no state to get stuck in.
    func clearCaption() {
        translation.invalidateLiveTranslation()
        // Commit the current display state before hiding it. Volatile text is
        // cumulative, so it belongs after the settled parts and must not be
        // redisplayed by the next ASR revision.
        sentence.commitVolatile()
        if !sentence.isEmpty {
            closeSentence()
        }
        displayLifecycle.clearCurrentSentence()
        clearCaptionInstant = .now
        recentFlashTask?.cancel()
        recentFlashTask = nil
        overlay.clearHistory(keepVisible: true)
        shownTranslationID = nil
    }

    /// The caption label's value changes silently — macOS has no SwiftUI-style
    /// live region — so without explicit announcements assistive tech never
    /// learns a caption arrived, and for a deaf-blind user on a braille
    /// display the captions ARE the product. A no-op unless VoiceOver (or
    /// another assistive client) is listening.
    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any,
                             notification: .announcementRequested,
                             userInfo: [.announcement: text,
                                        .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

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
        let chosen = ASREngine.effective
        if chosen.needsDownload, Onboarding.needsRun, !TestHooks.autostart {
            OnboardingWindowController.shared.show(state: SettingsWindowController.state)
            return
        }
        failureAction = nil
        if chosen.needsDownload {
            if let asset = chosen.assetDescriptors.first(where: { $0.id == chosen.activeAssetID }),
               let shortfall = Self.diskShortfall(for: asset, available: ModelRegistry.availableDiskBytes()) {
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
            translation.translateTo != nil && CaptionStyle.current.showTranslation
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

        // Frozen with the backend this session starts WITH. Engine and tier
        // are both user-switchable mid-load, and re-reading `.effective` at
        // the end would attribute this load's outcome — damage or health —
        // to whichever model happens to be selected by then.
        let asrAssetID = ASREngine.effective.activeAssetID

        resources.startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let backend = resources.pool.currentBackend
                NSLog("Syllivra engine: preparing \(backend.name)")
                let prepareStarted = self.captionStartInstant ?? .now
                // Before any download or model load: without Screen Recording
                // they would all end in a capture that cannot start.
                guard await ScreenRecordingPermission.probe() else {
                    ScreenRecordingPermission.request()
                    throw ScreenRecordingPermission.Missing()
                }
                try Task.checkCancellation()
                do {
                    let acquired = try await resources.pool.acquire(locale: locale) { [weak self] msg in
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
                            self.setStatus("Error: \(reason)")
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

    /// Schedule one pause commit at a time. A capture callback can arrive
    /// again while the previous watermark is still draining; the newest gap is
    /// the only boundary worth committing.
    private func scheduleSpeechGapCommit(_ range: Range<Int>) {
        resources.gapTask?.cancel()
        let generation = sessionGeneration
        resources.gapTask = Task { @MainActor [weak self] in
            await self?.commitAtSpeechGap(range, generation: generation)
        }
    }

    /// Commit whatever is pending because the speaker paused. The capture
    /// detector reports a 48 kHz sample-clock range; the backend waits until
    /// its converted queue has processed that same point before flushing. This
    /// removes the old fixed sleeps and keeps sentence boundaries stable when
    /// the model is faster or slower than the balanced tier.
    private func commitAtSpeechGap(_ range: Range<Int>, generation: Int) async {
        guard state == .running, generation == sessionGeneration else { return }
        guard let backend = resources.backend else { return }
        let sampleRate = await backend.inputFormat?.sampleRate ?? 16_000
        let target = Int(ceil(Double(range.upperBound)
                              / SystemAudioCapture.streamSampleRate
                              * sampleRate))
        await backend.drain(toAudioSample: target)
        guard !Task.isCancelled,
              state == .running,
              generation == sessionGeneration else { return }
        await backend.flushPending()
        guard !Task.isCancelled,
              state == .running,
              generation == sessionGeneration else { return }

        // Punctuation is the ASR endpoint. A pause after a comma or colon is
        // only acoustic evidence, so keep the thought open and wait for either
        // punctuation, another confirmed gap, or the length cap.
        if sentence.endsMidClause {
            return
        }
        closeSentence()
    }

    /// "Listening", plus the spoken language once it is actually detected.
    /// Never the recogniser's locale hint: that is fixed and says nothing
    /// about the audio.
    private func setListeningStatus() {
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
        let pool = resources.pool
        await pool.replace(with: Self.makeActiveBackend(metricScope: { [weak pool] in pool?.metricScope ?? .captions }))
        await translation.unloadTranslator(reason: "model deletion")
    }

    /// Silence is not the same as a broken pipeline, and the UI must not let the
    /// two look alike. With nothing playing, capture keeps running perfectly and
    /// delivers pure zeros forever; if the buffers themselves stop, the stream
    /// died and that is a real error.
    @MainActor
    func captureStateChanged(_ audio: SystemAudioCapture.State) {
        // Named `audio` rather than `state` so it cannot be confused with the
        // session state below — they mean very different things, and the
        // original shadowing hid which one this guard was testing.
        guard state == .running else { return }
        if TestHooks.verboseLogging {
            NSLog("Syllivra capture state: \(audio)")
        }
        switch audio {
        case .audible:
            setListeningStatus()
        case .silent:
            // Utterance boundary: commit the volatile tail so it reaches the
            // transcript and the translator.
            if let backend = resources.backend {
                Task { await backend.flushPending() }
            }
            setStatus("Listening · nothing is playing")
            if !showedAnyCaption { overlay.show(text: String(localized: "nothing is playing"), isFinal: false) }
        case .stalled:
            setStatus("Audio stream stopped — press Stop, then Start")
            overlay.show(text: String(localized: "audio stream stopped"), isFinal: true)
        }
    }

    /// Render the chunk as-is. Volatile results are *cumulative for the current
    /// utterance* — they grow from "Die" to the full sentence — so appending them
    /// to the previous final would print the sentence twice. The last final simply
    /// stays on screen until the next utterance's first volatile replaces it.
    @MainActor
    private func render(_ chunk: TranscriptChunk) {
        let text = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // After committing a sentence the engine often emits a lone "." as the
        // start of the next one; showing that would blank the bar to a dot.
        guard text.rangeOfCharacter(from: .alphanumerics) != nil else { return }
        recordCaptionTimings(chunk)
        if TestHooks.verboseLogging {
            NSLog("Syllivra chunk final=%@ chars=%d", chunk.isFinal ? "true" : "false", text.count)
        }
        showedAnyCaption = true

        renderCaptionText(text, chunk: chunk)
    }

    private func recordCaptionTimings(_ chunk: TranscriptChunk) {
        if let startedAt = recorder.sessionStartedAt {
            let elapsed = captionCaptureStartedAt.map { Diagnostics.elapsedSeconds(since: $0) }
                ?? Date().timeIntervalSince(startedAt)
            if !captionFirstTextLogged {
                NSLog("Syllivra caption timing: first-text %.3fs", elapsed)
                Diagnostics.recordTiming(operation: "captions.first-text",
                                         seconds: elapsed,
                                         cold: !captionWarmStart)
                captionFirstTextLogged = true
            }
            if chunk.isFinal, !captionFirstFinalLogged {
                NSLog("Syllivra caption timing: first-final %.3fs", elapsed)
                Diagnostics.recordTiming(operation: "captions.first-final",
                                         seconds: elapsed,
                                         cold: !captionWarmStart)
                captionFirstFinalLogged = true
            }
            if chunk.isFinal, chunk.end > 0, let captureStarted = captionCaptureStartedAt {
                let visibleLag = max(0, Diagnostics.elapsedSeconds(since: captureStarted) - chunk.end)
                Diagnostics.recordTiming(operation: "captions.visible-lag",
                                         seconds: visibleLag,
                                         cold: !captionWarmStart)
            }
        }
    }

    private func renderCaptionText(_ text: String, chunk: TranscriptChunk) {
        // The first words of a new sentence replace the last one on screen. The
        // translation under them belongs to the sentence that just left — but
        // clearing it here was wrong: recognition is faster than translation,
        // so with continuous speech the next sentence's first chunk always beat
        // the 0.2–1.2 s translation, which was then also discarded for having
        // the wrong ID. The row was blanked and then never filled — visible as
        // "the update removes the translation".
        //
        // So the rows are decoupled. The old translation stays, dimmed to say
        // it belongs to the previous line, until its successor replaces it —
        // and only a translation two or more sentences stale is cleared, since
        // under two newer sentences it no longer helps anyone.
        advanceToNextSentenceIfNeeded()

        // The user cleared this sentence off the screen. Keep tracking it —
        // the transcript still gets it — but do not paint it back.
        let suppressed = state == .stopping || displayLifecycle.isCleared(displayLifecycle.sentenceID)

        guard chunk.isFinal else {
            // Still being revised: show it after the part of the sentence that
            // has already settled, so the line reads forward instead of being
            // replaced by its own tail.
            sentence.reviseVolatile(text)
            if !suppressed {
                if let clearedAt = clearCaptionInstant {
                    Diagnostics.recordTiming(operation: "captions.clear-to-visible",
                                             seconds: Diagnostics.elapsedSeconds(since: clearedAt))
                    clearCaptionInstant = nil
                }
                overlay.show(text: sentence.displayText(volatile: text),
                             isFinal: false, sentenceID: displayLifecycle.sentenceID)
                kickLiveTranslation(of: sentence.displayText(volatile: text),
                                    sentenceID: displayLifecycle.sentenceID)
            }
            return
        }

        // A committed clause EXTENDS the sentence on screen; it does not replace
        // it. The engine commits a clause every few seconds so that continuous
        // speech still produces captions, but those units are not sentences —
        // "Mac abspielt" on its own is not something anyone can read, and handed
        // to a translator it comes back as "Mac plays." Assembling them here is
        // what puts a whole thought on screen and gives the translator a whole
        // thought to work with.
        sentence.appendFinal(text, chunk: chunk)
        if !suppressed {
            if let clearedAt = clearCaptionInstant {
                Diagnostics.recordTiming(operation: "captions.clear-to-visible",
                                         seconds: Diagnostics.elapsedSeconds(since: clearedAt))
                clearCaptionInstant = nil
            }
            overlay.show(text: sentence.displayText, isFinal: true,
                         sentenceID: displayLifecycle.sentenceID)
        }

        // Finished, or run on for so long that waiting costs more than an
        // awkward break. Speech that carries no punctuation at all — most of
        // what the multilingual model emits — is closed by the pause instead,
        // from commitAtSpeechGap().
        if sentence.shouldClose {
            closeSentence()
        } else if TranslationTiming.current == .live {
            // The sentence is still open; in live mode, translate what exists
            // of it so far. The close will produce the authoritative version.
            kickLiveTranslation(of: sentence.lastFinalText,
                                sentenceID: displayLifecycle.sentenceID)
        }
    }

    /// Starts the next display row after a completed sentence. Keeping this in
    /// one place is important because punctuation and the pause boundary both
    /// close rows through the same lifecycle.
    private func advanceToNextSentenceIfNeeded() {
        guard displayLifecycle.sentenceClosed, sentence.isEmpty,
              displayLifecycle.advanceIfNeeded() else { return }
        if let shown = shownTranslationID,
           displayLifecycle.sentenceID - shown >= 2 {
            shownTranslationID = nil
        } else if let shown = shownTranslationID {
            overlay.markTranslationStale(forSentenceID: shown)
        }
    }

    private func kickLiveTranslation(of text: String, sentenceID: Int) {
        translation.kickLiveTranslation(of: text, sentenceID: sentenceID)
    }

    /// Hand the assembled sentence on: language detection, translation, and the
    /// transcript all work on the whole thing rather than on a clause of it.
    @MainActor
    func closeSentence() {
        guard let (text, chunk) = sentence.close() else { return }
        // Its original stays on screen until the next sentence starts rendering.
        displayLifecycle.closeSentence()

        // A live partial queued behind the busy slot is now superseded: the
        // close translates the full sentence anyway, so re-kicking the queued
        // partial would translate the same words twice and race the result.
        translation.invalidateLiveTranslation()
        // Sentence-final is the natural throttle: volatile revisions would
        // queue faster than VoiceOver speech or a braille display can render.
        if preferences.announceCaptions {
            announce(text)
        }
        emitSentence(text, chunk: chunk,
                     sentenceID: displayLifecycle.sentenceID)
    }

    private func emitSentence(_ text: String, chunk: TranscriptChunk, sentenceID: Int) {

        // Detection runs on the ACCUMULATED transcript, never a single line:
        // one-word lines are noise ("Ja." reads as Finnish, "Okay." as English).
        if let changed = detector.add(text) {
            if TestHooks.verboseLogging {
                NSLog("Syllivra detected language: \(changed)")
            }
            detectedLanguage = changed
            setListeningStatus()
        } else if detectedLanguage == nil {
            // The text detector needs 60 characters and two agreeing readings.
            // Nemotron identifies the language from the audio itself and has an
            // answer within a couple of seconds, which is the difference between
            // warning about a wrong engine now and warning about it a paragraph
            // from now. It latches once per session, so the text detector still
            // owns any later switch.
            Task { @MainActor [weak self] in
                guard let self, self.detectedLanguage == nil,
                      let backend = self.resources.backend,
                      let audio = await backend.detectedLanguage() else { return }
                let code = audio.split(separator: "-").first.map(String.init) ?? audio
                self.detectedLanguage = code
                self.setListeningStatus()
            }
        }

        // The segment claims its index NOW, synchronously — never after an
        // await. Each line's translation takes as long as the model takes, so
        // two in-flight lines routinely finish out of order; claiming the index
        // on completion wrote sentence B before sentence A, and every SRT
        // export of that session was permanently mis-ordered.
        let idx = recorder.lines.count

        // `trLoc` is nil here on purpose. It is a record of OUTCOME, not of
        // intent, so only the site that assigns `tr` may assign it — otherwise
        // every line of a session whose translator failed to load claims a
        // translation that was never attempted. Session-level intent already
        // has a home in SessionMeta.translateTo.
        let srcCode = TranslationCoordinator.captionSourceLanguage(for: text)

        // Translate concurrently; the result is patched in by index. The target
        // is frozen here and handed to the write chain below, so a target
        // changed mid-flight cannot translate a line into one language and
        // record another.
        let (translationTask, target) = translation.translateSentence(text, source: srcCode, index: idx) { out, target in
            self.recorder.patchTranslation(out, target: target, at: idx)
            // Patch every retained row; cleared and evicted rows stay absent.
            if !self.displayLifecycle.isCleared(sentenceID) {
                let behind = self.displayLifecycle.sentenceID - sentenceID
                self.overlay.showTranslation(out, forSentenceID: sentenceID, stale: behind > 0)
                if CaptionStyle.current.showTranslation, behind <= 1 {
                    self.shownTranslationID = sentenceID
                }
            }
        }

        // A turn break when ≥2 s of audio-clock silence sits between this
        // sentence and the last — measured on the segments' own timestamps,
        // so it needs no extra state and no acoustic guesswork.
        let turn = idx > 0 && chunk.start - recorder.lines[idx - 1].t1 >= 2.0
        recorder.appendLine(Segment(i: idx, t0: chunk.start, t1: chunk.end,
                                    text: text, loc: srcCode,
                                    tr: nil, trLoc: nil,
                                    words: chunk.words.isEmpty ? nil : chunk.words,
                                    turn: turn ? true : nil))
        captionSentenceIDs[idx] = sentenceID
        refreshCaptionSpeakers()

        // Persist original speech in order, behind every line claimed before
        // it. Synchronous: the recorder freezes everything the write needs now.
        recorder.record(chunk, index: idx, locale: srcCode, turn: turn,
                        translation: translationTask, target: target)
    }

    #if SYLLIVRA_TEST_HOOKS
    func detectLanguageForTests(_ code: String?) { detectedLanguage = code; setListeningStatus() }
    func useCaptionBackendForTests(_ make: @escaping () -> TranscriptionBackend) {
        resources = CaptionSessionResources(makeBackend: make)
    }
    func setCaptionStateForTests(_ value: CaptionSessionState) { state = value }
    /// Seed a partial sentence the way a real chunk does.
    func openSentenceForTests(_ parts: [String], words: [TimedWord] = []) {
        sentence.seedForTests(parts, words: words)
    }
    func commitCaptionGapForTests(_ range: Range<Int>, backend: any TranscriptionBackend) async {
        resources.backend = backend
        await commitAtSpeechGap(range, generation: sessionGeneration)
        resources.backend = nil
    }
    /// Feed a chunk past `render`'s empty/punctuation-only filter.
    func renderCaptionForTests(_ chunk: TranscriptChunk) { renderCaptionText(chunk.text, chunk: chunk) }
    /// Wait for accepted sentence translations, then take the bubble off screen.
    func waitForCaptionTranslationsForTests() async {
        await translation.waitForSentenceTranslations()
        overlay.orderOut(nil)
    }
    func recordCaptionTimingForTests(warmStart: Bool) {
        captionWarmStart = warmStart
        captionFirstTextLogged = false
        captionFirstFinalLogged = false
        recorder.markSessionStartedForTests()
        captionCaptureStartedAt = .now
        recordCaptionTimings(TranscriptChunk(text: "Test.", isFinal: true, start: 0, end: 0.01))
    }
    #endif
}

extension CaptionPipeline: TranslationCoordinatorHost {
    var captionState: CaptionSessionState { state }
    var preparationSourceLanguage: String { detectedLanguage ?? locale.identifier(.bcp47) }
    var liveDisplay: CaptionDisplayLifecycle { displayLifecycle }
    var liveSentenceText: String { sentence.liveText }
    func translationStatus(_ text: String.LocalizationValue) { setStatus(text) }
    func translationStatus(localized text: String) { setStatus(localized: text) }
    func showLiveTranslation(_ text: String, sentenceID: Int) {
        overlay.showTranslation(text, forSentenceID: sentenceID)
        shownTranslationID = sentenceID
    }
}
