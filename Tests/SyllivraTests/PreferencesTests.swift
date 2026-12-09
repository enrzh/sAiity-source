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

    @Test("a test override never reaches the standard instance")
    func overrideIsTaskLocal() {
        withIsolatedPreferences { preferences in
            #expect(Preferences.shared === preferences)
            #expect(Preferences.standard !== preferences)
        }
        #expect(Preferences.shared === Preferences.standard)
    }
}
