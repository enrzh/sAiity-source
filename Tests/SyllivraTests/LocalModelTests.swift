import Foundation
import Testing

@testable import Syllivra

@MainActor
struct LocalModelTests {

    @Test("Engine selections start empty and round-trip through defaults")
    func engineSelectionsAreOptional() {
        let asr = UserDefaults.standard.string(forKey: "asrEngine")
        let mt = UserDefaults.standard.string(forKey: "translationEngine")
        defer {
            UserDefaults.standard.set(asr, forKey: "asrEngine")
            UserDefaults.standard.set(mt, forKey: "translationEngine")
        }

        UserDefaults.standard.removeObject(forKey: "asrEngine")
        UserDefaults.standard.removeObject(forKey: "translationEngine")
        #expect(ASREngine.selected == nil)
        #expect(TranslationEngine.selected == nil)
        // `effective` still answers, so the pipeline types stay non-optional —
        // it is never consulted before start() has checked `selected`.
        #expect(ASREngine.effective == ASREngine.recommended)
        #expect(TranslationEngine.effective == TranslationEngine.recommended)

        #expect(ASREngine.allCases == [.nemotron])
        #expect(ASREngine.userSelectableCases == [.nemotron])
        #expect(ASREngine.recommended == .nemotron)
        // Raw values of removed engines read as nothing chosen, not as a
        // substitute and not as a crash.
        for legacy in ["qwen06", "qwen17", "granite", "whisperTurbo", "parakeetEou"] {
            UserDefaults.standard.set(legacy, forKey: "asrEngine")
            #expect(ASREngine.selected == nil, "\(legacy) must read as unset")
            #expect(ASREngine.effective == .nemotron)
        }
        ASREngine.selected = nil
        #expect(UserDefaults.standard.string(forKey: "asrEngine") == nil)

        // An unrecognised stored value reads as unset rather than as a
        // substitute, which is what makes removing an enum case safe.
        UserDefaults.standard.set("whisper-that-no-longer-exists", forKey: "asrEngine")
        #expect(ASREngine.selected == nil)

        #expect(TranslationEngine.allCases == [.madlad])
        #expect(TranslationEngine.userSelectableCases == [.madlad])
        #expect(TranslationEngine.recommended == .madlad)
        #expect(TranslationEngine.visibleSelection(nil) == nil)
        for legacy in ["hyMT2", "translateGemma", "qwen"] {
            UserDefaults.standard.set(legacy, forKey: "translationEngine")
            #expect(TranslationEngine.selected == nil, "\(legacy) must read as unset")
            #expect(TranslationEngine.effective == .madlad)
        }
        TranslationEngine.selected = .madlad
        #expect(UserDefaults.standard.string(forKey: "translationEngine") == "madlad")
        TranslationEngine.selected = nil
        #expect(UserDefaults.standard.string(forKey: "translationEngine") == nil)
    }

    @Test("only the selected Nemotron tier and translator count as in use")
    func selectedTierAndTranslatorAreInUse() {
        let keys = ["asrEngine", "translationEngine", NemotronEngine.captionTierKey]
        let snapshot = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer {
            snapshot.forEach { key, value in
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        UserDefaults.standard.set(ASREngine.nemotron.rawValue, forKey: "asrEngine")
        UserDefaults.standard.set(1120, forKey: NemotronEngine.captionTierKey)
        #expect(AssetUse.whenNemotronTier(chunkMs: 1120).isSelected, "the tier captions run is not reported as in use")
        // The other tier is just bytes that can be deleted freely.
        #expect(!AssetUse.whenNemotronTier(chunkMs: NemotronEngine.chunkMs).isSelected)
        // No explicit tier: the resolved default tier is the one in use.
        UserDefaults.standard.removeObject(forKey: NemotronEngine.captionTierKey)
        let resolved = NemotronEngine.selectedChunkMs
        let other = resolved == 1120 ? NemotronEngine.chunkMs : 1120
        #expect(AssetUse.whenNemotronTier(chunkMs: resolved).isSelected)
        #expect(!AssetUse.whenNemotronTier(chunkMs: other).isSelected)
        // A tier no surface names is free to delete.
        #expect(!AssetUse.whenNemotronTier(chunkMs: 480).isSelected)
        // Without a selected engine no tier is in use.
        ASREngine.selected = nil
        #expect(!AssetUse.whenNemotronTier(chunkMs: NemotronEngine.chunkMs).isSelected)

        TranslationEngine.selected = nil
        #expect(!AssetUse.whenTranslator(.madlad).isSelected)
        TranslationEngine.selected = .madlad
        #expect(AssetUse.whenTranslator(.madlad).isSelected)
    }

    @Test("Nothing is badged in use before it is downloaded")
    func nothingClaimsToBeInUseWhenEmpty() {
        // "Nothing chosen" has to mean the engine and its Nemotron tier. Clearing
        // only `asrEngine` left a machine that had picked a tier still looking
        // "in use" to this test, which is not a fresh install at all.
        let keys = ["asrEngine", "translationEngine", NemotronEngine.captionTierKey]
        let snapshot = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer {
            snapshot.forEach { key, value in
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        for k in keys {
            UserDefaults.standard.removeObject(forKey: k)
        }
        // Every registry row, not a sample: the fresh-install lie was two rows
        // badged "in use" beside their own "634 MB to download" line.
        for a in ModelRegistry.snapshot() {
            #expect(!a.asset.use.isSelected,
                    "\(a.asset.id) claims to be selected with nothing chosen")
        }
        // And something is still suggested, or the user is told nothing at all.
        #expect(ModelRegistry.snapshot().contains { $0.asset.recommended })
    }
}

@Suite struct ModelWordingTests {
    @Test("model names, summaries and titles shown on primary screens carry no model jargon")
    func noJargonInPrimaryText() {
        let shown = [ASREngine.nemotron.displayName, ASREngine.nemotron.summary,
                     TranslationEngine.madlad.displayName, TranslationEngine.madlad.summary]
            + (ASREngine.nemotron.assetDescriptors + TranslationEngine.madlad.assetDescriptors)
                .flatMap { [$0.title, $0.detail] }
        for text in shown {
            for jargon in ["Nemotron", "MADLAD", "tier", "chunk", "backend", "encoder"] {
                #expect(!text.localizedCaseInsensitiveContains(jargon), "\(text) says \(jargon)")
            }
        }
    }
}
