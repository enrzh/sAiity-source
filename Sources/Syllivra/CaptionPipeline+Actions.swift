import AppKit
import Foundation

/// What the user can do with the captions of a running session: copy, save,
/// look back, clear — from the bubble, the menu and hot keys.
extension CaptionPipeline {
    @discardableResult
    func copyCurrentLine() -> Bool {
        let line = sentence.lastFinalText.isEmpty
            ? CaptionCleanup.apply(sentence.lastVolatileText) : sentence.lastFinalText
        guard !line.isEmpty else { return false }
        Clipboard.copy(line)
        setStatus("Line copied")
        return true
    }


    /// Save the current live session directly into the transcript library. This
    /// is intentionally independent of the opt-in persistent recorder.
    func saveSubtitlesTranscript() async -> SessionRef? {
        guard !recorder.isSavingCopy else { return nil }
        overlay.showTranscriptSaveStatus(String(localized: "Saving transcript…"), inProgress: true)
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
            overlay.showTranscriptSaveStatus(String(localized: "Saved to Transcripts"), tone: .success) {
                SettingsWindowController.openTranscript(session)
            }
            return session
        case .failed(let error):
            NSLog("Syllivra transcript library save failed: \(error.localizedDescription)")
            setStatus("Could not save transcript")
            overlay.showTranscriptSaveStatus(String(localized: "Could not save transcript"), tone: .danger)
            return nil
        }
    }

    /// "What did I miss": flash the last few closed sentences in the bubble,
    /// then hand the display back to the live caption. Recognition already
    /// holds them — sessionLines is the in-memory session record whether or
    /// not saving is on — the overlay just never looked back. A new chunk
    /// arriving mid-flash simply overwrites it; live always wins.
    func showRecentCaptions() {
        guard state == .running else { return }
        let lines = recorder.lines.suffix(3)
        let recent = lines.enumerated().map { index, segment in
            // A recap leads every named turn, including its first row.
            let above = index > 0 ? lines[lines.startIndex + index - 1].speaker : nil
            return CaptionHistoryEntry(sentenceID: -1_000_000 - index,
                                       original: segment.text,
                                       translation: segment.tr,
                                       speaker: segment.speaker,
                                       overlapping: segment.overlappingSpeech == true,
                                       startsTurn: segment.speaker != nil && segment.speaker != above,
                                       speakerSettled: true)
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
        // Commit the current display state before hiding it. Volatile text is
        // cumulative, so it belongs after the settled parts and must not be
        // redisplayed by the next ASR revision.
        sentence.commitVolatile()
        if !sentence.isEmpty {
            closeSentence()
        }
        displayLifecycle.clearCurrentSentence()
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
    func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any,
                             notification: .announcementRequested,
                             userInfo: [.announcement: text,
                                        .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}
