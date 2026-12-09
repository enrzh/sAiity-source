import Foundation
import Testing

@testable import Syllivra

@Suite(.serialized) struct ASRAdaptivePolicyTests {
    @Test("adaptive policy prefers fast tier after a healthy measurement")
    func healthyFastTier() {
        #expect(ASRAdaptivePolicy.choose(
            preferred: 2240,
            available: [1120, 2240],
            installed: [1120, 2240],
            measuredRTF: [1120: 0.42]) == 1120)
    }

    @Test("adaptive policy falls back when fast tier cannot keep up")
    func slowFastTier() {
        #expect(ASRAdaptivePolicy.choose(
            preferred: 1120,
            available: [1120, 2240],
            installed: [1120, 2240],
            measuredRTF: [1120: 1.2]) == 2240)
    }

    @Test("adaptive policy never selects a model that is not installed")
    func installedOnly() {
        #expect(ASRAdaptivePolicy.choose(
            preferred: 2240,
            available: [1120, 2240],
            installed: [2240],
            measuredRTF: [1120: 0.2]) == 2240)
    }

    @Test("adaptive policy uses the only installed tier")
    func onlyInstalledTier() {
        #expect(ASRAdaptivePolicy.choose(
            preferred: 2240,
            available: [1120, 2240],
            installed: [1120],
            measuredRTF: [2240: 0.2]) == 1120)
    }

    @Test("captions prefer the installed fast tier before a measurement exists")
    func captionsPreferFastWithoutMeasurement() {
        #expect(ASRAdaptivePolicy.chooseRuntimeTier(
            preferred: 2240,
            available: [1120, 2240],
            installed: [1120, 2240],
            scope: .captions) == 1120)
    }

    @Test("caption overloads keep the next automatic session on the fast tier")
    func overloadForcesFastTier() {
        let defaults = UserDefaults.standard
        let key = "captionsASROverloaded"
        let old = defaults.object(forKey: key)
        defer {
            if let old { defaults.set(old, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }

        ASRAdaptivePolicy.markOverloaded(scope: .captions)
        #expect(ASRAdaptivePolicy.chooseRuntimeTier(
            preferred: 2240,
            available: [1120, 2240],
            installed: [1120, 2240],
            scope: .captions) == 1120)
    }
}

@Suite struct NemotronDefaultTierTests {
    private func withDefaults(_ body: (UserDefaults) -> Void) throws {
        let suite = "NemotronDefaultTierTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        body(defaults)
    }

    @Test("a fresh install defaults to the 1120 ms tier")
    func nothingInstalled() throws {
        try withDefaults { d in
            #expect(NemotronEngine.resolvedChunkMs(defaults: d, isInstalled: { _ in false }) == 1120)
        }
    }

    @Test("someone with only the 2240 ms tier keeps it, so nothing new downloads")
    func onlyStandardInstalled() throws {
        try withDefaults { d in
            #expect(NemotronEngine.resolvedChunkMs(defaults: d, isInstalled: { $0 == 2240 }) == 2240)
        }
    }

    @Test("with both tiers installed the default is 1120 ms")
    func bothInstalled() throws {
        try withDefaults { d in
            #expect(NemotronEngine.resolvedChunkMs(defaults: d, isInstalled: { _ in true }) == 1120)
        }
    }

    @Test("a stored explicit choice always wins")
    func explicitChoiceWins() throws {
        try withDefaults { d in
            d.set(2240, forKey: NemotronEngine.captionTierKey)
            #expect(NemotronEngine.resolvedChunkMs(defaults: d, isInstalled: { _ in true }) == 2240)
            #expect(NemotronEngine.resolvedChunkMs(defaults: d, isInstalled: { _ in false }) == 2240)
            d.set(1120, forKey: NemotronEngine.captionTierKey)
            #expect(NemotronEngine.resolvedChunkMs(defaults: d, isInstalled: { $0 == 2240 }) == 1120)
        }
    }

    @Test("the recommended speech asset is the default tier")
    func recommendedFollowsDefault() {
        let recommended = ASREngine.nemotron.assetDescriptors.filter(\.recommended).map(\.id)
        #expect(recommended == [AssetID.nemotron(chunkMs: 1120)])
    }
}
