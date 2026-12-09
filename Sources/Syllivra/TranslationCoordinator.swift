import Foundation

/// What the translation coordinator needs to know about the caption session
/// it serves, and the two things it hands back to it.
@MainActor
protocol TranslationCoordinatorHost: AnyObject {
    var captionState: CaptionSessionState { get }
    /// The source language a translator is prepared against when the caller
    /// names none: the detected language, else the recogniser's locale.
    var preparationSourceLanguage: String { get }
    /// The sentence on screen, which live translation must still match.
    var liveDisplay: CaptionDisplayLifecycle { get }
    /// The open sentence including its volatile tail.
    var liveSentenceText: String { get }
    func translationStatus(_ text: String.LocalizationValue)
    func translationStatus(localized text: String)
    func showLiveTranslation(_ text: String, sentenceID: Int)
}

/// Owns the caption translator for the app's lifetime: which engine and target,
/// loading and swapping it, shedding it under memory pressure or when idle,
/// writing it off after repeated failures, and translating caption sentences
/// — closed ones for the transcript and the open one live.
@MainActor
final class TranslationCoordinator {
    weak var host: (any TranslationCoordinatorHost)?

    private let runtime = TranslationRuntime()
    /// The one gate every native translation call passes through, including
    /// re-translating a saved transcript, which runs with no caption session.
    /// MADLAD's Metal runtime is not safe to overlap.
    var inferenceGate: TranslationInferenceGate { runtime.gate }

    /// BCP-47, nil = off. Persisted — it was previously an in-memory var, so the
    /// chosen target silently reset to "off" on every launch, which is one of the
    /// two reasons translation appeared not to work at all.
    var translateTo: String? {
        didSet { preferences.translateTo = translateTo }
    }
    let preferences: Preferences

    init(preferences: Preferences = .shared) {
        self.preferences = preferences
        translateTo = preferences.translateTo
    }

    /// True while translation is off *because of* memory pressure, so the
    /// recovery in `.normal` only undoes what pressure did — it must not switch
    /// translation on for someone who never asked for it.
    private var translationSuspendedByMemory = false
    private var previewMemoryPressure = false

    /// Bumped by `startSession()`, so a result from the previous caption
    /// session cannot patch this one.
    private var sessionGeneration = 0

    private struct CaptionTranslationKey: Hashable {
        let text: String
        let source: String
        let target: String
        let engine: TranslationEngine
    }

    /// Stable caption translations are safe to reuse within one session. The
    /// key excludes the segment index deliberately: repeated ASR boundaries
    /// should not invoke the same native model twice.
    private var captionTranslationCache = BoundedCache<CaptionTranslationKey, String>(capacity: 64)
    private(set) var sentenceTasks: [Int: Task<String?, Never>] = [:]
    private(set) var sentenceTargets: [Int: String] = [:]

    /// How many caption lines may be waiting on the translator at once.
    ///
    /// MADLAD serialises translation behind a lock and takes a second or two per
    /// sentence. When speech outruns it there is nothing to stop the queue
    /// growing for the length of the session: each waiting line pins its chunk
    /// — including per-word timings — and occupies a thread in the cooperative
    /// pool while it blocks on that lock. Past this many, lines go through
    /// untranslated instead of joining a queue that is not going to drain. A
    /// translation that lands a minute after the words were spoken is worth
    /// nothing on screen anyway.
    private static let maxPendingTranslations = 4
    private var pendingTranslations = 0

    /// Live-mode translation of the still-open sentence: single-flight with
    /// latest-wins, because neither translator can be cancelled mid-decode —
    /// queueing every clause would fall permanently behind, and what matters is
    /// only ever the newest text.
    private var liveTranslationBusy: Bool { liveTranslation.isBusy }
    private lazy var liveTranslation = CaptionLiveTranslation(
        resourceLimited: { [weak self] in
            CaptionLiveTranslation.systemResourceLimited || self?.previewMemoryPressure == true
        },
        isCurrent: { [weak self] request in self?.isCurrentLiveTranslation(request) == true },
        translate: { [weak self] request in
            guard let self, self.isCurrentLiveTranslation(request),
                  let engine = self.runtime.active else { return nil }
            self.runtime.beginUse()
            defer { self.runtime.endUse() }
            switch await self.runCaptionTranslation(request.text, fallbackSource: request.source,
                                                   target: request.target, engine: engine) {
            case .translated(let value): return value
            case .empty, .cancelled: return nil
            case .failed:
                if self.runtime.generation == request.translatorGeneration {
                    self.retireFailedTranslator(request.engine, reason: "live inference failed")
                }
                return nil
            }
        },
        display: { [weak self] text, request in
            self?.host?.showLiveTranslation(text, sentenceID: request.sentenceID)
        })

    private var captionState: CaptionSessionState { host?.captionState ?? .idle }

    // MARK: - Session

    /// A new caption session. A translator written off in an earlier session
    /// gets a fresh chance; nothing from the previous session's lines carries.
    func startSession() {
        runtime.quarantined.removeAll()
        runtime.failureBudget = TranslationFailureBudget()
        runtime.idleEviction.cancel()
        sentenceTasks.values.forEach { $0.cancel() }
        sentenceTasks.removeAll()
        sentenceTargets.removeAll()
        captionTranslationCache.removeAll(keepingCapacity: true)
        pendingTranslations = 0
        liveTranslation.invalidate()
        sessionGeneration += 1
    }

    /// No translator work in flight that model removal would pull out from
    /// under it.
    var isQuiescent: Bool { runtime.swap == nil && runtime.users == 0 }

    func cancelSwap() { runtime.swap?.cancel() }

    /// A translator swap is fired and forgotten from the target change, so it
    /// can be mid-load right now and would otherwise finish onto a session
    /// that no longer exists.
    func finishSwap() async {
        await runtime.swap?.value
        runtime.swap = nil
    }

    /// Stop waits for every accepted sentence translation, so the transcript
    /// patch for the last line lands before the recording closes.
    func waitForSentenceTranslations() async {
        let translations = Array(sentenceTasks.values)
        for translation in translations { _ = await translation.value }
    }

    func invalidateLiveTranslation() { liveTranslation.invalidate() }
    func stopLiveTranslation() async { await liveTranslation.stop() }

    // MARK: - Translator lifecycle

    /// Serialises translator replacement, and lets a superseded swap bow out.
    ///
    /// Replacing the translator means releasing gigabytes and loading gigabytes.
    /// Every change — menu-bar target, Settings target, translation engine —
    /// used to fire that off immediately and unserialised, so
    /// clicking through a few languages while one load was in flight started a
    /// fresh multi-gigabyte load per click, each holding its own copy alive.

    /// Release the current translator, then build and prepare its replacement.
    ///
    /// Order matters: the outgoing model is released *before* the incoming one
    /// is constructed, so the peak is one model rather than two.
    func swapTranslator() {
        guard !CaptionSession.shared.isRemovingModels else { return }
        liveTranslation.invalidate()
        sentenceTasks.values.forEach { $0.cancel() }
        sentenceTasks.removeAll()
        sentenceTargets.removeAll()
        runtime.idleEviction.cancel()
        runtime.generation += 1
        let generation = runtime.generation
        runtime.swap = Task { @MainActor [weak self, previous = runtime.swap] in
            defer {
                if let self, self.runtime.generation == generation {
                    self.runtime.swap = nil
                    if let host = self.host {
                        self.kickLiveTranslation(of: host.liveSentenceText,
                                                 sentenceID: host.liveDisplay.sentenceID)
                    }
                }
            }
            await previous?.value
            guard let self else { return }
            await self.runtime.waitUntilIdle()
            let outgoing = self.runtime.take()
            await self.runtime.stop(outgoing)
            // A newer choice landed while we were releasing. Let that one do the
            // loading rather than paying for a model already superseded.
            guard generation == self.runtime.generation else { return }
            var attempted: Set<TranslationEngine> = []
            let swapTarget = translationTarget(requestedTarget: nil)
            while generation == self.runtime.generation,
                  let selected = self.selectedTranslationEngine(target: swapTarget),
                  !attempted.contains(selected) {
                attempted.insert(selected)
                self.runtime.engine = selected
                self.runtime.active = selected.makeTranslator()
                _ = await self.prepareTranslatorIfNeeded()
                if self.runtime.ready || self.runtime.active != nil { return }
            }
        }
    }

    /// Hand back everything the translator holds, without disturbing the
    /// session. Used when the system is short of memory.
    func unloadTranslator(reason: String) async {
        runtime.idleEviction.cancel()
        await runtime.waitUntilIdle()
        let outgoing = runtime.take()
        await runtime.stop(outgoing)
        MemoryPolicy.releaseCaches()
        NSLog("Syllivra memory: released translator (\(reason)) — \(MemoryPolicy.describeFootprint())")
    }

    /// The system is short of memory. Give some back before it starts killing
    /// processes — quite possibly this one, mid-session.
    func handleMemoryPressure(_ level: MemoryPolicy.Pressure) {
        previewMemoryPressure = level != .normal
        // Cached transcript text is the cheapest thing in the process to give
        // back — it is re-readable from disk, unlike a loaded model. It costs
        // a slower next search and nothing else, so it goes first and on any
        // pressure at all.
        if level != .normal { SegmentCache.shared.invalidate() }
        switch level {
        case .normal:
            // Pressure passed. Put translation back, if pressure is what took
            // it away — a spike that lasts seconds should not disable a feature
            // for the rest of the session, which is exactly what the first
            // version of this did. Measured on a busy Mac: one critical event
            // during a build, and translation was off until the app restarted.
            guard translationSuspendedByMemory else { return }
            translationSuspendedByMemory = false
            guard captionState.isActive, translateTo != nil else { return }
            NSLog("Syllivra memory: pressure normal — restoring translation")
            Task { @MainActor in
                await prepareTranslatorIfNeeded()
            }
        case .warning:
            // Pooled buffers only. Nothing the user can perceive.
            MemoryPolicy.releaseCaches()
        case .critical:
            // Captions are the point of the app; translation is the expensive
            // extra. Shedding it keeps the session alive instead of losing it,
            // and it is said out loud rather than left to look like translation
            // quietly breaking.
            // `runtime.active` is non-nil even when no weights are loaded, so
            // readiness is the only honest test of whether there is anything
            // here worth shedding.
            runtime.idleEviction.cancel()
            guard runtime.ready else {
                MemoryPolicy.releaseCaches()
                return
            }
            translationSuspendedByMemory = true
            Task { @MainActor in
                await unloadTranslator(reason: "system memory pressure")
                if captionState.isActive {
                    host?.translationStatus("Translation paused — the Mac is short of memory. It comes back on its own.")
                }
            }
        }
    }

    /// A requested target wins; otherwise caption preparation falls back to the
    /// captions preference.
    static func translationTargetForPreparation(captionsTarget: String?,
                                                requestedTarget: String?) -> String? {
        requestedTarget ?? captionsTarget
    }

    /// The engine to run, or nil once it has been quarantined this session.
    private func selectedTranslationEngine(target: String? = nil) -> TranslationEngine? {
        // Captions historically use the recommended engine when a target
        // is enabled before the user has persisted a picker choice. Keep
        // that default while still letting the runtime quarantine remove
        // a broken engine for this session.
        let preferred = TranslationEngine.visibleSelection(TranslationEngine.selected)
            ?? .recommended
        return runtime.quarantined.contains(preferred) ? nil : preferred
    }

    private func translationTarget(requestedTarget: String?) -> String? {
        Self.translationTargetForPreparation(captionsTarget: translateTo,
                                             requestedTarget: requestedTarget)
    }

    /// Load (and if necessary download) the selected translator. This was the
    /// missing link: the translator object was constructed but `prepare()` was
    /// never called, so MADLAD never downloaded its weights and
    /// `translate()` quietly returned nil forever.
    @discardableResult
    func prepareTranslatorIfNeeded(requestedTarget: String? = nil,
                                   allowWithoutCaptions: Bool = false,
                                   sourceLanguage: String? = nil) async -> Bool {
        guard !CaptionSession.shared.isRemovingModels else { return false }
        runtime.idleEviction.cancel()
        guard let target = translationTarget(requestedTarget: requestedTarget) else {
            return false
        }
        guard let selectedEngine = selectedTranslationEngine(target: target) else {
            // The one translator failed earlier; the next Start tries again.
            host?.translationStatus("Translation stopped after an error. Captions continue.")
            return false
        }
        guard runtime.active == nil || runtime.engine == selectedEngine else {
            // A different scoped choice is still in use. Let the caller replace
            // it through the serialized swap path instead of releasing native
            // state during inference.
            return false
        }
        // Preparation also crosses into MLX native state. Hold the same
        // lifetime lease as inference so a target/engine swap cannot release
        // the object while its async load is suspended.
        runtime.beginUse()
        defer { runtime.endUse() }
        let generation = runtime.generation
        if runtime.active == nil {
            runtime.active = selectedEngine.makeTranslator()
            runtime.engine = selectedEngine
        }
        guard let engine = runtime.active else { return false }
        if runtime.retargetPreparedModel(to: target) {
            return true
        }
        // Loading is deferred until a session is actually running, deliberately.
        // Choosing a target used to load the model there and then — 1.9 GB for
        // MADLAD — and hold it for as long as the
        // app was open, with captions stopped and nothing to translate. That was
        // the largest block of memory this app held for no reason at all.
        // start() calls this again once the session is up.
        guard allowWithoutCaptions || captionState.isActive else {
            host?.translationStatus("Translation: \(AppLanguage(code: target).displayName) — loads on start")
            return false
        }
        let coldPrepare = !runtime.ready
        let prepareStarted = ContinuousClock.now
        let src = sourceLanguage ?? host?.preparationSourceLanguage ?? "en-US"
        NSLog("Syllivra translator: selected=\(selectedEngine.rawValue) object=\(engine.name) src=\(src) dst=\(target)")
        // Frozen BEFORE the await, like `target` above and for the same
        // reason: the user can switch translator while
        // prepare() runs, and reading `.effective` again at the end would
        // pin this load's outcome on whichever asset happens to be selected
        // then. A health record against a model that never ran is worse than
        // none: it offers "Re-download" for a file that is perfectly fine.
        let assetID = selectedEngine.activeAssetID
        do {
            try await runtime.gate.run {
                try await engine.prepare(from: src, to: target) { msg in
                    NSLog("Syllivra translator progress: \(msg)")
                    Task { @MainActor in self.host?.translationStatus(localized: msg) }
                }
            }
            // A settings change can replace the model while prepare() is
            // suspended. Never mark that stale instance ready or let a caller
            // translate through it after the replacement has started.
            guard generation == runtime.generation,
                  runtime.engine == selectedEngine,
                  runtime.active != nil else { return false }
            runtime.ready = true
            runtime.preparedTarget = target
            Diagnostics.recordTiming(operation: "translator.prepare",
                                     seconds: Diagnostics.elapsedSeconds(since: prepareStarted),
                                     cold: coldPrepare)
            if let assetID { LoadHealth.clear(assetID) }
            host?.translationStatus("Translation on")
            return true
        } catch {
            runtime.ready = false
            // A native loader can leave a partially constructed model object
            // behind before throwing. Drop it before the next attempt; keeping
            // that object alive is both wasted memory and unsafe for MLX.
            let failed = runtime.take()
            await runtime.stop(failed)
            runtime.quarantined.insert(selectedEngine)
            // Bytes on disk that refuse to load are damage worth remembering —
            // the Models page turns this into a "Re-download" the user can
            // actually connect to the error, instead of the same status-line
            // failure on every future session.
            switch error {
            case is CancellationError: break
            case let e as URLError where e.code == .cancelled: break
            default:
                if let assetID, LoadHealth.shouldRecordLoadFailure(error) {
                    LoadHealth.recordFailureIfInstalled(assetID,
                                                        reason: DiagnosticsRedactor.redact(error.localizedDescription))
                }
            }
            host?.translationStatus("Translation stopped after an error. Captions continue.")
            NSLog("Syllivra translator prepare failed: \(error.localizedDescription)")
            return false
        }
    }

    /// What one caption translation attempt produced.
    ///
    /// The distinction matters: an empty result is ordinary model behaviour
    /// and must not cost the user their translator, while a thrown error means
    /// something is actually wrong.
    private enum CaptionTranslationOutcome {
        case translated(String)
        /// The model ran and declined to produce anything for this line.
        case empty
        /// The call itself failed — a native error, not a quiet answer.
        case failed
        case cancelled
    }

    /// One caption translation, with its timing recorded and the three outcomes
    /// kept apart.
    ///
    /// The previous shape was `try? await … , !out.isEmpty`, which flattened
    /// "threw" and "returned nothing" into one branch and retired the engine for
    /// both. That is the harshest possible response to a routine result:
    /// there is nothing to switch to once MADLAD is quarantined, and MADLAD is
    /// the only selectable engine — so a caption
    /// like "Hello." that the model declines to translate ends translation for
    /// the whole app lifetime, while the status line still claims it is running.
    private func runCaptionTranslation(_ text: String,
                                       fallbackSource: String,
                                       target: String,
                                       engine: any Translating) async -> CaptionTranslationOutcome {
        let started = ContinuousClock.now
        defer {
            Diagnostics.recordTiming(operation: "captions.translation",
                                     seconds: Diagnostics.elapsedSeconds(since: started),
                                     cold: false)
        }
        do {
            let out = try await runtime.gate.run {
                try await Self.translateCaptionText(text,
                                                     fallbackSource: fallbackSource,
                                                     target: target,
                                                     engine: engine)
            }
            // A nil from here is "nothing to translate" (no language spans) or
            // the model declining this line — both routine. Only a throw from
            // the native call counts against the failure budget.
            guard let out, !out.isEmpty else { return .empty }
            // A single success clears the budget: the failure budget is about
            // sustained failure, not a running total across the session.
            runtime.failureBudget.recordSuccess()
            return .translated(out)
        } catch is CancellationError {
            return .cancelled
        } catch {
            NSLog("Syllivra caption translation failed: %@",
                  DiagnosticsRedactor.redact(error.localizedDescription))
            return .failed
        }
    }

    /// Consecutive failed inferences before a translator is written off.
    ///
    /// The original intent — stop hammering an engine that is not working — is
    /// worth keeping, but a single bad inference must not be enough. See
    /// `TranslationFailureBudget` for why retiring MADLAD is terminal.

    /// Retire a translator after repeated native inference failures. The
    /// current caller still holds its use lease, so teardown waits for that
    /// lease rather than releasing MLX state from inside inference.
    private func retireFailedTranslator(_ engine: TranslationEngine,
                                         reason: String) {
        guard runtime.failureBudget.recordFailure() else {
            NSLog("Syllivra translator %@ failed (%d/%d): %@",
                  engine.rawValue, runtime.failureBudget.streak,
                  runtime.failureBudget.threshold, reason)
            return
        }
        runtime.quarantined.insert(engine)
        guard runtime.engine == engine else { return }
        let outgoing = runtime.take()
        NSLog("Syllivra translator retired: engine=%@ reason=%@", engine.rawValue, reason)
        host?.translationStatus("Translation stopped after an error. Captions continue.")
        Task { @MainActor [weak self, outgoing] in
            guard let self else { return }
            await self.runtime.waitUntilIdle()
            await self.runtime.stop(outgoing)
        }
    }

    /// Keep a prepared translator warm across a short pause, but do not let an
    /// idle menu-bar app retain gigabytes indefinitely. The eligibility check is
    /// repeated by `IdleEviction` at the deadline, so a late phase transition
    /// cannot unload a translator that became useful again.
    func scheduleTranslatorEvictionIfIdle() {
        guard runtime.ready,
              captionState == .idle,
              runtime.swap == nil,
              !liveTranslationBusy,
              pendingTranslations == 0,
              runtime.users == 0 else { return }
        // The translator holds about 2 GB. A restart within half a minute stays
        // warm; after that the memory matters more than the reload.
        runtime.idleEviction.schedule(
            after: .seconds(30),
            shouldEvict: { [weak self] in
                guard let self else { return false }
                return self.runtime.ready
                    && self.captionState == .idle
                    && self.runtime.swap == nil
                    && !self.liveTranslationBusy
                    && self.pendingTranslations == 0
                    && self.runtime.users == 0
            },
            evict: { [weak self] in
                guard let self else { return }
                await self.unloadTranslator(reason: "idle grace period")
            })
    }

    // MARK: - Caption translation

    /// Live-mode translation of the still-open sentence: display only, never
    /// the transcript. Single-flight with latest-wins — neither translator can
    /// be cancelled mid-decode, so queueing every clause would fall permanently
    /// behind, and only the newest text is ever worth translating. A request
    /// arriving while one runs replaces whatever was waiting, and the newest
    /// waiter runs when the current one finishes.
    func kickLiveTranslation(of text: String, sentenceID: Int) {
        guard let display = host?.liveDisplay else { return }
        // `!sentenceClosed`: once the sentence closes, the authoritative
        // translation from emitSentence owns the row. The display ID does not
        // bump until the NEXT sentence renders, so the ID check alone
        // leaves a window where a stale partial still passes.
        guard TranslationTiming.current == .live, captionState == .running,
              text.contains(where: { $0.isLetter || $0.isNumber }),
              sentenceID == display.sentenceID,
              !display.sentenceClosed,
              !display.isCleared(sentenceID),
              translateTo != nil, runtime.ready, runtime.swap == nil,
              pendingTranslations == 0,
              preferences.captionStyle.showTranslation, !preferences.captionStyle.hidden else { return }
        // The close path skips lines already in the target language; making
        // the same call about the same text here keeps live mode from filling
        // the row with a model's paraphrase of a line the close path then
        // deliberately refuses to translate — which would stand for two
        // sentences with nothing to correct it.
        if alreadyInTargetLanguage(text) { return }
        let source = Self.captionSourceLanguage(for: text)
        guard let target = translateTo, let engine = runtime.engine else { return }
        let request = CaptionLiveTranslation.Request(text: text,
                                             sentenceID: sentenceID,
                                             sessionGeneration: sessionGeneration,
                                             translatorGeneration: runtime.generation,
                                             source: source,
                                             target: target,
                                             engine: engine)
        liveTranslation.submit(request)
    }

    private func isCurrentLiveTranslation(_ request: CaptionLiveTranslation.Request) -> Bool {
        guard let display = host?.liveDisplay else { return false }
        return TranslationTiming.current == .live && captionState == .running
            && request.sessionGeneration == sessionGeneration
            && request.translatorGeneration == runtime.generation
            && request.engine == runtime.engine && request.target == translateTo
            && runtime.swap == nil && pendingTranslations == 0
            && request.sentenceID == display.sentenceID
            && !display.sentenceClosed && !display.isCleared(request.sentenceID)
            && preferences.captionStyle.showTranslation && !preferences.captionStyle.hidden
    }

    /// True when the line already reads as the target language. Shared by the
    /// close path and live mode so both make the same call about the same
    /// text. Under 12 characters detection is noise ("Ja." reads as Finnish),
    /// so short lines never skip.
    private func alreadyInTargetLanguage(_ text: String) -> Bool {
        guard text.count >= 12, let target = translateTo else { return false }
        return TranslationProcedure.isAlreadyInTarget(text, target: target)
    }

    static func captionSourceLanguage(for text: String) -> String {
        LanguageDetector.sourceLanguage(in: text) ?? "auto"
    }

    /// Translate a mixed-language caption span by span. A dominant language is
    /// still useful for short, single-language lines, but it must never be
    /// passed as the source for an obviously mixed sentence.
    ///
    /// Nonisolated: span analysis costs ~20 ms a sentence and must not run on
    /// the main thread, which is drawing the captions.
    nonisolated private static func translateCaptionText(_ text: String,
                                                         fallbackSource: String,
                                                         target: String,
                                                         engine: any Translating) async throws -> String? {
        let spans = CaptionLanguageSpanDetector.analyze(
            text,
            fallbackLanguage: fallbackSource)
        guard !spans.isEmpty else { return nil }
        guard CaptionLanguageSpanDetector.isMixed(spans) else {
            return try await TranslationProcedure.translate([.init(text: text, source: spans.first?.language ?? "auto")],
                to: target, engine: engine)
        }

        return try await TranslationProcedure.translate(spans.map {
            .init(text: $0.text, source: $0.language ?? "auto")
        }, to: target, engine: engine)
    }

    /// Start translating closed sentence `idx`, if translation is on, the line
    /// is not already in the target language, the translator is ready and the
    /// queue has room. Synchronous: target, engine and both generations are
    /// frozen here, before any await.
    ///
    /// `deliver` runs on success, still inside the session that asked, with
    /// the translation and its target.
    func translateSentence(_ text: String, source srcCode: String, index idx: Int,
                           deliver: @escaping @MainActor (String, String) -> Void)
        -> (task: Task<String?, Never>?, target: String?) {
        // Skip TRANSLATION when the line is already in the target language —
        // cheaper than asking any engine, and it removes a model's temptation
        // to paraphrase. Only the translation: this used to `return`, which
        // silently dropped the line from the transcript as well, so a session
        // in the target language recorded nothing at all.
        var wantsTranslation = translateTo != nil
        if wantsTranslation, alreadyInTargetLanguage(text) {
            wantsTranslation = false
        }
        let generation = sessionGeneration

        // Frozen here, not re-read after the awaits below. The translate task
        // and the write chain both used to read the mutable `translateTo`, so a
        // target changed from the menu bar mid-flight could translate a line
        // into one language and record another.
        let target = translateTo
        let translationEngine = runtime.engine ?? TranslationEngine.effective
        let translationGeneration = runtime.generation

        // Backpressure: see maxPendingTranslations. `runtime.ready` is in the
        // test as well, so a line is not queued against a translator that has
        // not loaded — it kept a slot and produced nothing.
        let translating = wantsTranslation && runtime.ready
            && pendingTranslations < Self.maxPendingTranslations
        if translating {
            pendingTranslations += 1
        } else if wantsTranslation {
            if runtime.ready {
                CaptionSession.shared.setTranslationBacklogged(true)
            }
            NSLog("Syllivra translate: skipped, ready=\(runtime.ready), \(pendingTranslations) queued")
        }
        guard translating else { return (nil, target) }

        let translationKey = CaptionTranslationKey(text: text,
                                                   source: srcCode,
                                                   target: target ?? "",
                                                   engine: translationEngine)
        let cachedTranslation = captionTranslationCache[translationKey]

        // Translate concurrently; the result is patched in by index.
        let translation: Task<String?, Never> = Task { @MainActor in
            defer {
                // A task from the previous session can finish after the next
                // session has reset the counter and reused this index. Do not
                // decrement the new session or remove its cancellation entry.
                if self.sessionGeneration == generation {
                    self.pendingTranslations -= 1
                    if self.pendingTranslations == 0 {
                        CaptionSession.shared.setTranslationBacklogged(false)
                    }
                    self.sentenceTasks[idx] = nil
                    self.sentenceTargets[idx] = nil
                }
                self.scheduleTranslatorEvictionIfIdle()
            }
            guard self.sessionGeneration == generation,
                  self.runtime.generation == translationGeneration,
                  let target else { return nil }

            let out: String
            if let cachedTranslation {
                // Cache hits still go through the same generation and overlay
                // patch path as fresh inference. Returning early here used to
                // save the translation on disk while leaving the live row stale.
                out = cachedTranslation
            } else {
                self.runtime.beginUse()
                defer { self.runtime.endUse() }
                guard let engine = self.runtime.active else { return nil }
                let engineKind = self.runtime.engine
                switch await self.runCaptionTranslation(text, fallbackSource: srcCode,
                                                        target: target, engine: engine) {
                case .translated(let translated):
                    out = translated
                case .empty, .cancelled:
                    // Nothing translated, but nothing is broken. The original
                    // caption stands and the translator stays loaded.
                    return nil
                case .failed:
                    if let engineKind {
                        self.retireFailedTranslator(engineKind,
                                                    reason: "caption inference failed")
                    }
                    return nil
                }
            }

            guard self.sessionGeneration == generation,
                  self.runtime.generation == translationGeneration else { return nil }
            if cachedTranslation == nil {
                self.captionTranslationCache[translationKey] = out
            }
            if TestHooks.verboseLogging, cachedTranslation == nil {
                NSLog("Syllivra translated engine=%@ chars=%d target=%@",
                      self.runtime.engine?.rawValue ?? "unknown", out.count, target)
            }
            deliver(out, target)
            return out
        }
        sentenceTasks[idx] = translation
        sentenceTargets[idx] = target
        return (translation, target)
    }

    #if SYLLIVRA_TEST_HOOKS
    var quarantineForTests: Set<TranslationEngine> {
        get { runtime.quarantined }
        set { runtime.quarantined = newValue }
    }
    var readyForTests: Bool { runtime.ready }
    var evictionScheduledForTests: Bool { runtime.idleEviction.isScheduledForTests }

    func prepareForTests(_ translator: any Translating, target: String) async -> Bool {
        runtime.active = translator
        runtime.engine = .madlad
        return await prepareTranslatorIfNeeded(requestedTarget: target, allowWithoutCaptions: true,
                                               sourceLanguage: "en")
    }

    func configureForTests(_ translator: any Translating, target: String) {
        runtime.active = translator
        runtime.engine = .madlad
        runtime.ready = true
        translateTo = target
    }

    func armEvictionForTests(after delay: Duration) {
        runtime.ready = true
        runtime.idleEviction.schedule(
            after: delay,
            shouldEvict: { [weak self] in self?.runtime.ready ?? false },
            evict: { [weak self] in
                await self?.unloadTranslator(reason: "test idle grace period")
            })
    }
    #endif
}
