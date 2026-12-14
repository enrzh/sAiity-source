import AVFoundation
import FluidAudio
import Foundation

/// The narrow surface Syllivra needs from a FluidAudio cache-aware streaming
/// recogniser. Everything above this — buffering, committing, teardown order —
/// is shared, because getting any of it wrong is a crash or a corrupt
/// transcript rather than a cosmetic bug.
protocol FluidStreamingEngine: AnyObject, Sendable {
    var sampleRate: Double { get }
    func load(progress: @escaping @Sendable (String) -> Void) async throws
    func reset() async
    /// The engine's running transcript. Cumulative for the whole session, not
    /// a delta.
    func setPartial(_ callback: @escaping @Sendable (String) -> Void) async
    func process(_ samples: [Float]) async throws
    /// Flush the tail and return the complete session transcript.
    func finishSession() async -> String?
    func teardown() async
    /// Language identified from audio, when the engine can do that at all.
    func detectedLanguage() async -> String?
    /// True when `reset()` mid-session gives a clean state that then hears
    /// audio fed again: see `StreamingASRBackend.startNewUtterance`.
    var restartsMidSession: Bool { get }
}

extension FluidStreamingEngine {
    func detectedLanguage() async -> String? { nil }
    var restartsMidSession: Bool { false }
}

struct StreamingASRMetrics: Sendable {
    let realTimeFactor: Double
    let peakBacklogSeconds: Double
    let droppedAudioSeconds: Double
    let processedAudioSamples: Int
    let processedBatchCount: Int
    let overloadEvents: Int
    let processingErrorCount: Int
}

/// Drives a `FluidStreamingEngine` for the caption pipeline.
///
/// This class exists for one reason, and it is not tidiness:
///
/// **Exactly one `process()` may be in flight, ever.** FluidAudio's managers
/// `await` inside their own drain loops, and Swift actors are re-entrant across
/// await points. We get roughly 50 audio callbacks a second; letting two calls
/// overlap lets the second run the buffer compaction — `removeFirst(offset);
/// offset = 0` — while the first is suspended. The first then resumes with a
/// stale offset and eventually removes more items than the array holds, which
/// traps. That was a real, reproduced crash, not a theoretical one.
///
/// It crashed again in the field on 2026-08-05, from the other direction: this
/// type *documented* the invariant without enforcing it. `start()` assigned over
/// `pump` without reclaiming the previous one, and an unreferenced `Task` keeps
/// running — so a second `start()` (an engine switch racing a stop) left two
/// pumps driving one actor. `stopPump()` now makes that structurally impossible,
/// and `pump` is under its own lock so two callers cannot both think they own it.
///
/// What is enforced here: at most one pump exists, and it has fully left the
/// engine before `stop()` calls `finishSession()`. The type also serialises its
/// own lifecycle: `start`, `stop` and `release` may be called concurrently from
/// any number of callers, and each runs only after the previous one has
/// returned (`lifecycleTail`). Property tests showed what happened when this
/// relied on the caller instead — `stop()` hanging forever, two `process()`
/// calls overlapping, `finishSession`/`reset` running inside a `process` — and
/// an overlap is exactly the crash this type exists to prevent. AppDelegate's
/// session state machine still orders them; it is no longer load-bearing.
/// `feed`, `flushPending` and `drain` stay outside the chain and run
/// concurrently with everything, as before.
final class StreamingASRBackend: TranscriptionBackend, @unchecked Sendable {
    let name: String
    private let engine: any FluidStreamingEngine

    private var format: AVAudioFormat?
    private var emit: (@Sendable (TranscriptChunk) -> Void)?
    private var sessionStarted = false

    /// The lifecycle chain: the last `start`/`stop`/`release` issued. Each new
    /// call links behind it under `lifecycleLock` and runs only once it has
    /// finished, so lifecycle bodies never overlap and run in call order.
    ///
    /// Every link is an unstructured task: cancelling a caller neither skips
    /// nor interrupts its body (a half-run stop is what corrupts the engine),
    /// and the chain cannot be left blocked by a cancelled waiter, because the
    /// next link waits on the body's task, not on the caller. A body never
    /// waits for another link — `release` calls the stop body directly — and
    /// nothing a body waits on (the pump, the engine) can wait for the chain:
    /// `onChunk`, the partial callback and the failure handler are synchronous,
    /// so a `stop()` issued from one of them is a new link that queues behind
    /// the running one instead of deadlocking on it.
    private let lifecycleLock = NSLock()
    private var lifecycleTail: Task<Void, Never>?

    private func serializedLifecycle(_ body: @escaping @Sendable () async -> Void) async {
        let link = lifecycleLock.withLock { () -> Task<Void, Never> in
            let previous = lifecycleTail
            let link = Task {
                await previous?.value
                await body()
            }
            lifecycleTail = link
            return link
        }
        await link.value
    }

    private let commitLock = NSLock()
    private var reconciler = CaptionTranscriptReconciler()

    // MARK: New utterance at a speaker turn
    //
    // The recognizer carries its state across everything it hears. When the
    // next person speaks another language, that state writes the start of
    // their turn in the old language or not at all. Measured on a synthetic
    // English/Japanese dialogue of two fixed voices (14 turns, 57 s): one
    // continuous stream CER 0.238, with two Japanese turns missing entirely;
    // each turn recognized on its own 0.008. Setting the language prompt at
    // the boundaries instead made it worse (0.342), even at the exact sample.
    //
    // So a turn starts a new utterance: the recognizer is reset and hears the
    // audio since the boundary again. The turn is noticed late (the diarizer
    // needs 0.6 s of the new voice), so the old state has already written
    // into the new turn; only what it had written `utteranceKeepSeconds`
    // past the boundary is kept, which is about its lag behind the audio.
    // Measured with the boundary noticed 1.5 s late: reset alone 0.141,
    // reset + hearing again 0.331 (doubled words), with the keep rule 0.082;
    // resetting at the exact boundary 0.071.

    /// The recognizer's text lags the audio by about this much, so what it
    /// had written this long after a boundary is what was said before it.
    static let utteranceKeepSeconds = 1.0
    /// Processed audio kept for hearing again, and text snapshots with it.
    static let recentSeconds = 8.0
    private var recentAudio: [Float] = []
    /// Cumulative text of the current utterance by processed sample count.
    private var textSnapshots: [(sample: Int, text: String)] = []
    private var restartRequests: [(sample: Int, done: CheckedContinuation<Void, Never>)] = []
    /// Off only for measurement.
    nonisolated(unsafe) static var restartsAtTurns = true
    /// The end of the last utterance's text. The recognizer's lag is not a
    /// constant, so that text can reach a few words past the boundary, and
    /// the new utterance hears those words again.
    private var spill = ""

    /// `text` without a leading repeat of the end of `tail`, compared by
    /// letters and digits alone: the second hearing punctuates and
    /// capitalizes its own way. The repeat is the longest end of `tail`,
    /// from a word start, that `text` begins with; a `text` that is so far
    /// nothing but the start of one is held back.
    static func withoutSpill(_ text: String, spill tail: String) -> String {
        func plain(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        func spaceless(_ c: Character) -> Bool { c.unicodeScalars.contains { $0.value >= 0x2E80 } }
        let old = Array(tail.suffix(60))
        guard old.contains(where: plain) else { return text }
        let new = Array(text)
        for start in old.indices {
            // From a word start; scripts without spaces start anywhere.
            guard plain(old[start]), start == 0 || !plain(old[start - 1]) || spaceless(old[start]) else { continue }
            let wanted = old[start...].filter(plain).map { $0.lowercased() }
            guard wanted.count >= 2 else { break }
            var matched = 0, cut = 0, index = 0, differs = false
            while index < new.count, matched < wanted.count {
                let character = new[index]
                index += 1
                guard plain(character) else { continue }
                if character.lowercased() != wanted[matched] { differs = true; break }
                matched += 1
                cut = index
            }
            if differs { continue }
            if matched < wanted.count {
                // Everything so far is the repeat: wait for more.
                if index == new.count { return "" }
                continue
            }
            // Mid-word ("Sure" before "Surely") is not a repeat.
            if cut < new.count, plain(new[cut]), !spaceless(new[cut]) { continue }
            return String(String(new[cut...]).drop { !plain($0) })
        }
        return text
    }

    /// Where to break an unpunctuated run, or nil to keep waiting.
    ///
    /// Cuts at a clause mark or a space when there is one: splitting mid-word
    /// gives the translator a fragment that is not a word in any language, and
    /// it will happily invent something from it. Spaceless scripts, and a run
    /// over the volatile maximum, are cut between characters.
    static func rollingCommitPoint(_ text: String, since: Date) -> String.Index? {
        CaptionTranscriptReconciler.rollingCommitPoint(text, since: since)
    }

    /// Session clock for subtitle timings. The engine's callback carries no
    /// timestamps (those came from Apple's engine, which is gone), so without
    /// this every SRT cue read 00:00:00 — ordered, and useless as subtitles.
    /// Commit time is within one chunk (~2.2 s) of when the words were spoken,
    /// which is accurate enough for a subtitle file.
    private var sessionStart = Date()
    private var lastFinalEnd: Double = 0
    private(set) var audioClockEndSamples = 0
    /// Guards the cue-timing read-modify-write in `stampedFinal`, which is
    /// reached from both the engine's callback thread and the caller's.
    private let timingLock = NSLock()

    /// A final chunk stamped from the processed-audio clock.
    ///
    /// The start is the LATER of "where the previous final ended" and "now minus
    /// roughly how long this text takes to say". Without the second bound, the
    /// first cue after any quiet stretch — including the model-loading minute at
    /// session start — claimed the whole gap and showed on screen for it. The
    /// old wall-clock estimate also drifted when the model backlog changed.
    /// ~14 chars/second is unhurried speech; err long rather than short, since a
    /// subtitle that lingers reads better than one that flashes.
    ///
    /// `timingLock` is not optional here. This runs on two different threads:
    /// the engine's own partial-callback thread (see the `setPartial` closure)
    /// and the caller of `flushPending`. Reading
    /// `lastFinalEnd` and writing the new end must be one step, or two finals
    /// landing close together can both read the same previous end and emit
    /// overlapping cues.
    ///
    /// Callers hold `commitLock`, the lock the text was committed under. Taken
    /// after releasing it, a final committed second could be stamped first and
    /// cue times would run against the text. Lock order: `commitLock` →
    /// `timingLock` → `pendingLock`; nothing takes them in reverse.
    private func stampedFinal(_ text: String) -> TranscriptChunk {
        let range = timingLock.withLock { () -> (start: Double, end: Double) in
            let wallNow = Date().timeIntervalSince(sessionStart)
            let audioNow = pendingLock.withLock {
                Double(audioClockEndSamples) / max(engine.sampleRate, 1)
            }
            let now = audioNow > 0 ? audioNow : wallNow
            let range = CaptionTiming.range(for: text,
                                            audioEnd: now,
                                            previousEnd: lastFinalEnd)
            lastFinalEnd = range.end
            return range
        }
        return TranscriptChunk(text: text, isFinal: true,
                               start: range.start, end: range.end)
    }

    let pendingLock = NSLock()
    private(set) var pending = FloatRingBuffer()
    /// Reused by the pump so handing a batch to the engine does not trigger a
    /// copy-on-write copy when `pending` is cleared.
    private var processing: [Float] = []
    private var processedAudioSamples = 0
    private var processingWallSeconds = 0.0
    private var processedBatchCount = 0
    private var peakPendingSamples = 0
    private var droppedPendingSamples = 0
    private var overloadEvents = 0
    private var processingErrorCount = 0
    private var processingFailed = false
    private var failureHandler: (@Sendable (String) -> Void)?
    private(set) var acceptingAudio = true
    /// True while the backlog is over its cap, so the log records the onset
    /// rather than one line per audio callback, fifty times a second.
    private var overflowing = false
    private let onPerformance: (@Sendable (Double, Double) -> Void)?
    private let onMetrics: (@Sendable (StreamingASRMetrics) -> Void)?

    /// How much un-processed audio may pile up before the oldest is dropped.
    ///
    /// Capture never stops — not even in digital silence — so `feed` runs at
    /// roughly 64 KB/s for the life of the stream, and nothing about the pump
    /// falling behind is self-correcting: a batch that takes longer than the
    /// audio it contains makes the next batch bigger, which takes longer still.
    /// Unbounded, that is about 230 MB an hour, and a backend that has been
    /// stopped and replaced drains at zero.
    ///
    /// Ten seconds is far more slack than a healthy pump ever uses (it drains
    /// every 80 ms). Reaching this cap means recognition is not keeping up, and
    /// at that point stale audio is worthless — captions are supposed to track
    /// what is being said now. Dropping the oldest is strictly better than
    /// taking the machine down.
    private static let maxPendingSeconds: Double = 10
    private let maxPendingSamples: Int

    /// Guards `pump` itself. Overwriting the property is not the same as
    /// stopping the task, and two callers must not both believe they own it.
    private let pumpLock = NSLock()
    private var pump: Task<Void, Never>?
    private var wakeContinuation: AsyncStream<Void>.Continuation?
    /// Waiters in `drain(toAudioSample:)`, keyed on the sample count they are
    /// waiting for. The pump resumes exactly the ones its progress has satisfied.
    private var pendingDrainContinuations: [Int: [AsyncStream<Void>.Continuation]] = [:]


    /// Cancel the running pump and wait for it to actually leave the engine.
    ///
    /// `cancel()` alone does NOT interrupt an in-flight `await engine.process()`
    /// — returning while that call is still suspended is precisely what lets a
    /// second pump, or a `finish()`, re-enter the actor and corrupt its buffer
    /// offset.
    private func stopPump(drainPending: Bool = false) async {
        let (p, wake) = pumpLock.withLock { () -> (Task<Void, Never>?, AsyncStream<Void>.Continuation?) in
            let p = pump
            pump = nil
            let wake = wakeContinuation
            wakeContinuation = nil
            return (p, wake)
        }
        if drainPending {
            pendingLock.withLock { acceptingAudio = false }
            // The pump consumes the bounded tail before observing the closed
            // input gate. Do not cancel it: cancellation would discard the
            // final 80–640 ms batch before the engine sees it.
            wake?.yield(())
            await p?.value
            wake?.finish()
        } else {
            pendingLock.withLock { acceptingAudio = false }
            wake?.finish()
            p?.cancel()
            await p?.value
        }
        releaseRestartWaiters()
    }

    /// A stopped or failed pump will never serve these.
    private func releaseRestartWaiters() {
        let waiting = pendingLock.withLock { () -> [(sample: Int, done: CheckedContinuation<Void, Never>)] in
            defer { restartRequests.removeAll() }
            return restartRequests
        }
        for request in waiting { request.done.resume() }
    }

    private func stopPumpAndClearPending() async {
        await stopPump(drainPending: true)
        // Not `keepingCapacity`: a stopped session should not retain its
        // high-water audio allocation while the loaded model remains cached.
        let waiters = pendingLock.withLock { () -> [AsyncStream<Void>.Continuation] in
            // Normally empty: the pump drained the tail. Audio is left only
            // when no pump ran (fed to a backend that was never started).
            // It was admitted, so it is counted, not silently discarded.
            droppedPendingSamples += pending.count + processing.count
            pending.removeAll(keepingCapacity: false)
            processing = []
            overflowing = false
            acceptingAudio = false
            // A drain waiter whose pump has just stopped will never be resumed
            // by progress. Finish it rather than leaving it suspended.
            let waiters = pendingDrainContinuations.values.flatMap { $0 }
            pendingDrainContinuations.removeAll()
            return waiters
        }
        logAndResetPerformance()
        for continuation in waiters { continuation.finish() }
    }

    /// Count admitted audio that will never reach the engine as dropped, and
    /// discard it. Only valid once `stopPump` has returned: admission is closed
    /// and no pump holds `processing`.
    private func discardUnprocessedAudio() {
        pendingLock.withLock {
            droppedPendingSamples += pending.count + processing.count
            pending.removeAll(keepingCapacity: true)
            processing.removeAll(keepingCapacity: true)
        }
    }

    init(name: String,
         engine: any FluidStreamingEngine,
         onPerformance: (@Sendable (Double, Double) -> Void)? = nil,
         onMetrics: (@Sendable (StreamingASRMetrics) -> Void)? = nil) {
        self.name = name
        self.engine = engine
        self.maxPendingSamples = Int(engine.sampleRate * Self.maxPendingSeconds)
        self.onPerformance = onPerformance
        self.onMetrics = onMetrics
    }

    var inputFormat: AVAudioFormat? {
        get async { format }
    }

    func setFailureHandler(_ handler: (@Sendable (String) -> Void)?) {
        pendingLock.withLock { failureHandler = handler }
    }

    private func processingDidFail(_ error: Error) {
        defer { releaseRestartWaiters() }
        let (handler, waiters) = pendingLock.withLock {
            processingErrorCount += 1
            processingFailed = true
            acceptingAudio = false
            processing.removeAll(keepingCapacity: false)
            pending.removeAll(keepingCapacity: false)
            let waiters = pendingDrainContinuations.values.flatMap { $0 }
            pendingDrainContinuations.removeAll()
            return (failureHandler, waiters)
        }
        let reason = DiagnosticsRedactor.redact(error.localizedDescription)
        NSLog("Syllivra ASR processing failed for %@: %@", name, reason)
        handler?(reason)
        for continuation in waiters { continuation.finish() }
    }

    func prepare(progress: @escaping @Sendable (String) -> Void) async throws {
        try await engine.load(progress: progress)
        format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                               sampleRate: engine.sampleRate, channels: 1, interleaved: false)
    }

    func start(onChunk: @escaping @Sendable (TranscriptChunk) -> Void) async throws {
        await serializedLifecycle { [self] in await startSession(onChunk: onChunk) }
    }

    private func startSession(onChunk: @escaping @Sendable (TranscriptChunk) -> Void) async {
        // Reclaim a pump left over from an earlier start before creating
        // another. Assigning over the property was not enough: an unreferenced
        // Task keeps running, so a second start — an engine switch racing a
        // stop, say — left two pumps calling process() on one actor. That is
        // exactly the overlap this type exists to prevent, and it is how the
        // buffer-offset trap documented above was reached in the field.
        await stopPump()
        // A restart cancels the pump with a backlog queued, and a backend that
        // was never started still admits audio; either way it is dropped.
        discardUnprocessedAudio()
        logAndResetPerformance()
        // Reset the streaming state while retaining the loaded weights. This
        // covers both the first start and a start after an interrupted session.
        await engine.reset()
        // `emit` shares `commitLock`: flushPending may run while a session starts.
        commitLock.withLock {
            emit = onChunk
            reconciler.reset(now: Date())
            textSnapshots.removeAll()
            spill = ""
        }
        // Same lock as the read-modify-write in `stampedFinal`: a callback from
        // a previous session can still be in flight when a new one starts.
        timingLock.withLock {
            sessionStart = Date()
            lastFinalEnd = 0
        }
        let staleDrains = pendingLock.withLock { () -> [AsyncStream<Void>.Continuation] in
            pending.removeAll(keepingCapacity: true)
            processing.removeAll(keepingCapacity: true)
            processedAudioSamples = 0
            recentAudio.removeAll(keepingCapacity: true)
            processingWallSeconds = 0
            processedBatchCount = 0
            peakPendingSamples = 0
            droppedPendingSamples = 0
            overloadEvents = 0
            processingErrorCount = 0
            processingFailed = false
            audioClockEndSamples = 0
            acceptingAudio = true
            // The stopped pump will never reach these targets; the new session's
            // clock starts again at zero.
            defer { pendingDrainContinuations.removeAll() }
            return pendingDrainContinuations.values.flatMap { $0 }
        }
        for continuation in staleDrains { continuation.finish() }

        await engine.setPartial { [weak self] text in
            guard let self else { return }
            let clock = self.pendingLock.withLock { self.audioClockEndSamples }
            let (finalChunk, volatileText) = self.commitLock.withLock { () -> (TranscriptChunk?, String?) in
                let text = Self.withoutSpill(text, spill: self.spill)
                self.textSnapshots.append((clock, text))
                // Only the last few seconds can matter at a turn; without
                // this one long monologue keeps every revision of itself.
                let oldest = clock - Int(Self.recentSeconds * self.engine.sampleRate)
                if self.textSnapshots.count > 64, let first = self.textSnapshots.firstIndex(where: { $0.sample >= oldest }), first > 0 {
                    self.textSnapshots.removeFirst(first)
                }
                let output = self.reconciler.update(cumulativeText: text)
                return (output.finalText.map(self.stampedFinal), output.volatileText)
            }
            if let finalChunk {
                onChunk(finalChunk)
            }
            if let volatileText {
                onChunk(TranscriptChunk(text: volatileText, isFinal: false))
            }
        }

        // The single pump. See the type doc for why this is a correctness
        // requirement rather than an optimisation. Audio arrival wakes the
        // pump immediately; the old fixed sleep added up to 80 ms before every
        // otherwise-idle stream could begin processing.
        let wakeStream = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            pumpLock.withLock { wakeContinuation = continuation }
        }
        pumpLock.withLock {
            pump = Task { [weak self] in
                for await _ in wakeStream {
                    guard let self else { return }
                    while !Task.isCancelled {
                        if await self.performRestartIfRequested() == false { return }
                        let (hasBatch, closed) = self.pendingLock.withLock { () -> (Bool, Bool) in
                            // Empty and closed in one step: a feed landing between
                            // two checks would be cleared by stop() unprocessed.
                            guard !self.pending.isEmpty else { return (false, !self.acceptingAudio) }
                            self.pending.drain(upTo: self.processingBatchSamples(
                                pendingSamples: self.pending.count),
                                               into: &self.processing)
                            // Capture this clock with the batch under one lock;
                            // later drops belong to the next batch, not this one.
                            self.audioClockEndSamples = self.processedAudioSamples + self.droppedPendingSamples + self.processing.count
                            return (!self.processing.isEmpty, false)
                        }
                        guard hasBatch else {
                            if closed { return }
                            break
                        }
                        let batchSamples = self.processing.count
                        let started = ContinuousClock.now
                        do {
                            try await self.engine.process(self.processing)
                        } catch {
                            if !Task.isCancelled {
                                self.processingDidFail(error)
                            }
                            return
                        }
                        let elapsed = started.duration(to: .now).components
                        let wallSeconds = Double(elapsed.seconds)
                            + Double(elapsed.attoseconds) / 1_000_000_000_000_000_000
                        self.pendingLock.withLock {
                            self.processedAudioSamples += batchSamples
                            self.processingWallSeconds += wallSeconds
                            self.processedBatchCount += 1
                            self.recentAudio.append(contentsOf: self.processing)
                            let keep = Int(Self.recentSeconds * self.engine.sampleRate)
                            if self.recentAudio.count > keep * 2 {
                                self.recentAudio.removeFirst(self.recentAudio.count - keep)
                            }
                            self.processing.removeAll(keepingCapacity: true)
                        }
                        // A drain waiter is woken by the pump's own progress, not
                        // by a timer. Resumed outside the lock: finishing a
                        // continuation can run arbitrary code.
                        self.resumeSatisfiedDrains()
                    }
                }
            }
        }
        // Audio admitted above, before the wake stream existed, sent no wake.
        pumpLock.withLock { wakeContinuation }?.yield(())
        sessionStarted = true
    }

    /// Finish every `drain(toAudioSample:)` waiter whose target this batch
    /// reached. Called once per processed batch, so the common case — nobody
    /// waiting — is a single locked read of an empty dictionary.
    private func resumeSatisfiedDrains() {
        let processed = pendingLock.withLock {
            processedAudioSamples + droppedPendingSamples
        }
        let ready = pendingLock.withLock {
            pendingDrainContinuations.filter { $0.key <= processed }
        }
        guard !ready.isEmpty else { return }
        for (target, continuations) in ready {
            _ = pendingLock.withLock { pendingDrainContinuations.removeValue(forKey: target) }
            for continuation in continuations { continuation.finish() }
        }
    }

    /// Cheap and non-blocking: copy the samples out and return. The pump owns
    /// all contact with the engine.
    func feed(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData else { return }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return }
        let src = UnsafeBufferPointer(start: ch[0], count: n)
        let cap = maxPendingSamples
        pendingLock.withLock {
            guard acceptingAudio else { return }
            pending.append(src)
            peakPendingSamples = max(peakPendingSamples, pending.count)
            // See maxPendingSeconds. `count > cap` is what makes the removal
            // count strictly smaller than the array — the unclamped version of
            // this arithmetic is what traps inside FluidAudio.
            guard pending.count > cap else {
                overflowing = false
                return
            }
            let dropped = pending.count - cap
            pending.dropFirst(dropped)
            droppedPendingSamples += dropped
            if !overflowing {
                overflowing = true
                overloadEvents += 1
                NSLog("Syllivra asr: \(name) backlog over \(Int(Self.maxPendingSeconds))s — dropping oldest audio")
            }
        }
        let wake = pumpLock.withLock { wakeContinuation }
        wake?.yield(())
    }

    /// Larger batches amortise model overhead when the pump is behind, while
    /// the normal path stays at 160 ms for responsive captions.
    static func processingBatchSeconds(forPendingSeconds seconds: Double) -> Double {
        switch seconds {
        case ..<0.75: return 0.16
        case ..<2.5: return 0.32
        default: return 0.64
        }
    }

    private func processingBatchSamples(pendingSamples: Int) -> Int {
        let seconds = Double(pendingSamples) / max(engine.sampleRate, 1)
        return max(1, Int(engine.sampleRate * Self.processingBatchSeconds(
            forPendingSeconds: seconds)))
    }

    private func logAndResetPerformance() {
        let metrics = pendingLock.withLock { () -> (Int, Double, Int, Int, Int, Int, Int) in
            defer {
                processedAudioSamples = 0
                processingWallSeconds = 0
                processedBatchCount = 0
                peakPendingSamples = 0
                droppedPendingSamples = 0
                overloadEvents = 0
                processingErrorCount = 0
            }
            return (processedAudioSamples, processingWallSeconds,
                    processedBatchCount, peakPendingSamples, droppedPendingSamples,
                    overloadEvents, processingErrorCount)
        }
        guard metrics.2 > 0 || metrics.4 > 0 || metrics.6 > 0 else { return }
        let audioSeconds = Double(metrics.0) / engine.sampleRate
        let realTimeFactor = metrics.1 / max(audioSeconds, 0.001)
        let peakBacklogSeconds = Double(metrics.3) / engine.sampleRate
        let droppedAudioSeconds = Double(metrics.4) / engine.sampleRate
        // No batch, no measurement: the ratio is 0 / 0.001 = 0, which the
        // adaptive tier policy would read as an infinitely fast engine.
        if metrics.2 > 0 { onPerformance?(realTimeFactor, peakBacklogSeconds) }
        onMetrics?(StreamingASRMetrics(realTimeFactor: realTimeFactor,
                                       peakBacklogSeconds: peakBacklogSeconds,
                                       droppedAudioSeconds: droppedAudioSeconds,
                                       processedAudioSamples: metrics.0,
                                       processedBatchCount: metrics.2,
                                       overloadEvents: metrics.5,
                                       processingErrorCount: metrics.6))
        NSLog("Syllivra caption timing: backend=%@ audio=%.3fs compute=%.3fs rtf=%.3f batches=%d peak-backlog=%.3fs dropped=%.3fs errors=%d",
              name, audioSeconds, metrics.1, realTimeFactor, metrics.2,
              peakBacklogSeconds, droppedAudioSeconds, metrics.6)
    }

    /// A different voice took over at `sample` of the session's audio: end
    /// the utterance there and recognize what follows from a clean state.
    /// Engines that cannot restart commit what is pending, as at a pause.
    func startNewUtterance(atAudioSample sample: Int) async {
        guard Self.restartsAtTurns, engine.restartsMidSession,
              pendingLock.withLock({ acceptingAudio && !processingFailed }) else {
            await drain(toAudioSample: sample)
            await flushPending()
            return
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            // Checked again under the lock: a pump that stopped in between
            // would never serve the request.
            let queued = pendingLock.withLock { () -> Bool in
                guard acceptingAudio, !processingFailed else { return false }
                restartRequests.append((max(0, sample), done))
                return true
            }
            guard queued else { done.resume(); return }
            pumpLock.withLock { wakeContinuation }?.yield(())
        }
    }

    /// Runs on the pump, the only owner of recognizer state. False when
    /// processing failed and the pump must stop.
    private func performRestartIfRequested() async -> Bool {
        let requests = pendingLock.withLock { () -> [(sample: Int, done: CheckedContinuation<Void, Never>)] in
            defer { restartRequests.removeAll() }
            return restartRequests
        }
        guard let boundary = requests.map(\.sample).max() else { return true }
        defer { for request in requests { request.done.resume() } }
        let lag = Int(Self.utteranceKeepSeconds * engine.sampleRate)
        // The session clock: what the pump has taken, heard or dropped.
        let clock = pendingLock.withLock { processedAudioSamples + droppedPendingSamples }
        // A boundary in the future has nothing to hear again: a plain commit.
        let plain = boundary >= clock
        let (finalChunk, emit, heardFrom) = commitLock.withLock {
            () -> (TranscriptChunk?, (@Sendable (TranscriptChunk) -> Void)?, Int) in
            let kept = plain ? textSnapshots.last?.text
                             : textSnapshots.last { $0.sample <= boundary + lag }?.text
            // Text already committed is never taken back, so the old
            // utterance ends with whichever is longer.
            let committed = reconciler.committedText
            spill = plain ? "" : (kept.map { $0.count > committed.count ? $0 : committed } ?? committed)
            textSnapshots.removeAll()
            return (reconciler.endUtterance(keeping: kept).finalText.map(stampedFinal), self.emit, boundary)
        }
        if let finalChunk { emit?(finalChunk) }
        await engine.reset()
        let again = plain ? [] : pendingLock.withLock { () -> [Float] in
            let start = clock - recentAudio.count
            let from = min(max(heardFrom, start), clock)
            return Array(recentAudio[(from - start)...])
        }
        guard !again.isEmpty else { return true }
        do {
            try await engine.process(again)
        } catch {
            if !Task.isCancelled { processingDidFail(error) }
            return false
        }
        return true
    }

    /// Audio went silent: whatever is still volatile is a finished utterance.
    /// Without this, speech that never gets sentence punctuation from the engine
    /// stays volatile forever and never reaches the transcript or the translator.
    func flushPending() async {
        guard !pendingLock.withLock({ processingFailed }) else { return }
        // Scoped `withLock` rather than lock/unlock: the manual pair is
        // unavailable from an async context and becomes a hard error under the
        // Swift 6 language mode. Scoping it also makes it impossible to acquire
        // the lock and then suspend while holding it.
        let (finalChunk, emit) = commitLock.withLock {
            (reconciler.flush().finalText.map(stampedFinal), self.emit)
        }
        if let finalChunk { emit?(finalChunk) }
    }

    /// Capture and ASR use different sample rates. AppDelegate converts the
    /// capture watermark before calling this method; waiting here keeps the
    /// engine's single processing pump as the only owner of recogniser state.
    ///
    /// The pump is wake-driven, and so is this wait: registering a continuation
    /// keyed on the target sample count means the caller sleeps until the pump
    /// reports progress, rather than waking a hundred times a second to ask.
    func drain(toAudioSample sample: Int) async {
        let target = max(0, sample)
        if pendingLock.withLock({ !acceptingAudio || processingFailed || processedAudioSamples + droppedPendingSamples >= target }) {
            return
        }
        let wake = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            pendingLock.withLock {
                // Re-check under the lock: the pump may have advanced between
                // the check above and now, and registering a continuation the
                // pump has already passed would wait forever.
                if !acceptingAudio || processingFailed || processedAudioSamples + droppedPendingSamples >= target {
                    continuation.finish()
                    return
                }
                pendingDrainContinuations[target, default: []].append(continuation)
            }
        }
        for await _ in wake {
            if pendingLock.withLock({ processedAudioSamples + droppedPendingSamples >= target }) {
                return
            }
        }
    }

    func stop() async {
        await serializedLifecycle { [self] in await stopSession() }
    }

    private func stopSession() async {
        // Waits for the pump to actually leave the engine. Calling finish()
        // while a process() is still suspended re-enters the actor and corrupts
        // its buffer offset exactly the way concurrent feeds did — verified, it
        // crashed here with the same "Can't remove more items than it has" trap.
        await stopPumpAndClearPending()

        if sessionStarted && !pendingLock.withLock({ processingFailed }) {
            // finish() returns the WHOLE session transcript; emit only what has
            // not already been committed, or the last line is duplicated.
            if let full = await engine.finishSession() {
                let finalChunk = commitLock.withLock {
                    reconciler.flush(cumulativeText: full).finalText.map(stampedFinal)
                }
                if let finalChunk { emit?(finalChunk) }
            }
        }
        await engine.reset()
        sessionStarted = false
        commitLock.withLock { emit = nil }
    }

    func release() async {
        // One link, not two: calling the public stop() from inside a link
        // would wait on the chain it is part of.
        await serializedLifecycle { [self] in
            await stopSession()
            await engine.teardown()
            format = nil
        }
    }

    func detectedLanguage() async -> String? { await engine.detectedLanguage() }

    /// See `ReloadableEngine`. False for engines that never change their mind.
    func wantsReload() async -> Bool {
        await (engine as? ReloadableEngine)?.wantsReload() ?? false
    }
}
