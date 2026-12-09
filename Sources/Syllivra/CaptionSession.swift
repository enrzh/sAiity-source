import Foundation
import Observation

/// What the Settings window, setup and re-translation see of the caption
/// session, and the one way they ask it to do something.
///
/// Deleting a model is only safe when nothing is holding it open. Unlinking a
/// file that CoreML or MLX has mmap'd *succeeds* — the engine keeps
/// running from the now-nameless inode and the blocks are not returned until the
/// last descriptor closes. So an app that deletes under a live session reports
/// "removed" while the disk does not move an inch. Nothing in the Settings
/// window could previously even tell whether captions were running.
///
/// `state` is the attached pipeline's own lifecycle state, read through here
/// and observed by the UI: running, stopping and "captioning" all derive from
/// it. The pipeline owns it and reports each transition so observers update.
/// Commands go to the pipeline the app delegate attached at launch; with none
/// attached (tests, a window shown before launch finished) the state is idle
/// and commands do nothing, exactly like a notification nobody observed.
@MainActor
@Observable
final class CaptionSession {
    static let shared = CaptionSession()

    /// The caption session's lifecycle: the attached pipeline's `state`.
    var state: CaptionSessionState {
        access(keyPath: \.state)
        return pipeline?.state ?? .idle
    }
    /// The Settings window gates model deletion on this: deleting weights
    /// out from under a loading engine is exactly as bad as under a
    /// running one, so `starting` counts as busy.
    var isRunning: Bool { state.occupiesResources }
    var isStopping: Bool { state == .stopping }
    /// What the Captions pane's Start/Stop button says, so its label cannot
    /// disagree with the menu bar item — both come from the same state.
    var isCaptioning: Bool { state.isActive }

    private(set) var isRemovingModels = false
    func setRemovingModels(_ on: Bool) { isRemovingModels = on }
    private(set) var translationBacklogged = false
    func setTranslationBacklogged(_ on: Bool) { translationBacklogged = on }

    /// The app's caption pipeline, attached at launch.
    @ObservationIgnored
    private(set) weak var pipeline: CaptionPipeline?

    /// Stop the session and release every loaded model. Installed by
    /// `attach(_:)`; kept as a closure so model-deletion tests can stand in
    /// for it.
    @ObservationIgnored
    var releaseModels: (@MainActor @Sendable () async -> Void)?

    private init() {}

    func attach(_ pipeline: CaptionPipeline) {
        withMutation(keyPath: \.state) { self.pipeline = pipeline }
        // Lets the Settings window stop the session and drop loaded models
        // before it deletes their files.
        releaseModels = { [weak pipeline] in await pipeline?.releaseModels() }
    }

    /// Called by a pipeline after each of its state transitions; only the
    /// attached pipeline's transitions are this session's.
    func pipelineStateChanged(_ pipeline: CaptionPipeline) {
        guard pipeline === self.pipeline else { return }
        withMutation(keyPath: \.state) {}
        if !state.occupiesResources { translationBacklogged = false }
    }

    /// True while a saved transcript is being re-translated.
    ///
    /// The rule "only one translator at a time" was written one-directionally
    /// — re-translation refused to start during a session, but a session was
    /// free to start during a re-translation, which is the same two models in
    /// memory at once by the other route. This is the other half.
    private var retranslationRuns = 0
    var isRetranslating: Bool { retranslationRuns > 0 }
    func beginRetranslation() { retranslationRuns += 1 }
    func endRetranslation() { retranslationRuns = max(0, retranslationRuns - 1) }

    var isProcessingTranscript: Bool { isRetranslating }

    var transcriptWorkMessage: String.LocalizationValue {
        "Translating a saved transcript — wait for that to finish, or cancel it"
    }

    /// Drop every loaded model so its files can actually be removed. No-op when
    /// nothing is loaded.
    func releaseEverything() async {
        await releaseModels?()
    }

    // MARK: - Commands

    /// Setup has the model and the permission; begin the first session.
    func startAfterSetup() { pipeline?.startAfterSetup() }

    /// Quiesce runtime-backed models before Settings removes an incomplete
    /// selected asset. True when there is no session to quiesce.
    func prepareForModelCleanup() async -> Bool {
        guard let pipeline else { return true }
        return await pipeline.prepareForModelCleanup()
    }

    /// The one gate every native translation call passes through, including
    /// re-translating a saved transcript, which runs with no caption session.
    /// MADLAD's Metal runtime is not safe to overlap.
    var translationInferenceGate: TranslationInferenceGate? { pipeline?.translation.inferenceGate }

    /// Start or stop captioning. The Captions pane's primary action reaches
    /// the same `toggle()` the hot key and the menu bar item use, rather than
    /// a second code path that could quietly drift from it.
    func toggle() { pipeline?.toggle() }

    /// "Include my microphone" changed; a running capture must act on it now.
    /// Switching it off must release the microphone immediately.
    func microphoneSettingChanged() {
        // The pipeline attached now, not whichever one is attached when the
        // task runs.
        guard let pipeline else { return }
        Task { @MainActor in await pipeline.applyMicSetting() }
    }

    /// The speech-gap setting changed; a running capture picks it up without
    /// waiting for the next session.
    func speechGapChanged() { pipeline?.applySpeechGapSettings() }

    /// Live or end-of-sentence translation changed; live previews are
    /// invalidated immediately.
    func translationTimingChanged() { pipeline?.translationTimingChanged() }

    /// Recording was switched on or off in Settings. Enabling it raises the
    /// one-time notice and, if a session is running, starts writing.
    func setSaveTranscript(_ on: Bool) { pipeline?.setSaveTranscript(on) }

    /// Put the caption bubble back where it starts.
    func resetBubblePosition() { pipeline?.overlay.resetPosition() }
}

/// Where the capture session is in its lifecycle.
///
/// A Bool could not express `starting`, and that gap was the bug: `start()`
/// set `running = true` and then did the real work — model load, possibly a
/// 634 MB download — in a Task nobody held. `stop()` flipped the flag and
/// tore down a backend that had not started yet, and the start Task
/// afterwards went right on to bring up the audio stream. The result was
/// system audio being captured, with the recording indicator lit, while the
/// menu said "Start captions".
enum CaptionSessionState: Equatable {
    case idle, starting, running, stopping

    /// What the menu offers, and what a caller may do next.
    var isActive: Bool { self == .starting || self == .running }
    var occupiesResources: Bool { self != .idle }
}
