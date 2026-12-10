import Foundation

/// Owns caption audio delivery and the pooled backend lease for one session.
@MainActor
final class CaptionSessionResources {
    let capture = SystemAudioCapture()
    let pool: ASRBackendPool
    let sink = BackendSink()
    var backend: (any TranscriptionBackend)?
    var startTask: Task<Void, Never>?
    var gapTask: Task<Void, Never>?

    /// Called once capture has been stopped and released.
    var onCaptureStopped: (() -> Void)?

    init(makeBackend: @escaping () -> TranscriptionBackend) {
        pool = ASRBackendPool(makeBackend: makeBackend)
    }

    /// Stop new input before waiting on native work; keep the backend for its final flush.
    func stopCapture() async {
        gapTask?.cancel()
        gapTask = nil
        await capture.stop()
        onCaptureStopped?()
    }

    /// Does not await startTask: failed startup calls this from inside that task.
    func stopAudio() async {
        await stopCapture()
        // Stop delivery before returning a backend to the warm pool.
        sink.point(at: nil)
        if let backend {
            await backend.stop()
            await pool.release(backend, discard: false)
            self.backend = nil
        }
    }
}
