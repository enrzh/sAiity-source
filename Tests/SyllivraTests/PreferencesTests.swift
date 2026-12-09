import Foundation
import Testing

@testable import Syllivra

/// Key names and stored formats are what existing users' preference files
/// contain; these pin them with literals so a rename cannot pass silently.
@Suite struct PreferencesTests {
    @Test("caption toggles use their stored keys; click-through defaults on, explicit off wins")
    func captionToggles() {
        withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            #expect(preferences.captionClickThrough)
            #expect(!preferences.announceCaptions)
            #expect(!preferences.captionIdentifySpeakers)
            defaults.set(false, forKey: "captionClickThrough")
            #expect(!preferences.captionClickThrough)
            preferences.announceCaptions = true
            preferences.captionIdentifySpeakers = true
            #expect(defaults.object(forKey: "announceCaptions") as? Bool == true)
            #expect(defaults.object(forKey: "captionIdentifySpeakers") as? Bool == true)
        }
    }

    @Test("the translation target is a plain string, and off removes the key")
    func translationTarget() {
        withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            #expect(preferences.translateTo == nil)
            preferences.translateTo = "de"
            #expect(defaults.string(forKey: "translateTo") == "de")
            preferences.translateTo = nil
            #expect(defaults.object(forKey: "translateTo") == nil)
            #expect(preferences.recentTranslateTargets.isEmpty)
            defaults.set(["fr", "ja"], forKey: "recentTranslateTargets")
            #expect(preferences.recentTranslateTargets == ["fr", "ja"])
        }
    }

    @Test("a test override never reaches the standard instance")
    func overrideIsTaskLocal() {
        withIsolatedPreferences { preferences in
            #expect(Preferences.shared === preferences)
            #expect(Preferences.standard !== preferences)
        }
        #expect(Preferences.shared === Preferences.standard)
    }
}
