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

    @Test("capture settings keep their keys and defaults")
    func captureSettings() {
        withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            #expect(!preferences.includeMicrophone && preferences.captureAppBundleID == nil)
            #expect(preferences.speechGapEnabled && preferences.speechGapHoldMs == 750)
            #expect(SpeechGap.enabled && SpeechGap.holdMs == 750)
            preferences.includeMicrophone = true
            preferences.captureAppBundleID = "com.example.player"
            preferences.speechGapEnabled = false
            preferences.speechGapHoldMs = 1200
            #expect(defaults.object(forKey: "includeMicrophone") as? Bool == true)
            #expect(defaults.string(forKey: "captureAppBundleID") == "com.example.player")
            #expect(defaults.object(forKey: "speechGapEnabled") as? Bool == false)
            #expect(defaults.object(forKey: "speechGapHoldMs") as? Int == 1200)
            #expect(MicMix.enabled && CaptureScope.appBundleID == "com.example.player")
            #expect(!SpeechGap.enabled && SpeechGap.holdMs == 1200)
            preferences.captureAppBundleID = nil
            #expect(defaults.object(forKey: "captureAppBundleID") == nil)
        }
    }

    @Test("transcript settings keep their keys and defaults")
    func transcriptSettings() {
        withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            #expect(!preferences.saveTranscript && !preferences.recordingNoticeShown)
            #expect(preferences.transcriptRetentionDays == 0 && TranscriptRetention.days == 0)
            preferences.saveTranscript = true
            preferences.recordingNoticeShown = true
            TranscriptRetention.days = 30
            #expect(defaults.object(forKey: "saveTranscript") as? Bool == true)
            #expect(defaults.object(forKey: "recordingNoticeShown") as? Bool == true)
            #expect(defaults.object(forKey: "transcriptRetentionDays") as? Int == 30)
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
