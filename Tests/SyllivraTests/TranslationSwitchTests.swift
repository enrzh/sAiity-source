import Foundation
import Testing

@testable import Syllivra

// AppState.translateTo posts the target change that a launched AppDelegate
// (SettingsWiringTests) applies to its pipeline. In the shared serial
// namespace, so a post from here can never reach one of those pipelines.
extension SavedTranscriptOperationTests {
@MainActor
@Suite(.serialized) struct TranslationSwitchTests {
    /// Runs on a private preferences suite.
    private static func withStoredSettings(showTranslation: Bool, _ body: () -> Void) {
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
}
