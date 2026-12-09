import AppKit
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

    @Test("the caption style is JSON under captionStyle, cached per instance, and broadcast on change")
    func captionStyleStorage() throws {
        try withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            #expect(preferences.captionStyle == CaptionStyle())
            var style = CaptionStyle()
            style.lineGap = 11
            let posts = NSLock()
            var postCount = 0
            let changes = NotificationCenter.default.addObserver(
                forName: .syllivraCaptionStyleChanged, object: nil, queue: nil) { _ in
                    posts.withLock { postCount += 1 }
                }
            defer { NotificationCenter.default.removeObserver(changes) }
            preferences.captionStyle = style
            #expect(posts.withLock { postCount } >= 1)
            let data = try #require(defaults.data(forKey: "captionStyle"))
            #expect(try JSONDecoder().decode(CaptionStyle.self, from: data) == style)
            #expect(CaptionStyle.current == style)
            defaults.set(Data("not json".utf8), forKey: "captionStyle")
            #expect(Preferences(defaults: defaults).captionStyle == CaptionStyle())
        }
    }

    @Test("the bubble frame is an NSStringFromRect string and the user width a double")
    func captionFrameStorage() {
        withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            #expect(preferences.captionFrame == nil && preferences.captionUserWidth == nil)
            FrameStore.save(NSRect(x: 10, y: 20, width: 300, height: 110), in: preferences)
            #expect(defaults.string(forKey: "captionFrame") == NSStringFromRect(NSRect(x: 10, y: 20, width: 300, height: 110)))
            FrameStore.saveUserWidth(420, in: preferences)
            #expect(defaults.object(forKey: "captionUserWidth") as? Double == 420)
            #expect(FrameStore.loadUserWidth(from: preferences) == 420)
            FrameStore.reset(in: preferences)
            #expect(defaults.object(forKey: "captionFrame") == nil)
            #expect(defaults.object(forKey: "captionUserWidth") == nil)
        }
    }

    @Test("vocabulary keeps its dictation-era keys and formats")
    func vocabularyStorage() throws {
        try withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            #expect(preferences.vocabulary == nil && preferences.vocabularyCorrections.isEmpty)
            CaptionVocabulary.terms = ["Syllivra"]
            CaptionVocabulary.corrections = [.init(heard: "silly vera", replacement: "Syllivra")]
            #expect(defaults.array(forKey: "dictationVocabulary") as? [String] == ["Syllivra"])
            let data = try #require(defaults.data(forKey: "dictationCorrections"))
            #expect(try JSONDecoder().decode([CaptionVocabulary.Correction].self, from: data)
                    == [.init(heard: "silly vera", replacement: "Syllivra")])
        }
    }

    @Test("shortcuts are JSON per action, empty data means none, absent means the default")
    func shortcutStorage() {
        withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            #expect(preferences.shortcut(for: .toggleCaptions) == .none)
            #expect(HotKeyCenter.shortcut(for: .toggleCaptions) == HotKeyCenter.Action.toggleCaptions.defaultShortcut)
            HotKeyCenter.setShortcut(nil, for: .toggleCaptions)
            #expect(defaults.data(forKey: "shortcut.toggleCaptions") == Data())
            #expect(HotKeyCenter.shortcut(for: .toggleCaptions) == nil)
            let custom = Shortcut(keyCode: 3, modifiers: 256)
            HotKeyCenter.setShortcut(custom, for: .copyLastLine)
            #expect(defaults.data(forKey: "shortcut.copyLastLine")
                .flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) } == custom)
            #expect(HotKeyCenter.shortcut(for: .copyLastLine) == custom)
        }
    }

    @Test("load failures are a string dictionary under assetLoadFailures")
    func loadFailureStorage() {
        withIsolatedPreferences { preferences in
            #expect(LoadHealth.all.isEmpty)
            preferences.assetLoadFailures = ["asset": "reason"]
            #expect(preferences.defaults.dictionary(forKey: "assetLoadFailures") as? [String: String] == ["asset": "reason"])
            #expect(LoadHealth.reason(for: "asset") == "reason")
            LoadHealth.clear("asset")
            #expect(LoadHealth.all.isEmpty)
        }
    }

    @Test("setup, permission, move and window state keep their keys")
    func appStateStorage() {
        withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            #expect(Onboarding.needsRun || TestHooks.forceOnboarding)
            Onboarding.dismiss()
            #expect(defaults.object(forKey: "onboardingDismissedVersion") as? Int == Onboarding.currentVersion)
            preferences.onboardingResumeStep = "working"
            #expect(defaults.string(forKey: "onboardingResumeStep") == "working")
            Onboarding.complete()
            #expect(defaults.object(forKey: "onboardingCompletedVersion") as? Int == Onboarding.currentVersion)
            #expect(defaults.object(forKey: "onboardingResumeStep") == nil)
            Onboarding.reset()
            #expect(defaults.object(forKey: "onboardingCompletedVersion") == nil)
            #expect(defaults.object(forKey: "onboardingDismissedVersion") == nil)

            preferences.setPermissionAsked(.screenRecording)
            #expect(defaults.bool(forKey: "permissionAsked.screenRecording"))
            preferences.suppressMoveToApplications = true
            #expect(defaults.bool(forKey: "suppressMoveToApplications"))
            #expect(preferences.settingsSidebarVisible)
            preferences.settingsSidebarVisible = false
            #expect(defaults.object(forKey: "syllivra.settings.sidebarVisible") as? Bool == false)
            defaults.set(true, forKey: "speakerLabelsEnabled")
            preferences.removeRetiredSpeakerLabelsPreference()
            #expect(defaults.object(forKey: "speakerLabelsEnabled") == nil)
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
