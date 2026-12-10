import Foundation

/// Frames from the diarizer queue, waiting for the main actor. One hop is
/// scheduled per batch of arrivals, and `stop` drains it synchronously, so no
/// frame can arrive after the session settled its last line.
final class CaptionSpeakerInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [CaptionSpeakerTimeline.Frame] = []
    private var scheduled = false

    /// True when the caller should schedule a drain.
    func put(_ new: [CaptionSpeakerTimeline.Frame]) -> Bool {
        lock.withLock {
            frames += new
            defer { scheduled = true }
            return !scheduled
        }
    }

    func take() -> [CaptionSpeakerTimeline.Frame] {
        lock.withLock {
            defer { frames.removeAll(); scheduled = false }
            return frames
        }
    }
}

/// Speaker labels for a caption session. The diarizer is loaded (and, when
/// missing, downloaded) beside the session, never in front of it: captions
/// start and run without it, and labels begin once it listens. Everything
/// that decides a label lives in `CaptionSpeakerAttribution`; this only
/// relays its decisions to the transcript and the bubble.
extension CaptionPipeline {
    /// Session start, before capture: a fresh clock and a fresh attribution.
    func resetCaptionSpeakers() {
        speakerAttribution = CaptionSpeakerAttribution()
        captionSentenceIDs.removeAll()
        resources.speakerSink.reset()
        _ = resources.speakerInbox.take()
        overlay.resetSpeakers()
        if !preferences.speakerSeparation { applySpeakerDecisions(speakerAttribution.engineOff()) }
    }

    /// Bring the diarizer up beside the session. A missing model is fetched
    /// through the app's own downloader; a failure only turns labels off.
    func prepareCaptionSpeakers() {
        guard preferences.speakerSeparation, resources.speakerPreparation == nil,
              resources.speakerTracker == nil, speakerAttribution.engine == .waiting else { return }
        let generation = sessionGeneration
        resources.speakerPreparation = Task { @MainActor [weak self] in
            do {
                if !CaptionSpeakerTracker.isInstalled, let install = CaptionSpeakerTracker.asset.install {
                    try await DownloadCoordinator.shared.run(AssetID.speakers) {
                        try await install { _ in }
                    }
                }
                try Task.checkCancellation()
                let engine = try await Task.detached(priority: .utility) {
                    try CaptionSpeakerTracker.installedEngine()
                }.value
                guard let self, !Task.isCancelled, self.sessionGeneration == generation,
                      self.state.isActive else {
                    engine.stop()
                    return
                }
                self.attachCaptionSpeakers(engine, generation: generation)
            } catch is CancellationError {
            } catch let error as URLError where error.code == .cancelled {
            } catch {
                guard let self, self.sessionGeneration == generation else { return }
                self.captionSpeakersFailed(DiagnosticsRedactor.redact(error.localizedDescription))
            }
        }
    }

    private func attachCaptionSpeakers(_ engine: CaptionSpeakerTracker.Engine, generation: Int) {
        let inbox = resources.speakerInbox
        let tracker = resources.speakerSink.attach { offset in
            CaptionSpeakerTracker(engine: engine, offset: offset, onFrames: { [weak self] frames in
                guard inbox.put(frames) else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == generation else { return }
                    self.drainSpeakerInbox()
                }
            }, onFailure: { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == generation else { return }
                    self.captionSpeakersFailed(reason)
                }
            })
        }
        resources.speakerTracker = tracker
        resources.speakerPreparation = nil
        applySpeakerDecisions(speakerAttribution.engineStarted(at: tracker.offset))
    }

    private func captionSpeakersFailed(_ reason: String) {
        Diagnostics.recordFailure(operation: "captions.speakers", reason: reason)
        resources.speakerSink.detach()
        drainSpeakerInbox()
        applySpeakerDecisions(speakerAttribution.engineOff())
    }

    func drainSpeakerInbox() {
        let frames = resources.speakerInbox.take()
        guard !frames.isEmpty else { return }
        applySpeakerDecisions(speakerAttribution.append(frames))
    }

    /// A line closed: queue it for its speaker.
    func captionLineClosed(_ index: Int, start: Double, end: Double, sentenceID: Int) {
        captionSentenceIDs[index] = sentenceID
        applySpeakerDecisions(speakerAttribution.lineClosed(index, start: start, end: end))
    }

    /// Session end, after audio stopped: the final frames are in, so every
    /// line still waiting settles now.
    func finishCaptionSpeakers(finished: Bool) {
        drainSpeakerInbox()
        applySpeakerDecisions(finished ? speakerAttribution.engineFinished() : speakerAttribution.engineOff())
        applySpeakerDecisions(speakerAttribution.engineOff())
    }

    func applySpeakerDecisions(_ decisions: [CaptionSpeakerDecision]) {
        for decision in decisions {
            recorder.setSpeaker(decision)
            guard let sentenceID = captionSentenceIDs.removeValue(forKey: decision.line) else { continue }
            overlay.showSpeaker(decision.speaker, overlapping: decision.overlapping, forSentenceID: sentenceID)
        }
    }
}
