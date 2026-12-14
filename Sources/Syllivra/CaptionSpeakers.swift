import AVFoundation
import FluidAudio
import Foundation

/// A voice in one caption session, numbered in order of first appearance:
/// the first line that is attributed to anyone is Speaker 1, the first line
/// attributed to someone else is Speaker 2, and so on. Stable for the session.
struct SpeakerID: Hashable, Comparable, Sendable {
    /// 1-based.
    let number: Int

    init?(number: Int) {
        guard number >= 1 else { return nil }
        self.number = number
    }

    static func < (a: SpeakerID, b: SpeakerID) -> Bool { a.number < b.number }

    /// "Speaker 2", for the bubble and the transcript viewer.
    var label: String { String(localized: "Speaker \(number)") }
    /// The given name, or "Speaker 2".
    func label(named name: String?) -> String { Self.cleanName(name) ?? label }
    /// A name as typed: trimmed, one line, at most 40 characters; nil when
    /// nothing is left.
    static func cleanName(_ name: String?) -> String? {
        guard let name else { return nil }
        let line = name.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : String(line.prefix(40))
    }
    /// Exports are not localised: a file outlives the app's language.
    var exportLabel: String { "Speaker \(number)" }
    /// How many distinct hues a renderer cycles through; the same speaker
    /// always gets the same one.
    static let paletteSize = 8
    var paletteIndex: Int { (number - 1) % Self.paletteSize }

    /// On disk: `"voice-N"`, the form sessions saved by earlier builds use.
    var storageValue: String { "voice-\(number)" }
    /// A single `voice-N`. Anything else (legacy `speaker-0`, a multi-voice
    /// `voice-1,2`) is not a speaker this build can name.
    init?(storageValue: String) {
        guard storageValue.hasPrefix("voice-"),
              let number = Int(storageValue.dropFirst(6)),
              String(number) == storageValue.dropFirst(6) else { return nil }
        self.init(number: number)
    }
}

/// The settled speaker of one caption line.
struct CaptionSpeakerDecision: Equatable, Sendable {
    /// Index of the line in the session (`Segment.i`).
    let line: Int
    /// Nil when nobody could be named: silence, too little evidence, two
    /// voices in one line, overlap, or the diarizer was not listening.
    let speaker: SpeakerID?
    /// Two or more voices at once. Flagged, never guessed: `speaker` is nil.
    let overlapping: Bool
    /// The diarizer slot behind `speaker`, so the session can tie what a line
    /// shows (its language) to the voice. Not part of equality: `speaker`
    /// already identifies the voice, the slot only rides along.
    let slot: Int?

    init(line: Int, speaker: SpeakerID?, overlapping: Bool, slot: Int? = nil) {
        self.line = line
        self.speaker = speaker
        self.overlapping = overlapping
        self.slot = slot
    }

    static func == (a: Self, b: Self) -> Bool {
        a.line == b.line && a.speaker == b.speaker && a.overlapping == b.overlapping
    }

    static func unknown(_ line: Int) -> Self { .init(line: line, speaker: nil, overlapping: false) }
}

/// Confirmed diarizer frames. Only confirmed audio evidence is labelled: a
/// pause, a language switch or different wording is never treated as a
/// different person.
struct CaptionSpeakerTimeline: Sendable {
    struct Frame: Sendable, Equatable {
        let start: Double
        let end: Double
        /// Diarizer slots active in this frame.
        let speakers: [Int]
    }

    /// What one window of audio says about who spoke.
    enum Evidence: Equatable {
        case nobody
        case voice(Int)
        case overlap
    }

    private(set) var frames: [Frame] = []
    private(set) var confirmedThrough = 0.0
    /// Enough to settle any line still waiting; bounded for multi-hour sessions.
    static let retainedSeconds = 120.0
    /// Minimum evidence: this much speech in a window, and this much of one
    /// voice for it to be named (or of overlap for "overlapping voices").
    static let evidenceSeconds = 0.2
    /// A voice must carry this share of the window's speech to name the line.
    ///
    /// Measured end to end (CALLHOME Japanese phone calls, AMI English
    /// meetings, two German recordings; 240 s each): conversation with many
    /// back-channels (うん, そう) laid over the speaker left most Japanese
    /// lines unnamed at 0.7 / 0.15 overlap. At 0.6 / 0.35, Japanese named
    /// 79 of 120 lines right (was 65), 7 wrong (was 4); English and German
    /// unchanged (82 vs 81 right, 12 vs 11 wrong). 0.55 / 0.5 named more but
    /// doubled the wrong ones. Variables only so the benchmark can sweep them.
    nonisolated(unsafe) static var dominantShare = 0.6
    /// Two voices over this share of a window's speech make it "overlapping".
    nonisolated(unsafe) static var overlapShare = 0.35
    /// Floating-point slack on every time comparison: far below the
    /// diarizer's 100 ms frames, far above summation rounding.
    static let tolerance = 0.000001

    mutating func append(_ newFrames: [Frame]) {
        for frame in newFrames {
            guard frame.start.isFinite, frame.end.isFinite, frame.start >= 0,
                  frame.end > frame.start, frame.start >= confirmedThrough - Self.tolerance else { continue }
            frames.append(frame)
            confirmedThrough = frame.end
        }
        if let first = frames.firstIndex(where: { $0.end >= confirmedThrough - Self.retainedSeconds }), first > 0 {
            frames.removeFirst(first)
        }
    }

    /// Evidence for `start..<end` from the confirmed frames. Missing frames
    /// count as silence. Nil for a window that is not a finite, non-empty range.
    func evidence(start: Double, end: Double) -> Evidence? {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
        var durations: [Int: Double] = [:]
        var speech = 0.0
        var overlap = 0.0
        for frame in frames where frame.end > start && frame.start < end {
            let duration = max(0, min(frame.end, end) - max(frame.start, start))
            guard !frame.speakers.isEmpty else { continue }
            speech += duration
            if frame.speakers.count > 1 { overlap += duration; continue }
            durations[frame.speakers[0], default: 0] += duration
        }
        let evidence = Self.evidenceSeconds - Self.tolerance
        guard speech >= evidence else { return .nobody }
        if overlap >= max(evidence, speech * Self.overlapShare - Self.tolerance) { return .overlap }
        // ASR without word timestamps cannot place a voice boundary inside a
        // sentence: a line is named only when one voice clearly carries it.
        guard let (slot, seconds) = durations.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }),
              seconds >= evidence, seconds >= speech * Self.dominantShare - Self.tolerance else { return .nobody }
        return .voice(slot)
    }
}

/// Every stability rule for speaker labels, in one value: the pipeline feeds
/// it closed lines, diarizer frames and engine events, and relays the
/// decisions it returns.
///
/// - Each line is decided exactly once, in line order. A decision never
///   changes, so a label already shown is never recoloured or renamed.
/// - Partial text and closed lines still waiting carry no speaker; a renderer
///   shows them as continuing the turn above. A label is only ever *added*,
///   once, when the line settles.
/// - Speakers are numbered when a decided line first names them, so numbers
///   follow the order people are first labelled and none is skipped.
/// - Diarizer slots map to speakers for the whole session. After a failure
///   the slots no longer mean the same people, so labels stay off until the
///   next session.
/// - No engine (downloading, loading, missing, failed): lines settle as
///   unlabelled at once, so captions never wait for speaker evidence.
struct CaptionSpeakerAttribution: Sendable {
    enum Engine: Equatable, Sendable {
        /// Not listening yet (loading or downloading).
        case waiting
        /// Fed audio from `since` seconds of the session's audio clock.
        case running(since: Double)
        /// Stopped normally: every frame it will produce is in.
        case finished(since: Double)
        /// Failed, or switched off: no labels for the rest of the session.
        case off
    }

    private struct Line {
        let index: Int
        let start: Double
        let end: Double
    }

    private(set) var engine: Engine = .waiting
    private(set) var timeline = CaptionSpeakerTimeline()
    private var speakers: [Int: SpeakerID] = [:]
    private(set) var speakerCount = 0
    private var waiting: [Line] = []
    private var lastLine = -1

    /// Lines that may wait for frames. A diarizer this far behind is not
    /// keeping up; the oldest line settles unlabelled rather than growing.
    static let maximumWaitingLines = 32
    /// Caption times are stamped when the recogniser commits, which runs
    /// behind the audio by about one model chunk (1.12 s). The speaker window
    /// is moved back by this much so it covers the words, not what followed.
    /// Measured on synthetic two- and three-voice dialogue: 0 s labelled
    /// 9 of 13 lines, 0.6 s 12 of 14, 1.0 s 14 of 14 (all correct).
    static let recognitionLagSeconds = 1.0

    /// `recognitionLagSeconds`, adjustable for measurement.
    var lagSeconds = Self.recognitionLagSeconds

    var waitingLines: Int { waiting.count }

    /// A line closed. Lines must arrive in index order; a repeated or older
    /// index is ignored, so a line can never be decided twice.
    mutating func lineClosed(_ index: Int, start: Double, end: Double) -> [CaptionSpeakerDecision] {
        guard index > lastLine else { return [] }
        lastLine = index
        waiting.append(Line(index: index, start: start, end: end))
        return settle()
    }

    /// The diarizer started listening at `offset` seconds of session audio.
    mutating func engineStarted(at offset: Double) -> [CaptionSpeakerDecision] {
        guard engine == .waiting, offset.isFinite, offset >= 0 else { return [] }
        engine = .running(since: offset)
        return settle()
    }

    mutating func append(_ frames: [CaptionSpeakerTimeline.Frame]) -> [CaptionSpeakerDecision] {
        guard case .running = engine else { return [] }
        timeline.append(frames)
        trackTurns(frames)
        return settle()
    }

    // MARK: Turns

    /// Single-voice speech a new voice must hold before it counts as a turn.
    static let turnSeconds = 0.6
    private var turnVoice: Int?
    private var turnCandidate: (slot: Int, start: Double, seconds: Double)?
    private var turnBoundaries: [TurnBoundary] = []
    /// End of the last frame the current voice spoke alone.
    private var turnVoiceEnd = 0.0
    /// Off only for measurement.
    var breaksAtTurns = true

    /// Where a different voice took over, in session seconds, since the last
    /// call. The pipeline ends the caption line there, as it does at a pause:
    /// the recogniser commits in multi-second blocks and real conversation
    /// rarely pauses between people, so without this one line holds several
    /// voices and none of them can be named.
    struct TurnBoundary: Equatable, Sendable {
        /// Where the new voice started.
        let at: Double
        /// Where the previous voice last spoke alone. A pause after this
        /// point already ended the line.
        let previousVoiceEnd: Double
    }

    mutating func takeTurnBoundaries() -> [TurnBoundary] {
        defer { turnBoundaries.removeAll() }
        return turnBoundaries
    }

    private mutating func trackTurns(_ frames: [CaptionSpeakerTimeline.Frame]) {
        for frame in frames where frame.speakers.count == 1 {
            let slot = frame.speakers[0]
            if slot == turnVoice { turnCandidate = nil; turnVoiceEnd = frame.end; continue }
            if turnCandidate?.slot == slot { turnCandidate!.seconds += frame.end - frame.start }
            else { turnCandidate = (slot, frame.start, frame.end - frame.start) }
            guard let candidate = turnCandidate, candidate.seconds >= Self.turnSeconds - CaptionSpeakerTimeline.tolerance else { continue }
            if turnVoice != nil, breaksAtTurns {
                turnBoundaries.append(.init(at: candidate.start, previousVoiceEnd: turnVoiceEnd))
            }
            turnVoice = slot
            turnVoiceEnd = frame.end
            turnCandidate = nil
        }
    }

    /// The diarizer stopped after delivering everything (session end).
    mutating func engineFinished() -> [CaptionSpeakerDecision] {
        if case .running(let since) = engine { engine = .finished(since: since) }
        return settle()
    }

    /// The diarizer failed, is missing, or labels were switched off.
    mutating func engineOff() -> [CaptionSpeakerDecision] {
        engine = .off
        return settle()
    }

    /// The diarizer slot that clearly carries a just-committed clause, when
    /// its frames are already in. Used to end a sentence where the voice
    /// changes, so one caption line is one person: without it, speech with no
    /// punctuation and no long pause runs several people into one line that
    /// no single voice dominates, and nobody is ever named.
    func voice(start: Double, end: Double) -> Int? {
        guard case .running(let since) = engine else { return nil }
        let from = max(since, start - lagSeconds), to = end - lagSeconds
        guard to > from + CaptionSpeakerTimeline.tolerance,
              timeline.confirmedThrough + CaptionSpeakerTimeline.tolerance >= to,
              case .voice(let slot)? = timeline.evidence(start: from, end: to) else { return nil }
        return slot
    }

    private mutating func settle() -> [CaptionSpeakerDecision] {
        var out: [CaptionSpeakerDecision] = []
        while let line = waiting.first {
            guard let decision = decide(line, overflowing: waiting.count > Self.maximumWaitingLines) else { break }
            waiting.removeFirst()
            out.append(decision)
        }
        return out
    }

    private mutating func decide(_ line: Line, overflowing: Bool) -> CaptionSpeakerDecision? {
        let since: Double
        let complete: Bool
        switch engine {
        case .waiting, .off: return .unknown(line.index)
        case .running(let s): since = s; complete = false
        case .finished(let s): since = s; complete = true
        }
        let lag = lagSeconds
        let start = max(since, line.start.isFinite ? line.start - lag : -1)
        let end = line.end.isFinite ? line.end - lag : -1
        // Spoken before the diarizer was listening, or not a real range.
        guard end > start + CaptionSpeakerTimeline.tolerance else { return .unknown(line.index) }
        if !complete, timeline.confirmedThrough + CaptionSpeakerTimeline.tolerance < end {
            return overflowing ? .unknown(line.index) : nil
        }
        switch timeline.evidence(start: start, end: end) {
        case .overlap?:
            return .init(line: line.index, speaker: nil, overlapping: true)
        case .voice(let slot)?:
            return .init(line: line.index, speaker: speaker(forSlot: slot), overlapping: false, slot: slot)
        case .nobody?, nil:
            return .unknown(line.index)
        }
    }

    private mutating func speaker(forSlot slot: Int) -> SpeakerID? {
        if let known = speakers[slot] { return known }
        guard let next = SpeakerID(number: speakerCount + 1) else { return nil }
        speakers[slot] = next
        speakerCount += 1
        return next
    }
}

/// An optional caption-only CPU worker. Never delays ASR or calls into its
/// engine. Bounded backlog; overload turns labels off instead of losing
/// captions or feeding a discontinuous audio clock to the recurrent diarizer.
final class CaptionSpeakerTracker: @unchecked Sendable {
    struct Engine: @unchecked Sendable {
        let process: ([Float]) throws -> [CaptionSpeakerTimeline.Frame]
        let finish: () throws -> [CaptionSpeakerTimeline.Frame]
        let stop: () -> Void
    }

    static let assetID = "captions.speakers.lseend"
    static let directory = ModelRegistry.root.appendingPathComponent("caption-speakers", isDirectory: true)
    static var modelURL: URL {
        let repo = LSEENDVariant.dihard3.repo
        return directory.appendingPathComponent(repo.folderName)
            .appendingPathComponent(repo.subPath ?? "")
            .appendingPathComponent(LSEENDVariant.dihard3.fileName(forStep: .step100ms))
    }
    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("saiity-complete").path)
            && FileManager.default.fileExists(atPath: modelURL.appendingPathComponent("model.mil").path)
    }

    static var asset: ModelAsset {
        .init(id: assetID, family: .recognition,
              title: String(localized: "Speaker identification"),
              detail: String(localized: "Local voice labels for captions. Up to 10 speakers; overlapping voices are marked, not separated."),
              recommended: false, licence: nil, advertisedBytes: 44_700_000,
              directory: directory,
              markers: ["saiity-complete", modelURL.path.replacingOccurrences(of: directory.path + "/", with: "") + "/model.mil"],
              install: { progress in
                  progress(.init(fraction: nil, note: String(localized: "Downloading speaker identification…")))
                  let model = try await LSEENDModel.loadFromHuggingFace(cacheDirectory: directory)
                  try Task.checkCancellation()
                  _ = model.metadata
                  try Data("complete".utf8).write(to: directory.appendingPathComponent("saiity-complete"), options: .atomic)
              },
              isInUse: { Preferences.shared.speakerSeparation && isInstalled })
    }

    /// Loads the installed model. Never downloads.
    static func installedEngine() throws -> Engine {
        guard isInstalled else { throw TranslationEngineError.notAvailable(String(localized: "Download Speaker identification from Models first.")) }
        return try lseendEngine(LSEENDModel(modelURL: modelURL))
    }

    /// Probability at which a diarizer slot counts as speaking in a frame.
    static let activeProbability: Float = 0.65

    static func lseendEngine(_ model: LSEENDModel, threshold: Float = activeProbability) throws -> Engine {
        let config = DiarizerTimelineConfig(numSpeakers: model.metadata.maxSpeakers,
            frameDurationSeconds: model.metadata.frameDurationSeconds,
            maxStoredFrames: 1, storeSegments: false)
        let diarizer = try LSEENDDiarizer(model: model, timelineConfig: config)
        return engine(process: { try diarizer.process(samples: $0, sourceSampleRate: 16_000) },
                      finish: { try diarizer.finalizeSession() }, stop: { diarizer.cleanup() },
                      speakers: model.metadata.maxSpeakers,
                      frameSeconds: Double(model.metadata.frameDurationSeconds), threshold: threshold)
    }

    /// Any FluidAudio streaming diarizer, as confirmed frames.
    static func engine(process: @escaping ([Float]) throws -> DiarizerTimelineUpdate?,
                       finish: @escaping () throws -> DiarizerTimelineUpdate?,
                       stop: @escaping () -> Void,
                       speakers count: Int, frameSeconds duration: Double,
                       threshold: Float) -> Engine {
        func frames(_ update: DiarizerTimelineUpdate?) -> [CaptionSpeakerTimeline.Frame] {
            guard let update else { return [] }
            let result = update.chunkResult
            return (0..<result.finalizedFrameCount).map { frame in
                .init(start: Double(result.startFrame + frame) * duration,
                      end: Double(result.startFrame + frame + 1) * duration,
                      speakers: (0..<count).filter { result.probability(speaker: $0, frame: frame, numSpeakers: count) >= threshold })
            }
        }
        return Engine(process: { frames(try process($0)) }, finish: { frames(try finish()) }, stop: stop)
    }

    static let sampleRate = 16_000
    /// 200 ms per engine call.
    static let batchSamples = 3_200
    /// Five seconds of backlog, then labels turn off for the session.
    static let maximumPendingSamples = 16_000 * 5
    /// Below the recogniser: captions win any contest for the CPU.
    private let queue = DispatchQueue(label: "syllivra.caption-speakers", qos: .utility)
    private let lock = NSLock()
    private var engine: Engine?
    private var pending: [Float] = []
    private var pumping = false
    private var accepting = true
    private var failed = false
    /// Seconds of session audio before this tracker's first sample.
    let offset: Double
    private let onFrames: @Sendable ([CaptionSpeakerTimeline.Frame]) -> Void
    private let onFailure: @Sendable (String) -> Void

    init(engine: Engine, offset: Double = 0,
         onFrames: @escaping @Sendable ([CaptionSpeakerTimeline.Frame]) -> Void,
         onFailure: @escaping @Sendable (String) -> Void) {
        self.engine = engine
        self.offset = offset
        self.onFrames = onFrames
        self.onFailure = onFailure
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard buffer.format.sampleRate == Double(Self.sampleRate), buffer.format.channelCount == 1,
              let samples = buffer.floatChannelData?[0] else { return }
        feed(Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))))
    }

    func feed(_ samples: [Float]) {
        let schedule = lock.withLock { () -> Bool in
            guard accepting else { return false }
            if pending.count + samples.count > Self.maximumPendingSamples {
                accepting = false
                failed = true
                pending.removeAll()
            } else { pending.append(contentsOf: samples) }
            guard !pumping, pending.count >= Self.batchSamples || failed else { return false }
            pumping = true
            return true
        }
        if schedule { queue.async { self.pump() } }
    }

    var pendingSamples: Int { lock.withLock { pending.count } }

    private func pump() {
        while true {
            let (samples, overflow) = lock.withLock { () -> ([Float], Bool) in
                guard pending.count >= Self.batchSamples || failed else { pumping = false; return ([], false) }
                let next = Array(pending.prefix(Self.batchSamples))
                pending.removeFirst(next.count)
                return (next, failed)
            }
            if overflow { fail("Speaker identification could not keep up; captions continue."); return }
            guard !samples.isEmpty else { return }
            do { if let engine { publish(try engine.process(samples)) } }
            catch { fail(DiagnosticsRedactor.redact(error.localizedDescription)); return }
        }
    }

    private func publish(_ frames: [CaptionSpeakerTimeline.Frame]) {
        guard !frames.isEmpty else { return }
        let offset = self.offset
        onFrames(offset == 0 ? frames : frames.map {
            .init(start: $0.start + offset, end: $0.end + offset, speakers: $0.speakers)
        })
    }

    private func fail(_ reason: String) {
        lock.withLock { accepting = false; failed = true; pending.removeAll(); pumping = false }
        engine?.stop()
        engine = nil
        onFailure(reason)
    }

    /// Drain what was accepted, flush the engine, release it. Every frame is
    /// delivered through `onFrames` before this returns. True when the engine
    /// finished normally.
    @discardableResult func stop() async -> Bool {
        lock.withLock { accepting = false }
        return await withCheckedContinuation { continuation in
            queue.async {
                let remainder = self.lock.withLock { () -> [Float] in
                    defer { self.pending.removeAll() }
                    return self.failed ? [] : self.pending
                }
                var finished = false
                do {
                    if let engine = self.engine {
                        if !remainder.isEmpty { self.publish(try engine.process(remainder)) }
                        self.publish(try engine.finish())
                        engine.stop()
                        finished = true
                    }
                } catch { self.fail(DiagnosticsRedactor.redact(error.localizedDescription)) }
                self.engine = nil
                continuation.resume(returning: finished)
            }
        }
    }
}

/// Counts the session's audio and hands it to the tracker once there is one.
/// The count is what lets a diarizer that starts late (still loading, or
/// downloaded mid-session) put its frames on the captions' clock.
final class CaptionSpeakerSink: @unchecked Sendable {
    private let lock = NSLock()
    private var tracker: CaptionSpeakerTracker?
    private var samples = 0

    /// A new session's audio clock starts at zero.
    func reset() { lock.withLock { tracker = nil; samples = 0 } }

    /// Attach `make`'s tracker at the current point of the audio clock. The
    /// offset and the attachment are one step, so no buffer is counted on one
    /// side and fed on the other.
    func attach(_ make: (Double) -> CaptionSpeakerTracker) -> CaptionSpeakerTracker {
        lock.withLock {
            let tracker = make(Double(samples) / Double(CaptionSpeakerTracker.sampleRate))
            self.tracker = tracker
            return tracker
        }
    }

    func detach() { lock.withLock { tracker = nil } }

    var seconds: Double { lock.withLock { Double(samples) / Double(CaptionSpeakerTracker.sampleRate) } }

    func feed(_ buffer: AVAudioPCMBuffer) {
        guard buffer.format.sampleRate == Double(CaptionSpeakerTracker.sampleRate),
              buffer.format.channelCount == 1 else { return }
        let tracker = lock.withLock { () -> CaptionSpeakerTracker? in
            samples += Int(buffer.frameLength)
            return self.tracker
        }
        tracker?.feed(buffer)
    }
}
