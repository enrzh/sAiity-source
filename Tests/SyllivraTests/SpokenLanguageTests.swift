import Foundation
import Testing
@testable import Syllivra

@Suite("Spoken language")
struct SpokenLanguageTests {
    private func preferences() -> Preferences {
        Preferences(defaults: UserDefaults(suiteName: "SpokenLanguageTests.\(UUID())")!)
    }

    @Test func spokenLanguageIsOptional() {
        let prefs = preferences()
        #expect(prefs.spokenLanguage == nil)
        prefs.spokenLanguage = "ja"
        #expect(prefs.spokenLanguage == "ja")
        // Chosen when other recognizers were on offer: back to automatic.
        prefs.spokenLanguage = "th"
        #expect(prefs.spokenLanguage == nil)
        prefs.spokenLanguage = nil
        #expect(prefs.spokenLanguage == nil)
    }

    @Test func builtInPromptsUseTheModelsCodes() {
        #expect(BuiltInLanguages.codes.count == 27)
        #expect(BuiltInLanguages.prompt(for: "ja") == "ja-JP")
        #expect(BuiltInLanguages.prompt(for: "zh-Hant") == "zh-CN")
        #expect(BuiltInLanguages.prompt(for: "de") == "de")
        #expect(BuiltInLanguages.prompt(for: nil) == nil)
        #expect(BuiltInLanguages.prompt(for: "th") == nil)
        #expect(!BuiltInLanguages.covers("he"))
    }

    @Test func detectorCountsHanAndKanaAsWords() {
        #expect(LanguageDetector.weight(of: "日本語です") == 15)
        #expect(LanguageDetector.weight(of: "abc") == 3)
        // Three short Japanese lines settle it (two agreeing readings), where
        // counting characters needed some 60 of them, four or five lines.
        var detector = LanguageDetector()
        _ = detector.add("今日は東京で会議がありました。")
        _ = detector.add("参加者は熱心に議論しました。")
        let third = detector.add("次回は来週の月曜日です。")
        #expect(third == "ja")
    }

    @Test func understoodLanguagesToggleAndOfferOnlyWhatIsLeft() {
        #expect(TranslationPane.toggled([], "en") == ["en"])
        #expect(TranslationPane.toggled(["en"], "de") == ["en", "de"])
        #expect(TranslationPane.toggled(["en", "de"], "en") == ["de"])
        let offered = TranslationPane.understoodCandidates(target: "de-DE", understood: ["en"])
        #expect(!offered.contains("en") && !offered.contains("de"))
        #expect(offered.contains("fr"))
        #expect(TranslationPane.understoodCandidates(target: nil, understood: []).contains("de"))
    }
}
