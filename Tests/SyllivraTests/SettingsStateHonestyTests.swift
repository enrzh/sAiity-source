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
    /// The recognition engine is still read from the standard domain, so it
    /// is saved and restored there; everything else runs on a private suite.
    private static func withStoredSettings(showTranslation: Bool, _ body: () -> Void) {
        let defaults = UserDefaults.standard
        let savedEngine = defaults.object(forKey: "asrEngine")
        defer {
            if let savedEngine { defaults.set(savedEngine, forKey: "asrEngine") }
            else { defaults.removeObject(forKey: "asrEngine") }
        }
        defaults.removeObject(forKey: "asrEngine")
        withIsolatedPreferences { _ in
            var style = CaptionStyle()
            style.showTranslation = showTranslation
            CaptionStyle.current = style
            body()
        }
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

    @Test("loading a stored target neither shows the translation nor broadcasts a change")
    func loadingStoredTargetIsQuiet() {
        Self.withStoredSettings(showTranslation: false) {
            Preferences.shared.translateTo = "de"
            let posts = NSLock()
            var postCount = 0
            let observer = NotificationCenter.default.addObserver(
                forName: .syllivraTranslateTargetChanged, object: nil, queue: nil) { _ in
                    posts.withLock { postCount += 1 }
                }
            defer { NotificationCenter.default.removeObserver(observer) }
            let state = AppState()
            #expect(state.translateTo == "de")
            #expect(!state.style.showTranslation)
            #expect(posts.withLock { postCount } == 0)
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
