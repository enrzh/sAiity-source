import Foundation
import Testing

@testable import Syllivra

@MainActor
struct LocalModelTests {

    @Test("Nothing is badged in use before it is downloaded")
    func nothingClaimsToBeInUseWhenEmpty() {
        withIsolatedPreferences { preferences in
            // Speaker labels off is "nothing chosen" for that row. The speech
            // and translation models count as in use only with their files,
            // so even a translation target set does not badge them.
            preferences.translateTo = "de"
            preferences.captionIdentifySpeakers = false
            for a in ModelRegistry.snapshot() where !a.isInstalled {
                #expect(!a.asset.isInUse(), "\(a.asset.id) claims to be in use without its files")
            }
            // And something is still suggested, or the user is told nothing at all.
            #expect(ModelRegistry.snapshot().contains { $0.asset.recommended })
        }
    }

    @Test("The speech model is in use exactly when it is installed; translation when a target is set too")
    func inUseFollowsTheFiles() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("syllivra-inuse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(!SpeechModel.asset(base: base).isInUse())
        let dir = SpeechModel.directory(base: base)
        for name in SpeechModel.requiredRuntimeFiles + [SpeechModel.completionMarker] {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        #expect(SpeechModel.asset(base: base).isInUse())
        withIsolatedPreferences { preferences in
            preferences.translateTo = nil
            #expect(!TranslationModel.asset.isInUse(), "translation off: the model is not in use")
        }
    }
}

@Suite struct ModelWordingTests {
    @Test("model names, summaries and titles shown on primary screens carry no model jargon")
    func noJargonInPrimaryText() {
        let shown = [SpeechModel.title, SpeechModel.summary,
                     TranslationModel.title, TranslationModel.summary]
            + [SpeechModel.asset(), TranslationModel.asset].flatMap { [$0.title, $0.detail] }
        for text in shown {
            for jargon in ["Nemotron", "MADLAD", "tier", "chunk", "backend", "encoder"] {
                #expect(!text.localizedCaseInsensitiveContains(jargon), "\(text) says \(jargon)")
            }
        }
    }
}
