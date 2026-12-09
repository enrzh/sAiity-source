import AppKit
import AVFoundation
import Foundation

/// From recogniser output to the bubble: chunks are filtered and timed,
/// assembled into sentences, closed at speech gaps, and each closed sentence
/// is handed to the transcript and the translator.
extension CaptionPipeline {
    /// Schedule one pause commit at a time. A capture callback can arrive
    /// again while the previous watermark is still draining; the newest gap is
    /// the only boundary worth committing.
    func scheduleSpeechGapCommit(_ range: Range<Int>) {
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
    func commitAtSpeechGap(_ range: Range<Int>, generation: Int) async {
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
    func render(_ chunk: TranscriptChunk) {
        let text = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // After committing a sentence the engine often emits a lone "." as the
        // start of the next one; showing that would blank the bar to a dot.
        guard text.rangeOfCharacter(from: .alphanumerics) != nil else { return }
        recordCaptionTimings(chunk)
        showedAnyCaption = true

        renderCaptionText(text, chunk: chunk)
    }

    func recordCaptionTimings(_ chunk: TranscriptChunk) {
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

    func renderCaptionText(_ text: String, chunk: TranscriptChunk) {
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

    func kickLiveTranslation(of text: String, sentenceID: Int) {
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
                if self.preferences.captionStyle.showTranslation, behind <= 1 {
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
}
