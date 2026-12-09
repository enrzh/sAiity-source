import Foundation

// MARK: - Sentence assembly
//
// The recogniser commits a clause every few seconds, because waiting for
// punctuation means continuous speech produces no captions at all. Those
// clauses are the right unit for the engine and the wrong unit for a
// viewer: shown one at a time they replace each other, so a sentence
// arrives as a series of two-word flashes and the translation of each is
// made without the rest. This holds the clauses until they form something
// worth reading.
//
/// Pure sentence state: no UI, no I/O. The caption pipeline feeds it chunks
/// and decides what to do with a sentence once `close()` hands one back.
struct SentenceAssembler {
    /// Also the display cap: past this a sentence is closed rather than left to
    /// grow past what the bubble can show.
    ///
    /// This is a *capacity* bound, not a readability target, and the two pull
    /// against each other. The bubble wraps to four lines, so roughly 220
    /// characters is what it can show at all. But at the app's unhurried rate of
    /// 14 characters per second that is close to sixteen seconds of reading,
    /// delivered over the three or so seconds the sentence took to say — around
    /// 63 characters per second on screen. The exported subtitle file splits the
    /// same sentence into readable cues, so the live bubble is the unreadable one.
    ///
    /// Lowering this to the export's 84-character cue budget does make each
    /// caption readable, and costs nothing to implement — but it chops a long
    /// spoken sentence in half to achieve it, which is a worse outcome than a
    /// brief one when the sentence is a single thought. The export solves this
    /// properly by spending *time* rather than *text*: several cues in sequence.
    /// The live bubble shows one row, so doing that needs the paint deferred
    /// behind a one-sentence queue — the display advance and the paint are
    /// coupled, since the advance runs before the new sentence is drawn.
    /// That is a deliberate lag trade and belongs to whoever ships it, not to a
    /// constant.
    static let maxSentenceChars = 220
    static let sentenceTerminators: Set<Character> = [".", "!", "?", "…", "。", "！", "？"]
    /// Punctuation that says the speaker is mid-thought, so a pause after it is
    /// a breath rather than a full stop.
    static let clauseContinuations: Set<Character> = [",", "、", "，", ";", "；", ":", "：", "-", "–"]

    /// Joins clauses the way the script writes them. Chinese, Japanese and Thai
    /// run on without spaces, and inserting one produces text a native reader
    /// sees as broken — and a translator sees as two words.
    static func joinClauses(_ parts: [String]) -> String {
        CaptionVocabulary.preservingSpelling(in: CaptionTextMerger.join(parts))
    }

    static func trimmedForDisplay(_ parts: [String]) -> String {
        String(joinClauses(parts).suffix(maxSentenceChars))
    }

    /// The committed clauses of the sentence still open. Empty once it closed.
    private(set) var parts: [String] = []
    private(set) var words: [TimedWord] = []
    private(set) var start: Double = 0
    private(set) var end: Double = 0
    /// Untruncated, unlike the overlay label — never copy from the view.
    /// Survives a close: copy, the speech-gap continuation check and the
    /// recent-captions restore all read the last committed sentence.
    private(set) var lastFinalText = ""
    /// The recogniser's current revision of the clause after `parts`.
    /// Cumulative for the utterance, so it replaces rather than appends.
    private(set) var lastVolatileText = ""

    var isEmpty: Bool { parts.isEmpty }

    /// The open sentence including its volatile tail, for live translation.
    var liveText: String { Self.joinClauses(parts + [lastVolatileText]) }

    /// What the bubble shows for the settled part of the sentence.
    var displayText: String { Self.trimmedForDisplay(parts) }

    /// What the bubble shows with `volatile` after the settled part.
    func displayText(volatile: String) -> String { Self.trimmedForDisplay(parts + [volatile]) }

    /// Finished, or run on for so long that waiting costs more than an
    /// awkward break.
    var shouldClose: Bool {
        let ended = lastFinalText.last.map(Self.sentenceTerminators.contains) ?? false
        return ended || lastFinalText.count >= Self.maxSentenceChars
    }

    /// Punctuation is the ASR endpoint. A pause after a comma or colon is
    /// only acoustic evidence, so the thought stays open.
    var endsMidClause: Bool {
        lastFinalText.last.map(Self.clauseContinuations.contains) ?? false
    }

    /// A new session: nothing carried over.
    mutating func reset() {
        lastFinalText = ""
        lastVolatileText = ""
        parts.removeAll()
        words.removeAll()
    }

    /// Still being revised: shown after the part of the sentence that has
    /// already settled, so the line reads forward.
    mutating func reviseVolatile(_ text: String) {
        lastVolatileText = text
    }

    /// A committed clause EXTENDS the sentence; it does not replace it.
    mutating func appendFinal(_ text: String, chunk: TranscriptChunk) {
        if parts.isEmpty { start = chunk.start }
        end = chunk.end
        parts.append(text)
        words.append(contentsOf: chunk.words)
        lastVolatileText = ""
        lastFinalText = Self.joinClauses(parts)
    }

    /// Fold the volatile tail into the settled parts. Volatile text is
    /// cumulative, so it belongs after them and must not be redisplayed by the
    /// next ASR revision.
    mutating func commitVolatile() {
        guard !lastVolatileText.isEmpty else { return }
        parts.append(lastVolatileText)
        lastVolatileText = ""
    }

    /// Hand back the assembled sentence and empty the open one. Nil when
    /// there is nothing to close.
    mutating func close() -> (text: String, chunk: TranscriptChunk)? {
        guard !parts.isEmpty else { return nil }
        let text = Self.joinClauses(parts)
        // Correct the assembled raw sentence once, including phrases across
        // ASR chunks. Changed text cannot use the recognizer's original words
        // for export; existing span interpolation supplies its cue timings.
        let words = text == CaptionTextMerger.join(parts) ? self.words : []
        let chunk = TranscriptChunk(text: text, isFinal: true,
                                    start: start, end: end,
                                    words: words)
        parts.removeAll()
        self.words.removeAll()
        lastVolatileText = ""
        return (text, chunk)
    }

    #if SYLLIVRA_TEST_HOOKS
    /// Seed a partial sentence the way a real chunk does.
    mutating func seedForTests(_ parts: [String], words: [TimedWord]) {
        self.parts = parts
        self.words = words
        start = 0
        end = Double(parts.count) * 0.5
    }
    #endif
}
