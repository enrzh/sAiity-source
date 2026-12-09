import Foundation
import Testing

@testable import Syllivra

@Suite struct SettingsStateHonestyTests {
    @Test("recommended recognition is selected only when its weights are on disk")
    func recommendedRecognitionStaysUnsetUntilInstalled() {
        let missing = SettingsStateHonesty.reconcile(
            recognition: nil,
            recommendedRecognitionInstalled: false)
        #expect(missing.recognition == nil)

        let installed = SettingsStateHonesty.reconcile(
            recognition: nil,
            recommendedRecognitionInstalled: true)
        #expect(installed.recognition == ASREngine.recommended)
    }
}

@MainActor
@Suite(.serialized) struct SettingsStateHonestyAppStateTests {
    private static let keys = ["asrEngine", "translateTo", CaptionStyle.key]

    private static func withStoredSettings(showTranslation: Bool, _ body: () -> Void) {
        let defaults = UserDefaults.standard
        let snapshot = keys.map { ($0, defaults.object(forKey: $0)) }
        let savedStyle = CaptionStyle.current
        defer {
            snapshot.forEach { key, value in
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            CaptionStyle.current = savedStyle
        }
        defaults.removeObject(forKey: "asrEngine")
        defaults.removeObject(forKey: "translateTo")
        var style = CaptionStyle()
        style.showTranslation = showTranslation
        CaptionStyle.current = style
        body()
    }

    @Test("a fresh state without a target leaves the translation switch alone")
    func freshStateKeepsShowTranslation() {
        Self.withStoredSettings(showTranslation: true) {
            let state = AppState()
            if ASREngine.recommended.needsDownload {
                #expect(state.engine == nil)
            } else {
                #expect(state.engine == ASREngine.recommended)
                #expect(ASREngine.selected == ASREngine.recommended)
            }
            #expect(state.style.showTranslation)
            #expect(CaptionStyle.current.showTranslation)
        }
    }

    @Test("choosing a language from Off shows the translation")
    func choosingTargetShowsTranslation() {
        Self.withStoredSettings(showTranslation: false) {
            let state = AppState()
            #expect(!state.style.showTranslation)
            state.translateTo = "de"
            #expect(state.style.showTranslation)
            #expect(CaptionStyle.current.showTranslation)
        }
    }

    @Test("switching between languages keeps a deliberate hide")
    func switchingTargetKeepsHiddenTranslation() {
        Self.withStoredSettings(showTranslation: true) {
            let state = AppState()
            state.translateTo = "de"
            var hidden = state.style
            hidden.showTranslation = false
            state.style = hidden
            state.translateTo = "fr"
            #expect(!state.style.showTranslation)
            #expect(!CaptionStyle.current.showTranslation)
        }
    }
}
