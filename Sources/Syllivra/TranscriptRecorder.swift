import Foundation

/// The in-memory record of one caption session, and its opt-in on-disk copy.
///
/// Every line a session closes lands in `lines`, whether or not saving is on:
/// copy, "what did I miss" and Save to Transcripts all read it. When saving
/// is on, each line is also appended to `TranscriptStore` in claim order, and
/// translation and speaker results follow as append-only patches.
///
/// Recording is deliberately separate from captioning and defaults to OFF:
/// captions are ephemeral, a transcript is a durable record of a conversation
/// other people were part of.
@MainActor
final class TranscriptRecorder {
    /// Persisted preference. See `setSaveTranscript(_:)`.
    var saveTranscript: Bool { preferences.saveTranscript }
    private let preferences: Preferences

    init(preferences: Preferences = .shared) {
        self.preferences = preferences
    }
    private(set) var recordingSince: Date?
    private(set) var recordedLines = 0
    /// When the current caption session began, for Save to Transcripts.
    internal(set) var sessionStartedAt: Date?
    /// The session's lines, in spoken order.
    private(set) var lines: [Segment] = []

    /// Called with the new recording state whenever recording starts or stops,
    /// including after a write failure turned it off.
    var onRecordingChanged: (Bool) -> Void = { _ in }
    /// The menu-bar status line.
    var onStatus: (String.LocalizationValue) -> Void = { _ in }

    /// Serialises transcript-store appends into claim order. Each link awaits
    /// the previous, so the jsonl's line order matches the spoken order even
    /// when translations finish out of order.
    private var writeChain: Task<Void, Never>?
    /// Bumped by `startSession()`, so an async result from the previous
    /// session cannot patch a line of this one that happens to share an index.
    private var generation = 0
    /// Store handles of this session's recorded lines, for speaker patches.
    private var recordedSegments: [Int: TranscriptStore.RecordedSegment] = [:]
    /// Lines queued for the store whose append has not landed yet, and those
    /// of them whose speaker already settled. Both empty out as writes land.
    private var awaitingStore: Set<Int> = []
    private var settledSpeakers: Set<Int> = []
    /// Mirror of the names in the pipeline's `SpeakerRoster` (the source of
    /// truth), kept to stamp lines as they settle and to write them to the
    /// store. Only `CaptionPipeline.nameSpeaker` feeds it.
    private(set) var speakerNames: [Int: String] = [:]
    /// Any recorded line of this session: where a name is written.
    private var anyRecorded: TranscriptStore.RecordedSegment?
    private var recordingGeneration = 0
    /// Links in that chain whose append has not happened yet. The chain itself
    /// is only cleared on teardown, so it cannot answer "is anything still
    /// owed to the store?" — and that is precisely the question quitting asks
    /// before it closes the handle.
    private(set) var pendingWrites = 0
    private var savingCopy = false

    var isRecording: Bool { recordingSince != nil }

    /// A new caption session: forget the previous one's lines.
    func startSession() {
        lines.removeAll()
        recordedSegments.removeAll()
        settledSpeakers.removeAll()
        awaitingStore.removeAll()
        speakerNames.removeAll()
        anyRecorded = nil
        generation += 1
        sessionStartedAt = Date()
        writeChain = nil
    }

    func setSaveTranscript(_ on: Bool) {
        preferences.saveTranscript = on
    }

    // MARK: - Lines

    /// Claim the next index and append the line, synchronously. The caller
    /// must not await between this and `record(...)`: the index claim is what
    /// keeps the transcript in spoken order.
    func appendLine(_ segment: Segment) {
        lines.append(segment)
    }

    func patchTranslation(_ text: String, target: String, at index: Int) {
        guard index < lines.count else { return }
        lines[index].tr = text
        // Assigned beside `tr`, never before it.
        lines[index].trLoc = target
    }

    /// Settle line `index`'s speaker. Every decision comes through here,
    /// once per line; a line that already has a speaker or the overlap flag
    /// keeps it. False when nothing changed.
    @discardableResult
    func setSpeaker(_ decision: CaptionSpeakerDecision) -> Bool {
        let index = decision.line
        // Only lines still waiting for their speaker are remembered, so this
        // map stays small however long the session runs.
        let recorded = recordedSegments.removeValue(forKey: index)
        if awaitingStore.contains(index) { settledSpeakers.insert(index) }
        guard lines.indices.contains(index), lines[index].speaker == nil,
              lines[index].overlappingSpeech != true,
              decision.speaker != nil || decision.overlapping else { return false }
        lines[index].speaker = decision.speaker
        lines[index].overlappingSpeech = decision.overlapping ? true : nil
        lines[index].speakerName = decision.speaker.flatMap { speakerNames[$0.number] }
        if let recorded { recordSpeaker(decision, to: recorded) }
        return true
    }

    /// The store append for `index` finished, one way or the other. True
    /// when its speaker had already settled.
    private func storeWriteLanded(_ index: Int, generation: Int) -> Bool {
        guard self.generation == generation else { return false }
        awaitingStore.remove(index)
        return settledSpeakers.remove(index) != nil
    }

    private func recordSpeaker(_ decision: CaptionSpeakerDecision, to recorded: TranscriptStore.RecordedSegment) {
        pendingWrites += 1
        Task { @MainActor in
            defer { self.pendingWrites -= 1 }
            do { try await TranscriptStore.shared.appendSpeaker(decision, to: recorded) }
            catch { Diagnostics.recordFailure(operation: "transcript.speaker", reason: DiagnosticsRedactor.redact(error.localizedDescription)) }
        }
    }

    /// Name `speaker` for the whole session: the lines so far, the ones to
    /// come, and the saved transcript. An empty name goes back to "Speaker N".
    func nameSpeaker(_ speaker: SpeakerID, _ name: String) {
        let clean = SpeakerID.cleanName(name)
        speakerNames[speaker.number] = clean
        for index in lines.indices where lines[index].speaker == speaker {
            lines[index].speakerName = clean
        }
        guard let recorded = anyRecorded else { return }
        pendingWrites += 1
        Task { @MainActor in
            defer { self.pendingWrites -= 1 }
            do { try await TranscriptStore.shared.appendSpeakerName(clean ?? "", for: speaker, to: recorded) }
            catch { Diagnostics.recordFailure(operation: "transcript.speakerName", reason: DiagnosticsRedactor.redact(error.localizedDescription)) }
        }
    }

    // MARK: - Persistent recording

    /// Queue line `index` for the store, behind every line claimed before it.
    ///
    /// Persist original speech in order without waiting for native translation.
    /// A separate append-only patch carries the translation by session/row.
    /// Everything that decides the write is frozen here, synchronously.
    func record(_ chunk: TranscriptChunk, index: Int, locale recordingLocale: String,
                turn: Bool, translation: Task<String?, Never>?, target: String?) {
        let generation = self.generation
        pendingWrites += 1
        let recordSource = recordingSince != nil
        if recordSource { awaitingStore.insert(index) }
        let recording = Task { @MainActor [previous = writeChain] () -> TranscriptStore.RecordedSegment? in
            defer { self.pendingWrites -= 1 }
            await previous?.value
            if recordSource {
                do {
                    let recorded = try await TranscriptStore.shared.append(
                        chunk, locale: recordingLocale,
                        translation: nil, translateTo: nil,
                        turn: turn)
                    if recorded != nil { self.recordedLines += 1 }
                    // A speaker settled before the line reached the store is
                    // written now, behind the line it patches.
                    let settled = self.storeWriteLanded(index, generation: generation)
                    if let recorded, self.generation == generation {
                        if self.anyRecorded == nil {
                            self.anyRecorded = recorded
                            // Names given before the first line reached the store.
                            for (number, name) in self.speakerNames {
                                if let speaker = SpeakerID(number: number) { self.nameSpeaker(speaker, name) }
                            }
                        }
                        if !settled {
                            self.recordedSegments[index] = recorded
                        } else if self.lines.indices.contains(index) {
                            let line = self.lines[index]
                            if line.speaker != nil || line.overlappingSpeech == true {
                                self.recordSpeaker(.init(line: index, speaker: line.speaker,
                                                         overlapping: line.overlappingSpeech == true), to: recorded)
                            }
                        }
                    }
                    return recorded
                } catch {
                    _ = self.storeWriteLanded(index, generation: generation)
                    self.recordingFailed(error)
                }
            }
            return nil
        }
        writeChain = Task { _ = await recording.value }
        if let translation {
            pendingWrites += 1
            Task { @MainActor in
                defer { self.pendingWrites -= 1 }
                guard let recorded = await recording.value,
                      let out = await translation.value, let target else { return }
                do {
                    try await TranscriptStore.shared.appendTranslation(out, to: recorded, target: target)
                } catch {
                    Diagnostics.recordFailure(operation: "transcript.translation", reason: DiagnosticsRedactor.redact(error.localizedDescription))
                }
            }
        }
    }

    func beginRecording(locale: String, translateTo target: String?) async {
        recordingGeneration += 1
        let generation = recordingGeneration
        let task = Task { @MainActor [previous = writeChain] in
            await previous?.value
            do {
                try await TranscriptStore.shared.begin(locale: locale, translateTo: target)
                guard self.recordingGeneration == generation else { return }
                SessionCatalog.invalidate()
                self.recordingSince = Date()
                self.recordedLines = 0
                self.onRecordingChanged(true)
            } catch {
                NSLog("Syllivra recording failed to start: \(error.localizedDescription)")
                self.onStatus("Could not start recording")
            }
        }
        writeChain = task
        await task.value
    }

    func endRecording() async {
        recordingGeneration += 1
        let generation = recordingGeneration
        recordingSince = nil // Close admission while accepted writes drain.
        let task = Task { @MainActor [previous = writeChain] in
            await previous?.value
            try? await TranscriptStore.shared.end()
            guard self.recordingGeneration == generation else { return }
            SessionCatalog.invalidate()
            self.recordingSince = nil
            self.onRecordingChanged(false)
        }
        writeChain = task
        await task.value
    }

    private func recordingFailed(_ error: Error) {
        NSLog("Syllivra transcript write failed: \(error.localizedDescription)")
        setSaveTranscript(false)
        recordingSince = nil
        recordedLines = 0
        SessionCatalog.invalidate()
        onRecordingChanged(false)
        onStatus("Transcript recording stopped")
    }

    /// Wait for the append chain and every patch queued behind it. Stop uses
    /// this before it closes the recording: TranscriptStore is an actor, so
    /// once end() has closed the handle a still-pending append is dropped.
    func finishPendingWrites() async {
        await writeChain?.value
        // Final translations patch independently of the original append chain.
        while pendingWrites > 0 {
            await Task.yield()
        }
    }

    /// Wait for every queued transcript write to reach the store, or for the
    /// budget to run out.
    ///
    /// `async` is the whole point. Those writes are main-actor work, so a
    /// synchronous wait on the main thread cannot let them run at all; suspending
    /// here gives the main actor back exactly long enough. The bound matters
    /// too: quitting must not hang because one translation is slow.
    func drainWrites(within budget: Duration) async {
        let deadline = ContinuousClock.now + budget
        while pendingWrites > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Save to Transcripts

    enum SaveOutcome {
        case busy
        case empty
        case saved(SessionRef)
        case failed(Error)
    }

    var isSavingCopy: Bool { savingCopy }

    /// Save the current live session directly into the transcript library. This
    /// is intentionally independent of the opt-in persistent recorder.
    ///
    /// The session and library are frozen before waiting for translations.
    func saveCopy(translations: [Int: Task<String?, Never>],
                  targets: [Int: String],
                  translateTo target: String?,
                  detectedLanguage: String?) async -> SaveOutcome {
        guard !savingCopy else { return .busy }
        savingCopy = true
        defer { savingCopy = false }
        var segments = lines
        let library = TranscriptStore.sessionsDir
        let startedAt = sessionStartedAt ?? Date()
        for index in segments.indices {
            if let task = translations[segments[index].i], let text = await task.value {
                segments[index].tr = text
                segments[index].trLoc = targets[segments[index].i]
            }
        }
        guard !segments.isEmpty else { return .empty }
        let savedSegments = segments
        let locale = detectedLanguage ?? TranscriptStore.sessionLocale(of: segments)
        let work = Task.detached(priority: .userInitiated) {
            Result { try TranscriptStore.saveSession(savedSegments, locale: locale,
                                                      translateTo: target,
                                                      startedAt: startedAt, in: library) }
        }
        switch await work.value {
        case .success(let session): return .saved(session)
        case .failure(let error): return .failed(error)
        }
    }

}
