import Foundation

/// Speaker labels for a caption session: the optional diarizer is loaded
/// before capture starts, and its timeline is applied to recorded lines and
/// the bubble as it firms up. A missing model never stops captions.
extension CaptionPipeline {
    @MainActor func prepareCaptionSpeakers() {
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

    @MainActor func refreshCaptionSpeakers() {
        for (index, annotation) in recorder.applySpeakers(captionSpeakerTimeline) {
            if let sentenceID = captionSentenceIDs[index] {
                overlay.showSpeaker(CaptionSpeakerAnnotation.label(speaker: annotation.speaker, overlapping: annotation.overlapping),
                                    forSentenceID: sentenceID)
            }
        }
    }
}
