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
            defaults.set(false, forKey: "captionClickThrough")
            #expect(!preferences.captionClickThrough)
            preferences.announceCaptions = true
            #expect(defaults.object(forKey: "announceCaptions") as? Bool == true)
            // Speaker labels default on, under a key the version-4 cleanup never removes.
            #expect(preferences.speakerSeparation)
            preferences.speakerSeparation = false
            #expect(defaults.object(forKey: "speakerSeparation") as? Bool == false)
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
            style.textSize = 41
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

    @Test("bubble placements are JSON per display configuration; the old frame is read once, then removed")
    func captionPlacementStorage() throws {
        try withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            #expect(preferences.captionPlacements.isEmpty)
            // A bubble placed by an earlier version: its window frame and dragged width.
            preferences.captionFrame = NSRect(x: 10, y: 20, width: 308, height: 118)
            preferences.captionUserWidth = 420
            let legacy = try #require(BubblePlacementStore.load(for: "A", from: preferences))
            #expect(legacy.frame == NSRect(x: 14, y: 24, width: 300, height: 110), "the capsule inside the old window")
            #expect(legacy.userWidth == 420 && legacy.userHeight == nil)

            let placement = BubblePlacement(frame: NSRect(x: 1, y: 2, width: 500, height: 160), userHeight: 160)
            BubblePlacementStore.save(placement, for: "A", in: preferences)
            #expect(defaults.object(forKey: "captionFrame") == nil && defaults.object(forKey: "captionUserWidth") == nil)
            #expect(defaults.data(forKey: "captionPlacements") != nil)
            #expect(Preferences(defaults: defaults).captionPlacements["A"] == placement)
            #expect(BubblePlacementStore.load(for: "B", from: preferences) == nil, "another display set has its own")
            BubblePlacementStore.reset(for: "A", in: preferences)
            #expect(defaults.object(forKey: "captionPlacements") == nil)
            defaults.set(Data("not json".utf8), forKey: "captionPlacements")
            #expect(Preferences(defaults: defaults).captionPlacements.isEmpty)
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
            #expect(Onboarding.needsRun)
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
            #expect(preferences.settingsSidebarVisible)
            preferences.settingsSidebarVisible = false
            #expect(defaults.object(forKey: "syllivra.settings.sidebarVisible") as? Bool == false)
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
