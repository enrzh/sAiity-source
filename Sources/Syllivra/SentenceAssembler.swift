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
    static let sentenceTerminators: Set<Character> = [
        ".", "!", "?", "…", "。", "！", "？",
        "؟", "۔", "।", "॥", "։", "።", "။",
    ]
    /// Punctuation that says the speaker is mid-thought, so a pause after it is
    /// a breath rather than a full stop.
    static let clauseContinuations: Set<Character> = [",", "、", "，", ";", "；", ":", "：", "-", "–", "،", "؛", "፣", "၊"]

    /// Joins clauses the way the script writes them. Chinese, Japanese and Thai
    /// run on without spaces, and inserting one produces text a native reader
    /// sees as broken — and a translator sees as two words. Fillers and the
    /// user's corrections are applied to the joined text, so a rule can span
    /// two clauses.
    static func joinClauses(_ parts: [String]) -> String {
        CaptionCleanup.apply(CaptionTextMerger.join(parts))
    }

    static func trimmedForDisplay(_ parts: [String]) -> String {
        String(joinClauses(parts).suffix(maxSentenceChars))
    }

    /// The committed clauses of the sentence still open. Empty once it closed.
    internal(set) var parts: [String] = []
    internal(set) var words: [TimedWord] = []
    internal(set) var start: Double = 0
    internal(set) var end: Double = 0
    /// Untruncated, unlike the overlay label — never copy from the view.
    /// Survives a close: copy, the speech-gap continuation check and the
    /// recent-captions restore all read the last committed sentence.
    private(set) var lastFinalText = ""
    /// The recogniser's current revision of the clause after `parts`.
    /// Cumulative for the utterance, so it replaces rather than appends.
    private(set) var lastVolatileText = ""

    var isEmpty: Bool { parts.isEmpty }

    /// Leaves out runs in a script the session hasn't heard; see
    /// `LanguagePlausibility`. The pipeline sets its session language.
    var plausibility = LanguagePlausibility()

    /// What the bubble shows for the settled part of the sentence.
    var displayText: String { screened(parts) }

    /// What the bubble shows with `volatile` after the settled part.
    func displayText(volatile: String) -> String { screened(parts + [volatile]) }

    private func screened(_ parts: [String]) -> String {
        String(plausibility.screen(Self.joinClauses(parts), at: end).suffix(Self.maxSentenceChars))
    }

    /// A committed clause ends the sentence once it holds this much text...
    ///
    /// Real speech rarely gets punctuation from the multilingual recogniser,
    /// and the 750 ms pause that otherwise ends a sentence rarely comes in a
    /// meeting or a video: measured on recorded meetings, "sentences" ran a
    /// median 7.7–16.4 s and single ones 40–56 s. The translation is only
    /// requested when a sentence closes, so the translation row lagged the
    /// words by that much. A clause boundary past this length is a whole
    /// thought for the translator and a readable row for the viewer.
    ///
    /// Measured (TranslationLatencyBenchmarkTests, two AMI meetings plus the
    /// pyannote sample, first 150 s, MADLAD → de on an M-series Mac mini),
    /// delay from a committed clause to its translation, median/p90/max:
    /// off 5.5/16.3/25.6 s on the worst meeting; 90 chars/5 s 0.5/5.2/10.7;
    /// 60/3.5 0.4/5.0/5.9; 60/5 0.35/5.0/6.0; 40/2.5 0.6/4.6/7.5 with shorter,
    /// retried fragments. 60/5 over 60/3.5: same delay on real speech, and a
    /// punctuated sentence of clean speech is no longer cut a word before its
    /// full stop.
    var softCloseChars = 60
    /// ...or spans this much audio, so slow speech is not held either.
    var softCloseSeconds = 5.0
    /// Below this a clause is too short to translate on its own, whatever
    /// the time says ("Mac abspielt" comes back as "Mac plays.").
    static let softCloseMinimumChars = 30

    /// Finished, or run on for so long that waiting costs more than an
    /// awkward break.
    var shouldClose: Bool {
        let ended = lastFinalText.last.map(Self.sentenceTerminators.contains) ?? false
        let length = Self.spokenLength(lastFinalText)
        if ended || length >= Self.maxSentenceChars { return true }
        // Mid-clause punctuation says the thought continues: wait for the next one.
        if endsMidClause { return false }
        if length >= softCloseChars { return true }
        return length >= Self.softCloseMinimumChars && end - start >= softCloseSeconds
    }

    /// Length in Latin-letter terms, so the limits above mean about as much
    /// speech in every script. A Han or kana character carries about what
    /// three Latin letters do, a Hangul syllable two: counted plainly, a
    /// Japanese or Chinese line ran three times as long before it closed,
    /// and a long line is more likely to hold two people (one speaker label
    /// per line).
    static func spokenLength(_ text: String) -> Int {
        var length = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF:
                length += 3
            case 0xAC00...0xD7AF:
                length += 2
            default:
                length += 1
            }
        }
        return length
    }

    /// Punctuation is the ASR endpoint. A pause after a comma or colon is
    /// only acoustic evidence, so the thought stays open.
    var endsMidClause: Bool {
        lastFinalText.last.map(Self.clauseContinuations.contains) ?? false
    }

    /// A new session: nothing carried over.
    mutating func reset() {
        plausibility.reset()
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
        let heard = Self.joinClauses(parts)
        let text = plausibility.screen(heard, at: end)
        plausibility.record(heard, at: end)
        // Nothing but hesitations or implausible runs: nothing to show,
        // translate or record.
        guard !text.isEmpty else {
            parts.removeAll()
            words.removeAll()
            lastVolatileText = ""
            return nil
        }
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

}
