import Foundation
import Testing

@testable import sAiity

@Suite struct SettingsStateHonestyTests {
    @Test("Multilingual recognition never promises arbitrary source codes")
    func multilingualCoverageIsNotUniversal() {
        for engine in ASREngine.allCases {
            for code in ["xx-YY", "zz", "", "auto"] {
                #expect(!engine.canHear(code), "\(engine) must not declare source coverage for \(code)")
            }
        }
    }

    @Test("Automatic recognition stays Auto independently of exposed audio language evidence")
    func automaticModeDoesNotPromiseAudioTag() {
        for engine in [ASREngine.qwen06, .qwen17] {
            #expect(SettingsStateHonesty.languageLabel(for: engine) == "Auto")
            #expect(!engine.identifiesLanguageFromAudio,
                    "Qwen adapter returns nil from detectedLanguage(), so no audio tag is exposed")
        }
        #expect(ASREngine.nemotron.identifiesLanguageFromAudio)
        #expect(!ASREngine.parakeetEou.identifiesLanguageFromAudio)
    }

    @Test("recommended recognition is selected only when its weights are on disk")
    func recommendedRecognitionStaysUnsetUntilInstalled() {
        let missing = SettingsStateHonesty.reconcile(
            recognition: nil,
            recommendedRecognitionInstalled: false,
            showCaptionTranslation: false,
            captionTarget: nil)
        #expect(missing.recognition == nil)

        let installed = SettingsStateHonesty.reconcile(
            recognition: nil,
            recommendedRecognitionInstalled: true,
            showCaptionTranslation: false,
            captionTarget: nil)
        #expect(installed.recognition == ASREngine.recommended)

        let explicit = SettingsStateHonesty.reconcile(
            recognition: .parakeetEou,
            recommendedRecognitionInstalled: true,
            showCaptionTranslation: false,
            captionTarget: nil)
        #expect(explicit.recognition == .nemotron)
    }

    @Test("translation cannot stay on without a target")
    func enabledSwitchesFollowWhatTheMacCanDo() {
        let dishonest = SettingsStateHonesty.reconcile(
            recognition: .nemotron,
            recommendedRecognitionInstalled: true,
            showCaptionTranslation: true,
            captionTarget: nil)
        #expect(!dishonest.showCaptionTranslation)

        let ready = SettingsStateHonesty.reconcile(
            recognition: .nemotron,
            recommendedRecognitionInstalled: true,
            showCaptionTranslation: true,
            captionTarget: "de")
        #expect(ready.showCaptionTranslation)
    }

    @Test("caption language says Auto for automatic recognition even without an audio tag")
    func languageLabelMatchesTheRecognizer() {
        #expect(SettingsStateHonesty.languageLabel(for: nil) == "Not set")
        #expect(SettingsStateHonesty.languageLabel(for: .nemotron) == "Auto")
        #expect(SettingsStateHonesty.languageLabel(for: .parakeetEou) == "Auto")
        // Qwen's recognition is automatic even though its adapter exposes no tag.
        #expect(SettingsStateHonesty.languageLabel(for: .qwen06) == "Auto")
        #expect(SettingsStateHonesty.languageLabel(for: .qwen17) == "Auto")
    }

    @Test("no automatic selectable engine is labelled English only with unknown coverage")
    func labelAgreesWithCoverage() {
        for engine in ASREngine.userSelectableCases {
            if engine.automaticallyRecognizesLanguage {
                #expect(SettingsStateHonesty.languageLabel(for: engine) == "Auto",
                        "\(engine) recognizes automatically but is labelled \(SettingsStateHonesty.languageLabel(for: engine))")
            }
        }
    }
}

@MainActor
@Suite struct SettingsStateHonestyAppStateTests {
    @Test("opening settings corrects stored recognition and translation")
    func appStateDropsWorkItCannotDo() {
        let defaults = UserDefaults.standard
        let keys = ["asrEngine", "translateTo", CaptionStyle.key]
        let snapshot = keys.map { ($0, defaults.object(forKey: $0)) }
        defer {
            snapshot.forEach { key, value in
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }

        defaults.removeObject(forKey: "asrEngine")
        defaults.removeObject(forKey: "translateTo")
        var style = CaptionStyle()
        style.showTranslation = true
        if let data = try? JSONEncoder().encode(style) {
            defaults.set(data, forKey: CaptionStyle.key)
        }

        let state = AppState()
        if ASREngine.recommended.needsDownload {
            #expect(state.engine == nil)
        } else {
            #expect(state.engine == ASREngine.recommended)
            #expect(ASREngine.selected == ASREngine.recommended)
        }
        #expect(state.style.showTranslation == false)
        #expect(SettingsStateHonesty.languageLabel(for: state.engine) != "Any language")
    }
}
