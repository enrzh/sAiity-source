import Testing

@testable import Syllivra

/// Unpunctuated speech must not hold its translation until a pause that a
/// meeting or a video rarely leaves.
@Suite struct SentenceSoftCloseTests {
    private func assembler(_ clauses: [(String, Double, Double)]) -> SentenceAssembler {
        var s = SentenceAssembler()
        for (text, start, end) in clauses {
            s.appendFinal(text, chunk: TranscriptChunk(text: text, isFinal: true, start: start, end: end))
        }
        return s
    }

    @Test("A long unpunctuated clause closes the sentence")
    func longClauseCloses() {
        let s = assembler([("and then we looked at the remote control design for the whole team", 0, 2)])
        #expect(s.lastFinalText.count >= s.softCloseChars)
        #expect(s.shouldClose)
    }

    @Test("A short clause waits for more words, then closes once it has run long enough")
    func shortClauseWaitsThenTimeCloses() {
        #expect(!assembler([("so why don't we look at it", 0, 1.5)]).shouldClose)
        let held = assembler([("so why don't we look at the", 0, 1.5), ("plan", 1.5, 2)])
        #expect(!held.shouldClose)
        let ran = assembler([("so why don't we look at the", 0, 1.5), ("plan today", 1.5, 1.5 + held.softCloseSeconds)])
        #expect(ran.shouldClose)
    }

    @Test("Too little text never closes on time alone")
    func fragmentNeverTimeCloses() {
        #expect(!assembler([("Mac abspielt", 0, 30)]).shouldClose)
    }

    @Test("Mid-clause punctuation keeps the thought open below the hard cap")
    func commaKeepsOpen() {
        let s = assembler([("Untertitel für alles, was der Mac abspielt, direkt auf dem Gerät und ohne Konto,", 0, 9)])
        #expect(s.lastFinalText.count < SentenceAssembler.maxSentenceChars)
        #expect(!s.shouldClose)
    }

    @Test("Sentence punctuation still closes at once")
    func terminatorCloses() {
        #expect(assembler([("Ja.", 0, 0.4)]).shouldClose)
    }
}
