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
        sentenceVoice = nil
        resources.lastSpeechGapEnd = nil
        captionSentenceIDs.removeAll()
        speakerRoster.reset()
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

    func attachCaptionSpeakers(_ engine: CaptionSpeakerTracker.Engine, generation: Int) {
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
        NSLog("Syllivra speakers: listening from \(String(format: "%.1f", tracker.offset)) s")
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
        receiveSpeakerFrames(frames)
    }

    func receiveSpeakerFrames(_ frames: [CaptionSpeakerTimeline.Frame]) {
        applySpeakerDecisions(speakerAttribution.append(frames))
        for turn in speakerAttribution.takeTurnBoundaries() { scheduleSpeakerTurnCommit(turn) }
    }

    /// A different voice took over at `seconds` of session audio: commit what
    /// the recogniser has heard up to there and end the line, as at a pause.
    func scheduleSpeakerTurnCommit(_ turn: CaptionSpeakerAttribution.TurnBoundary) {
        let generation = sessionGeneration
        let previous = resources.turnTask
        resources.turnTask = Task { @MainActor [weak self] in
            await previous?.value
            await self?.commitAtSpeakerTurn(turn, generation: generation)
        }
    }

    func commitAtSpeakerTurn(_ turn: CaptionSpeakerAttribution.TurnBoundary, generation: Int) async {
        guard !Task.isCancelled, state == .running, generation == sessionGeneration,
              let backend = resources.backend else { return }
        // The people took turns across a pause, which already ended the line;
        // breaking again would cut the new speaker's first words off alone.
        if let pause = resources.lastSpeechGapEnd, pause >= turn.previousVoiceEnd - 0.1 { return }
        let seconds = turn.at
        let rate = await backend.inputFormat?.sampleRate ?? 16_000
        // A fresh recognizer is for a turn that changes the language. In one
        // language it costs words (a German call lost 13 % of its text to
        // turns the diarizer imagined), so it is kept to turns that may, and
        // never overrides a language the user fixed.
        if !speakerRoster.turnMayChangeLanguage(at: seconds) || SpeechModel.pinnedLanguage != nil {
            await backend.drain(toAudioSample: Int(seconds * rate))
            guard !Task.isCancelled, state == .running, generation == sessionGeneration else { return }
            await backend.flushPending()
        } else {
            await backend.startNewUtterance(atAudioSample: Int(seconds * rate))
        }
        guard !Task.isCancelled, state == .running, generation == sessionGeneration else { return }
        closeSentence()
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
        if speakerAttribution.engine != .waiting {
            NSLog("Syllivra speakers: session end — \(speakerAttribution.speakerCount) voices named, frames through \(String(format: "%.1f", speakerAttribution.timeline.confirmedThrough)) s, finished=\(finished)")
        }
        applySpeakerDecisions(finished ? speakerAttribution.engineFinished() : speakerAttribution.engineOff())
        applySpeakerDecisions(speakerAttribution.engineOff())
    }

    /// A line long enough to tell its language teaches its speaker's.
    private func learnSpeakerLanguage(_ decision: CaptionSpeakerDecision) {
        guard let speaker = decision.speaker, recorder.lines.indices.contains(decision.line) else { return }
        let line = recorder.lines[decision.line]
        speakerRoster.learnLanguage(line.loc, text: line.text, speaker: speaker, slot: decision.slot)
    }

    /// The language of whoever spoke the words of [start, end], if the
    /// session knows it. Short lines ("はい", "Okay") can't tell their own
    /// language; the person saying them can. The line is looked up by its
    /// own audio window, not by who holds the turn now: the newest diarizer
    /// frames are about a second ahead of the words, so right after a change
    /// of speaker the current voice is the next person's. No frames for the
    /// window yet means unknown, never the newest voice.
    func speakerLanguage(start: Double, end: Double) -> String? {
        speakerAttribution.voice(start: start, end: end).flatMap { speakerRoster.language(forSlot: $0) }
    }

    /// The user named a speaker: the bubble, the transcript and the saved
    /// session all follow.
    func nameSpeaker(_ speaker: SpeakerID, _ name: String) {
        let clean = speakerRoster.setName(name, for: speaker)
        recorder.nameSpeaker(speaker, clean ?? "")
        overlay.speakerNames = speakerRoster.givenNames
    }

    /// Speakers named in this session so far, in order.
    var heardSpeakers: [SpeakerID] { speakerRoster.heardSpeakers }

    func applySpeakerDecisions(_ decisions: [CaptionSpeakerDecision]) {
        for decision in decisions {
            if let speaker = decision.speaker { speakerRoster.hear(speaker) }
            recorder.setSpeaker(decision)
            learnSpeakerLanguage(decision)
            guard let sentenceID = captionSentenceIDs.removeValue(forKey: decision.line) else { continue }
            overlay.showSpeaker(decision.speaker, overlapping: decision.overlapping, forSentenceID: sentenceID)
        }
    }
}
