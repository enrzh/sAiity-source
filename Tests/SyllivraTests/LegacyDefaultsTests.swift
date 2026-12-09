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
        let kept = ["dictationVocabulary", "dictationCorrections", "asrEngine", "translationEngine",
                    NemotronEngine.captionTierKey, "assetLoadFailures"]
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

    @Test("the cleanup never names a key the app still stores")
    func neverRemovesLiveKeys() {
        let live: Set = [Preferences.Key.vocabulary, Preferences.Key.vocabularyCorrections, "AppleSymbolicHotKeys"]
        #expect(live.isDisjoint(with: LegacyDefaults.removedKeys))
        #expect(Set(LegacyDefaults.removedKeys).count == LegacyDefaults.removedKeys.count)
    }
}
