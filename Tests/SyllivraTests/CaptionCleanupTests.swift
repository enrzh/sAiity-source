import Foundation
import Testing
@testable import Syllivra

@Suite("Caption cleanup")
struct CaptionCleanupTests {
    private func clean(_ text: String, fillers: Bool = true, _ rules: String = "") -> String {
        CaptionCleanup.apply(text, rules: .init(removeFillers: fillers, corrections: CaptionCleanup.parse(rules)))
    }

    @Test func removesEnglishFillers() {
        #expect(clean("So, uh, we start at nine.") == "So, we start at nine.")
        #expect(clean("Uh, so we start.") == "So we start.")
        #expect(clean("We go, uh.") == "We go.")
        #expect(clean("I think, um, that it works.") == "I think, that it works.")
        #expect(clean("I was ummm thinking") == "I was thinking")
        #expect(clean("Erm... right.") == "Right.")
    }

    @Test func removesGermanFillersButKeepsTheWordUm() {
        #expect(clean("Ähm, wir treffen uns um neun Uhr.") == "Wir treffen uns um neun Uhr.")
        #expect(clean("Das ist äh wichtig") == "Das ist wichtig")
        #expect(clean("Es geht um die Frage") == "Es geht um die Frage")
        #expect(clean("Worum geht es") == "Worum geht es")
    }

    @Test func keepsWordsThatContainFillers() {
        let text = "Uhr, Ähnlich, Humm-Box, Uh-oh, Hummel, Ehmann, Mhmm-Laden"
        #expect(clean(text) == text)
    }

    @Test func removesChineseAndJapaneseFillers() {
        #expect(clean("嗯，我们开始吧。") == "我们开始吧。")
        #expect(clean("我们呃开始") == "我们开始")
        #expect(clean("えーと、明日は休みです") == "明日は休みです")
    }

    @Test func onlyFillersBecomesEmpty() {
        #expect(clean("Uh, um...") == "")
        #expect(clean("嗯") == "")
    }

    @Test func offLeavesTextAlone() {
        #expect(clean("So, uh, we start.", fillers: false) == "So, uh, we start.")
    }

    @Test func parsesRules() {
        let rules = CaptionCleanup.parse("""
        # names
        cloud code → Claude Code
        sillivra -> Syllivra

        no arrow here
        same → same
        hex => Hex
        Hex => HEX
        """)
        #expect(rules == [
            .init(heard: "cloud code", shown: "Claude Code"),
            .init(heard: "sillivra", shown: "Syllivra"),
            .init(heard: "Hex", shown: "HEX"),
        ])
    }

    @Test func appliesCorrectionsOnWholeWordsCaseInsensitively() {
        let rules = "cloud code → Claude Code\ncloud → Claude\nkubernetis → Kubernetes"
        #expect(clean("I use Cloud Code with cloud and kubernetis.", fillers: false, rules)
            == "I use Claude Code with Claude and Kubernetes.")
        #expect(clean("cloudy weather", fillers: false, rules) == "cloudy weather")
    }

    @Test func appliesCorrectionsInsideSpacelessScripts() {
        #expect(clean("我们用克劳德写代码", fillers: false, "克劳德 → Claude") == "我们用Claude写代码")
    }

    @Test func replacementIsLiteral() {
        #expect(clean("price is cheap", fillers: false, "cheap → $5 \\1") == "price is $5 \\1")
    }

    @Test func assemblerSkipsAFillerOnlySentence() {
        let prefs = Preferences(defaults: UserDefaults(suiteName: "CaptionCleanupTests.\(UUID())")!)
        Preferences.$scoped.withValue(prefs) {
            var sentence = SentenceAssembler()
            sentence.appendFinal("Uh,", chunk: TranscriptChunk(text: "Uh,", isFinal: true, start: 0, end: 1))
            sentence.appendFinal("um...", chunk: TranscriptChunk(text: "um...", isFinal: true, start: 1, end: 2))
            let closed = sentence.close()
            #expect(closed.map { $0.text } == nil)
            #expect(sentence.isEmpty)
        }
    }

    @Test func assemblerAppliesStoredCorrections() {
        let prefs = Preferences(defaults: UserDefaults(suiteName: "CaptionCleanupTests.\(UUID())")!)
        prefs.captionCorrections = "sillivra → Syllivra"
        Preferences.$scoped.withValue(prefs) {
            var sentence = SentenceAssembler()
            sentence.appendFinal("Uh, sillivra shows", chunk: TranscriptChunk(text: "x", isFinal: true, start: 0, end: 1))
            #expect(sentence.displayText(volatile: "captions") == "Syllivra shows captions")
        }
    }
}
