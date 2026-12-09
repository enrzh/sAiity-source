import AppKit
import AVFoundation
import Foundation

@testable import Syllivra

// Read-only views of internal state that tests assert on. They live in the test
// target so the shipping app carries no test-only API; each reads members the
// app exposes as `private(set)` or internal.

extension ASRBackendPool {
    var hasActiveLeaseForTests: Bool { activeBackend != nil }
}

extension BubbleSurfaceView {
    var usesLiquidGlassForTests: Bool { !liquid.isHidden }
    var contentAttachedForTests: Bool {
        guard content.frame.width > 0, content.frame.height > 0 else { return false }
        var view: NSView? = content
        while let current = view {
            if current.isHidden { return false }
            if current === self { return true }
            view = current.superview
        }
        return false
    }
}

extension DownloadCoordinator {
    /// Transfers still registered; a property test checks the slot is released.
    var activeIDs: [String] { Array(transfers.keys) }
}

extension FloatRingBuffer {
    func snapshot() -> [Float] { ordered() }
}

extension HotKeyCenter {
    var isSuspendedForTests: Bool { suspended }
}

extension IdleEviction {
    var isScheduledForTests: Bool { task != nil }
}

extension LanguageRecognizerPool {
    var availableCountForTests: Int {
        lock.lock()
        defer { lock.unlock() }
        return available.count
    }
}

extension StreamingASRBackend {
    /// Test-only view of the backlog. The cap is the whole point of `feed`, and
    /// an unbounded queue is invisible from the outside until the machine runs
    /// out of memory — which is exactly how it was found.
    var pendingSampleCountForTests: Int { pendingLock.withLock { pending.count } }
    var audioClockEndForTests: Int { pendingLock.withLock { audioClockEndSamples } }
    var acceptingAudioForTests: Bool { pendingLock.withLock { acceptingAudio } }
}

extension SystemAudioCapture {
    /// Cached because a stress test drives this tens of thousands of times.
    private static let testFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                  sampleRate: SystemAudioCapture.streamSampleRate,
                                                  channels: 1, interleaved: false)

    /// Drive `classify` the way the capture callback does, from a buffer built
    /// here — ScreenCaptureKit cannot be started from a unit test. A constant
    /// level makes peak and RMS the same value, so one level exercises both the
    /// digital-silence and the speech-gap half.
    func classifyForTests(level: Float, frames: Int = 960) {
        guard let format = Self.testFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(frames)),
              let samples = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        samples[0].update(repeating: level, count: frames)
        classify(buffer)
    }

    /// Pauses that closed a sentence since the last `reset`.
    var gapFireCountForTests: Int { gapGate.fireCount }
}

extension SentenceAssembler {
    /// Seed a partial sentence the way a real chunk does.
    mutating func seedForTests(_ parts: [String], words: [TimedWord]) {
        self.parts = parts
        self.words = words
        start = 0
        end = Double(parts.count) * 0.5
    }
}

extension TranscriptRecorder {
    func markSessionStartedForTests() { sessionStartedAt = Date() }
}

extension OverlayWindow {
    var renderedBubbleStyleForTests: Int { surface.renderedStyle }
    var usesLiquidGlassForTests: Bool { surface.usesLiquidGlassForTests }
    var renderedStyleForTests: CaptionStyle { effectiveStyle }
    var renderPassesForTests: Int { renderPassCount }
    var historyLayoutPassesForTests: Int { historyLayoutPassCount }
    var presentationRequestsForTests: Int { presentationRequestCount }
    var followsLatestForTests: Bool { followsLatest }
    var historyScrollOffsetForTests: CGFloat { scrollView.contentView.bounds.minY }
    var historyEntriesForTests: [CaptionHistoryEntry] { history.entries }
    var historyScrollMaximumForTests: CGFloat { max(0, historyStack.bounds.height - scrollView.contentView.bounds.height) }
    func scrollHistoryForTests(to offset: CGFloat) {
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: offset))
        historyScrollChanged()
    }
}

extension CaptionPipeline {
    func detectLanguageForTests(_ code: String?) { detectedLanguage = code; setListeningStatus() }
    func setCaptionStateForTests(_ value: CaptionSessionState) { state = value }
    /// Seed a partial sentence the way a real chunk does.
    func openSentenceForTests(_ parts: [String], words: [TimedWord] = []) {
        sentence.seedForTests(parts, words: words)
    }
    func commitCaptionGapForTests(_ range: Range<Int>, backend: any TranscriptionBackend) async {
        resources.backend = backend
        await commitAtSpeechGap(range, generation: sessionGeneration)
        resources.backend = nil
    }
    /// Feed a chunk past `render`'s empty/punctuation-only filter.
    func renderCaptionForTests(_ chunk: TranscriptChunk) { renderCaptionText(chunk.text, chunk: chunk) }
    /// Wait for accepted sentence translations, then take the bubble off screen.
    func waitForCaptionTranslationsForTests() async {
        await translation.waitForSentenceTranslations()
        overlay.orderOut(nil)
    }
    func recordCaptionTimingForTests(warmStart: Bool) {
        captionWarmStart = warmStart
        captionFirstTextLogged = false
        captionFirstFinalLogged = false
        recorder.markSessionStartedForTests()
        captionCaptureStartedAt = .now
        recordCaptionTimings(TranscriptChunk(text: "Test.", isFinal: true, start: 0, end: 0.01))
    }
}

extension TranslationCoordinator {
    var quarantineForTests: Bool {
        get { runtime.quarantined }
        set { runtime.quarantined = newValue }
    }
    var readyForTests: Bool { runtime.ready }
    var evictionScheduledForTests: Bool { runtime.idleEviction.isScheduledForTests }

    func prepareForTests(_ translator: any Translating, target: String) async -> Bool {
        runtime.active = translator
        return await prepareTranslatorIfNeeded(requestedTarget: target, allowWithoutCaptions: true,
                                               sourceLanguage: "en")
    }

    func configureForTests(_ translator: any Translating, target: String) {
        runtime.active = translator
        runtime.ready = true
        translateTo = target
    }

    func armEvictionForTests(after delay: Duration) {
        runtime.ready = true
        runtime.idleEviction.schedule(
            after: delay,
            shouldEvict: { [weak self] in self?.runtime.ready ?? false },
            evict: { [weak self] in
                await self?.unloadTranslator(reason: "test idle grace period")
            })
    }
}

extension RetranslationEngine {
    /// A stand-in translator that counts as installed: the gate, cancellation
    /// and atomic write run on the production path without weights on disk.
    static func fixed(_ translator: any Translating) -> RetranslationEngine {
        RetranslationEngine(isInstalled: { true }, make: { translator })
    }
}

extension TranscriptStore {
    /// The directory of the session being written, straight from the store. A
    /// test must not reach this by listing `sessionsDir` and taking `[0]` — that
    /// is a different answer the moment anything else writes into the same
    /// directory.
    var currentSessionRefForTests: URL? { dir }
}

/// A disposable library for one test, addressed per task.
///
/// The retention policy deletes real directories and takes its age from each
/// session's own start date, so a test that wants to prove the policy deletes
/// an old session has to *make* an old one — which against the real library
/// means calling the sweep on a developer's or a user's actual transcripts. That
/// is not a risk a test may take: the oldest thing in someone's library is
/// usually the only record of a conversation nobody else kept.
///
/// A task local rather than a stored property, because several suites write
/// transcripts and they run in parallel: a process-wide switch hands whichever
/// suite set it last the *other* suite's directory, and the failures that
/// produces look like transcript corruption.
enum TranscriptTestLibrary {
    /// Create a throwaway library, run `body` against it, and remove it.
    static func withTemporaryDirectory<T>(
        _ body: (URL) async throws -> T) async throws -> T {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("syllivra-transcript-tests-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        return try await TranscriptStore.$scopedSessionsDir.withValue(dir) { try await body(dir) }
    }
}
