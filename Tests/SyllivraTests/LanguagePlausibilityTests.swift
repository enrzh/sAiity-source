import Foundation
import Testing
@testable import Syllivra

@Suite("Language plausibility")
struct LanguagePlausibilityTests {
    private func japanese() -> LanguagePlausibility {
        var guardrail = LanguagePlausibility()
        guardrail.sessionLanguage = "ja"
        return guardrail
    }

    @Test func dropsAShortRunInANewScript() {
        let guardrail = japanese()
        #expect(guardrail.screen("Мы начинаем встречу 実際に大学に進学しやすくなります", at: 10) == "実際に大学に進学しやすくなります")
        #expect(guardrail.screen("Kai kaiken takia puijaa kos に入学することで", at: 10) == "に入学することで")
    }

    @Test func keepsNamesLoanwordsAndEnglish() {
        let guardrail = japanese()
        #expect(guardrail.screen("新しいiPhoneとZoomを使います", at: 1) == "新しいiPhoneとZoomを使います")
        #expect(guardrail.screen("so we start the meeting now 会議を始めます", at: 1)
            == "so we start the meeting now 会議を始めます")
    }

    @Test func aLongRunIsARealSwitch() {
        let guardrail = japanese()
        let russian = "Сегодня мы обсудим новый проект и сроки его запуска"
        #expect(guardrail.screen(russian, at: 1) == russian)
    }

    @Test func theFirstWholeLineInANewLanguageShows() {
        var guardrail = japanese()
        let first = "Мы начинаем встречу"
        #expect(guardrail.screen(first, at: 5) == first)
        guardrail.record(first, at: 5)
        // Now heard: Russian in a Japanese line shows too, much later.
        #expect(guardrail.screen("Да, конечно 会議を始めます", at: 200) == "Да, конечно 会議を始めます")
    }

    @Test func aSecondGluedRunSoonAfterConfirms() {
        var guardrail = japanese()
        let first = "Мы начинаем встречу 会議"
        #expect(guardrail.screen(first, at: 5) == "会議")
        guardrail.record(first, at: 5)
        #expect(guardrail.screen("Хорошо, давайте 会議", at: 20) == "Хорошо, давайте 会議")
    }

    @Test func aLoneGluedRunLongAgoDoesNotConfirm() {
        var guardrail = japanese()
        guardrail.record("Мы начинаем встречу 会議", at: 5)
        #expect(guardrail.screen("Хорошо, давайте 会議", at: 100) == "会議")
    }

    @Test func nothingIsJudgedBeforeTheSessionSettles() {
        let guardrail = LanguagePlausibility()
        #expect(guardrail.screen("Мы начинаем встречу 会議", at: 1) == "Мы начинаем встречу 会議")
    }

    @Test func sameScriptIsLeftToTheAudio() {
        var guardrail = LanguagePlausibility()
        guardrail.sessionLanguage = "de"
        #expect(guardrail.screen("Hyvää huomenta kaikille, wir fangen an", at: 1) == "Hyvää huomenta kaikille, wir fangen an")
    }

    @Test func assemblerScreensDisplayAndClosedSentence() {
        let prefs = Preferences(defaults: UserDefaults(suiteName: "LanguagePlausibilityTests.\(UUID())")!)
        Preferences.$scoped.withValue(prefs) {
            var sentence = SentenceAssembler()
            sentence.plausibility.sessionLanguage = "ja"
            sentence.appendFinal("Мы начинаем встречу", chunk: TranscriptChunk(text: "x", isFinal: true, start: 0, end: 2))
            sentence.appendFinal("会議を始めます", chunk: TranscriptChunk(text: "x", isFinal: true, start: 2, end: 4))
            #expect(sentence.displayText == "会議を始めます")
            let closed = sentence.close()
            #expect(closed?.text == "会議を始めます")
        }
    }
}

@Suite("Sentence closing across scripts")
struct SentenceClosingScriptTests {
    @Test func spokenLengthWeighsDenseScripts() {
        #expect(SentenceAssembler.spokenLength("hello") == 5)
        #expect(SentenceAssembler.spokenLength("会議を始めます") == 21)
        #expect(SentenceAssembler.spokenLength("회의를") == 6)
    }

    @Test func japaneseClosesAtAboutTheSameSpeechAsEnglish() {
        let prefs = Preferences(defaults: UserDefaults(suiteName: "SentenceClosingScriptTests.\(UUID())")!)
        Preferences.$scoped.withValue(prefs) {
            var sentence = SentenceAssembler()
            // 20 characters: about 60 Latin letters of speech, no punctuation.
            sentence.appendFinal("今日は東京で大きな会議があり参加者は全員熱心", chunk: TranscriptChunk(text: "x", isFinal: true, start: 0, end: 4))
            #expect(sentence.shouldClose)
        }
    }

    @Test func arabicAndDevanagariFullStopsEndTheSentence() {
        #expect(SentenceAssembler.sentenceTerminators.contains("؟"))
        #expect(SentenceAssembler.sentenceTerminators.contains("।"))
        #expect(SentenceAssembler.clauseContinuations.contains("،"))
    }
}
