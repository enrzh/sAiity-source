import Foundation
import Testing

@testable import Syllivra

@Suite struct LegacyDefaultsTests {
    @Test("legacy preferences are removed once, and live preferences are kept")
    func removesLegacyKeysOnce() throws {
        let suite = "syllivra.LegacyDefaultsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for key in LegacyDefaults.removedKeys { defaults.set("old", forKey: key) }
        let kept = ["assetLoadFailures",
                    Preferences.Key.saveTranscript, Preferences.Key.translateTo]
        for key in kept { defaults.set("live", forKey: key) }

        LegacyDefaults.removeIfNeeded(from: defaults)
        for key in LegacyDefaults.removedKeys {
            #expect(defaults.object(forKey: key) == nil, "\(key) survived the cleanup")
        }
        for key in kept {
            #expect(defaults.string(forKey: key) == "live", "\(key) was removed")
        }
        #expect(defaults.integer(forKey: LegacyDefaults.versionKey) == LegacyDefaults.version)

        // Runs once: a later launch leaves whatever is there alone.
        defaults.set("again", forKey: "dictationEnabled")
        LegacyDefaults.removeIfNeeded(from: defaults)
        #expect(defaults.string(forKey: "dictationEnabled") == "again")
    }

    @Test("an install that ran the version-1 cleanup drops the engine, tier and policy keys once")
    func versionTwoRunsAfterVersionOne() throws {
        let suite = "syllivra.LegacyDefaultsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(1, forKey: LegacyDefaults.versionKey)
        let dead = ["asrEngine", "translationEngine", "nemotronChunkMs",
                    "captionsASRRTF.1120", "captionsASRRTF.2240", "captionsASROverloaded"]
        for key in dead { defaults.set("old", forKey: key) }
        defaults.set("live", forKey: Preferences.Key.saveTranscript)
        LegacyDefaults.removeIfNeeded(from: defaults)
        for key in dead { #expect(defaults.object(forKey: key) == nil, "\(key) survived") }
        #expect(defaults.string(forKey: Preferences.Key.saveTranscript) == "live")
        #expect(defaults.integer(forKey: LegacyDefaults.versionKey) == LegacyDefaults.version)
    }

    @Test("an install that ran the version-2 cleanup drops the unwritten recent targets once")
    func versionThreeRunsAfterVersionTwo() throws {
        let suite = "syllivra.LegacyDefaultsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(2, forKey: LegacyDefaults.versionKey)
        defaults.set(["fr", "ja"], forKey: "recentTranslateTargets")
        defaults.set("de", forKey: Preferences.Key.translateTo)
        LegacyDefaults.removeIfNeeded(from: defaults)
        #expect(defaults.object(forKey: "recentTranslateTargets") == nil)
        #expect(defaults.string(forKey: Preferences.Key.translateTo) == "de")
        #expect(defaults.integer(forKey: LegacyDefaults.versionKey) == LegacyDefaults.version)
    }

    /// Settings of the features removed to keep the app to live subtitles.
    static let removedFeatureKeys = [
        "captionIdentifySpeakers", "speakerLabelsEnabled",
        "includeMicrophone",
        "dictationVocabulary", "dictationCorrections",
        "saiityRecentRuntimeFailures", "saiityRecentRuntimeTimings",
        "captureAppBundleID", "translationTiming", "speechGapEnabled", "speechGapHoldMs",
        "suppressMoveToApplications", "permissionAsked.microphone",
    ]

    @Test("an install that ran the version-3 cleanup drops the removed features' settings once")
    func versionFourRunsAfterVersionThree() throws {
        let suite = "syllivra.LegacyDefaultsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(3, forKey: LegacyDefaults.versionKey)
        for key in Self.removedFeatureKeys { defaults.set(true, forKey: key) }
        defaults.set("de", forKey: Preferences.Key.translateTo)
        defaults.set(true, forKey: Preferences.Key.announceCaptions)
        LegacyDefaults.removeIfNeeded(from: defaults)
        for key in Self.removedFeatureKeys {
            #expect(defaults.object(forKey: key) == nil, "\(key) survived")
            #expect(LegacyDefaults.removedKeys.contains(key))
        }
        #expect(defaults.string(forKey: Preferences.Key.translateTo) == "de")
        #expect(defaults.bool(forKey: Preferences.Key.announceCaptions))
        #expect(defaults.integer(forKey: LegacyDefaults.versionKey) == 4)

        // Once: a key written again after the cleanup stays.
        defaults.set(true, forKey: Self.removedFeatureKeys[0])
        LegacyDefaults.removeIfNeeded(from: defaults)
        #expect(defaults.object(forKey: Self.removedFeatureKeys[0]) != nil)
    }

    @Test("the cleanup never names a key the app still stores")
    func neverRemovesLiveKeys() {
        let live: Set = ["AppleSymbolicHotKeys", Preferences.Key.announceCaptions, Preferences.Key.captionStyle,
                         Preferences.Key.saveTranscript, Preferences.Key.translateTo,
                         Preferences.Key.permissionAsked(.screenRecording)]
        #expect(live.isDisjoint(with: LegacyDefaults.removedKeys))
        #expect(Set(LegacyDefaults.removedKeys).count == LegacyDefaults.removedKeys.count)
    }
}
