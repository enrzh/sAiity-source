import Foundation
import Testing
@testable import Syllivra

@Suite("Recognition engine and spoken language")
struct RecognitionEngineTests {
    private func preferences() -> Preferences {
        Preferences(defaults: UserDefaults(suiteName: "RecognitionEngineTests.\(UUID())")!)
    }

    @Test func engineDefaultsToAutoAndCarriesTheOldHexSwitchOver() {
        let fresh = preferences()
        #expect(fresh.recognitionEngine == .auto)
        let off = preferences()
        off.defaults.set(false, forKey: "useHexRecognition")
        #expect(off.recognitionEngine == .builtIn)
        #expect(!off.useHexRecognition)
        off.recognitionEngine = .hex
        #expect(off.recognitionEngine == .hex)
        #expect(off.useHexRecognition)
    }

    @Test func spokenLanguageIsOptional() {
        let prefs = preferences()
        #expect(prefs.spokenLanguage == nil)
        prefs.spokenLanguage = "ja"
        #expect(prefs.spokenLanguage == "ja")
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

    @Test func suggestionsPreferALiveModelThenTheBestDelayedOne() {
        #expect(HexModel.suggestions(for: "en").map(\.name) == ["Parakeet Unified English", "Cohere Transcribe 2"])
        #expect(HexModel.suggestions(for: "ja").map(\.name) == ["Nemotron 3.5 ASR", "Cohere Transcribe 2"])
        #expect(HexModel.suggestions(for: "ru").map(\.name) == ["Nemotron 3.5 ASR", "Parakeet v3"])
        #expect(HexModel.suggestions(for: "th").map(\.name) == ["Qwen3-ASR 1.7B"])
        #expect(HexModel.suggestions(for: "he").map(\.name) == ["ivrit.ai Whisper large-v3-turbo"])
        #expect(HexModel.suggestions(for: "sw").map(\.name) == ["Whisper large-v3-turbo"])
        #expect(HexModel.suggestions(for: nil).map(\.name) == ["Nemotron 3.5 ASR"])
    }

    @Test func streamModelIdsGetNames() {
        #expect(HexModel.displayName(for: "nemotron_3_5_asr") == "Nemotron 3.5 ASR")
        #expect(HexModel.displayName(for: "some_new_model") == "some_new_model")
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

    @Test func settingsExplainAnUncoveredLanguage() {
        let text = CaptionsPane.languageDescription("he", engine: .auto)
        #expect(text.contains("ivrit.ai"))
        #expect(CaptionsPane.languageWarns("he"))
        #expect(!CaptionsPane.languageWarns("ja"))
        #expect(!CaptionsPane.languageWarns(nil))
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
