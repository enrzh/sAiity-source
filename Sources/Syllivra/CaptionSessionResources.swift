import Foundation

/// Owns caption audio delivery and the pooled backend lease for one session.
@MainActor
final class CaptionSessionResources {
    let capture = SystemAudioCapture()
    let pool: ASRBackendPool
    let sink = BackendSink()
    /// Session audio for the optional diarizer. See `CaptionPipeline+Speakers`.
    let speakerSink = CaptionSpeakerSink()
    let speakerInbox = CaptionSpeakerInbox()
    var speakerTracker: CaptionSpeakerTracker?
    /// Download (when missing) and load of the diarizer; never awaited by start.
    var speakerPreparation: Task<Void, Never>?
    var backend: (any TranscriptionBackend)?
    var startTask: Task<Void, Never>?
    var gapTask: Task<Void, Never>?
    /// Line breaks at speaker turns, chained so they commit in order.
    var turnTask: Task<Void, Never>?
    /// Session seconds where the last reported pause ended.
    var lastSpeechGapEnd: Double?

    /// Called once capture has been stopped and released.
    var onCaptureStopped: (() -> Void)?

    init(makeBackend: @escaping () -> TranscriptionBackend) {
        pool = ASRBackendPool(makeBackend: makeBackend)
    }

    /// Stop new input before waiting on native work; keep the backend for its final flush.
    func stopCapture() async {
        gapTask?.cancel()
        gapTask = nil
        turnTask?.cancel()
        turnTask = nil
        await capture.stop()
        onCaptureStopped?()
    }

    /// Does not await startTask: failed startup calls this from inside that task.
    /// True when the diarizer finished normally (see `stopSpeakers`).
    @discardableResult
    func stopAudio() async -> Bool {
        await stopCapture()
        let speakersFinished = await stopSpeakers()
        // Stop delivery before returning a backend to the warm pool.
        sink.point(at: nil)
        if let backend {
            await backend.stop()
            await pool.release(backend, discard: false)
            self.backend = nil
        }
        return speakersFinished
    }

    /// Stop the diarizer after capture: every frame it owes lands in the
    /// inbox before this returns. True when it finished normally.
    @discardableResult
    func stopSpeakers() async -> Bool {
        speakerSink.detach()
        speakerPreparation?.cancel()
        await speakerPreparation?.value
        speakerPreparation = nil
        let finished = await speakerTracker?.stop() ?? false
        speakerTracker = nil
        return finished
    }
}
