import AVFoundation
import Foundation
import Testing

@testable import Syllivra

@Suite struct CaptionLifecycleTests {
    @Test("clear closes the current display sentence and blocks its translation")
    func clearCurrentSentence() {
        var lifecycle = CaptionDisplayLifecycle()

        lifecycle.clearCurrentSentence()

        #expect(lifecycle.sentenceID == 0)
        #expect(lifecycle.sentenceClosed)
        #expect(lifecycle.isCleared(0))
    }

    @Test("the first update after clear advances to a fresh sentence")
    func nextSentenceAfterClear() {
        var lifecycle = CaptionDisplayLifecycle()
        lifecycle.clearCurrentSentence()

        let advanced = lifecycle.advanceIfNeeded()
        #expect(advanced)
        #expect(lifecycle.sentenceID == 1)
        #expect(!lifecycle.sentenceClosed)
        #expect(!lifecycle.isCleared(1))
        #expect(lifecycle.isCleared(0))
    }

    @Test("clearing twice is idempotent")
    func clearTwice() {
        var lifecycle = CaptionDisplayLifecycle()
        lifecycle.clearCurrentSentence()
        lifecycle.clearCurrentSentence()

        #expect(lifecycle.sentenceID == 0)
        #expect(lifecycle.sentenceClosed)
        #expect(lifecycle.isCleared(0))
        let firstAdvance = lifecycle.advanceIfNeeded()
        let secondAdvance = lifecycle.advanceIfNeeded()
        #expect(firstAdvance)
        #expect(!secondAdvance)
    }

    @Test("ordinary sentence closure advances without marking it cleared")
    func ordinaryClose() {
        var lifecycle = CaptionDisplayLifecycle()
        lifecycle.closeSentence()

        let advanced = lifecycle.advanceIfNeeded()
        #expect(advanced)
        #expect(lifecycle.sentenceID == 1)
        #expect(!lifecycle.isCleared(0))
    }

    @Test("old cleared IDs are retained briefly for late translation suppression")
    func clearedIDsRemainBounded() {
        var lifecycle = CaptionDisplayLifecycle()
        lifecycle.clearCurrentSentence()
        _ = lifecycle.advanceIfNeeded()
        lifecycle.closeSentence()
        _ = lifecycle.advanceIfNeeded()

        #expect(lifecycle.sentenceID == 2)
        #expect(lifecycle.isCleared(0))

        lifecycle.closeSentence()
        _ = lifecycle.advanceIfNeeded()
        #expect(!lifecycle.isCleared(0))
    }
}

extension SavedTranscriptOperationTests {
    @MainActor @Suite(.serialized)
    struct CaptionStartPermissionTests {
        final class PrepareCountingBackend: TranscriptionBackend, @unchecked Sendable {
            var prepares = 0
            var name: String { "counting" }
            var inputFormat: AVAudioFormat? { get async { nil } }
            func prepare(locale: Locale, progress: @escaping @Sendable (String) -> Void) async throws {
                prepares += 1
            }
            func start(onChunk: @escaping @Sendable (TranscriptChunk) -> Void) async throws {}
            func feed(_ buffer: AVAudioPCMBuffer) {}
            func stop() async {}
        }

        final class Counter: @unchecked Sendable { var value = 0 }

        @Test("without Screen Recording, Start asks for it and loads no model")
        func missingPermissionStopsBeforeTheModel() async throws {
            let defaults = UserDefaults.standard
            let oldEngine = defaults.object(forKey: "asrEngine")
            let oldSetup = defaults.object(forKey: "onboardingCompletedVersion")
            defaults.set(Onboarding.currentVersion, forKey: "onboardingCompletedVersion")
            let oldStyle = CaptionStyle.current
            var style = oldStyle
            style.hidden = true
            CaptionStyle.current = style
            let requests = Counter()
            ScreenRecordingPermission.probeOverride = { false }
            ScreenRecordingPermission.requestOverride = { requests.value += 1 }
            defer {
                ScreenRecordingPermission.probeOverride = nil
                ScreenRecordingPermission.requestOverride = nil
                CaptionStyle.current = oldStyle
                if let oldEngine { defaults.set(oldEngine, forKey: "asrEngine") }
                else { defaults.removeObject(forKey: "asrEngine") }
                if let oldSetup { defaults.set(oldSetup, forKey: "onboardingCompletedVersion") }
                else { defaults.removeObject(forKey: "onboardingCompletedVersion") }
            }
            ASREngine.selected = .nemotron
            let app = AppDelegate()
            let backend = PrepareCountingBackend()
            app.useCaptionBackendForTests { backend }

            app.startCaptionsForTests()
            await app.captionResourcesForTests.startTask?.value

            #expect(backend.prepares == 0)
            #expect(!app.captionResourcesForTests.pool.isPrepared)
            #expect(requests.value == 1)
            #expect(!app.captionsActiveForTests)
            #expect(app.captionStatusForTests == ScreenRecordingPermission.Missing().localizedDescription)
        }

        final class OfflineBackend: TranscriptionBackend, @unchecked Sendable {
            var name: String { "offline" }
            var inputFormat: AVAudioFormat? { get async { nil } }
            func prepare(locale: Locale, progress: @escaping @Sendable (String) -> Void) async throws {
                throw URLError(.notConnectedToInternet)
            }
            func start(onChunk: @escaping @Sendable (TranscriptChunk) -> Void) async throws {}
            func feed(_ buffer: AVAudioPCMBuffer) {}
            func stop() async {}
        }

        @Test("Start offline says to check the connection instead of the raw URL error")
        func offlineStartNamesTheConnection() async throws {
            let defaults = UserDefaults.standard
            let keys = ["asrEngine", "onboardingCompletedVersion", "assetLoadFailures"]
            let old = keys.map { defaults.object(forKey: $0) }
            defaults.set(Onboarding.currentVersion, forKey: "onboardingCompletedVersion")
            let oldStyle = CaptionStyle.current
            var style = oldStyle
            style.hidden = true
            CaptionStyle.current = style
            ScreenRecordingPermission.probeOverride = { true }
            ScreenRecordingPermission.requestOverride = {}
            defer {
                ScreenRecordingPermission.probeOverride = nil
                ScreenRecordingPermission.requestOverride = nil
                CaptionStyle.current = oldStyle
                for (key, value) in zip(keys, old) {
                    if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
                }
            }
            ASREngine.selected = .nemotron
            let app = AppDelegate()
            app.useCaptionBackendForTests { OfflineBackend() }

            app.startCaptionsForTests()
            await app.captionResourcesForTests.startTask?.value

            #expect(!app.captionsActiveForTests)
            #expect(app.captionStatusForTests == String(localized: "Couldn't download the speech model. Check your internet connection, then start captions again."))
        }
    }
}

extension SavedTranscriptOperationTests {
    @MainActor @Suite(.serialized)
    struct TranslatorRetryTests {
        final class FailingTranslator: Translating, @unchecked Sendable {
            let name = "failing"
            func prepare(from: String, to: String, progress: @escaping @Sendable (String) -> Void) async throws {
                throw TranslationEngineError.runtimeUnavailable("synthetic")
            }
            func stop() async {}
            func translate(_ text: String, from source: String, to target: String) async throws -> String? { nil }
            func translateRegions(_ regions: [TranslationRegion], to target: String) async throws -> [String]? { nil }
        }

        @Test("a translator that failed to load says so, and the next Start tries it again")
        func failedTranslatorIsRetriedAtNextStart() async {
            let oldStyle = CaptionStyle.current
            var style = oldStyle
            style.hidden = true
            CaptionStyle.current = style
            ScreenRecordingPermission.probeOverride = { false }
            ScreenRecordingPermission.requestOverride = {}
            let defaults = UserDefaults.standard
            let oldSetup = defaults.object(forKey: "onboardingCompletedVersion")
            defaults.set(Onboarding.currentVersion, forKey: "onboardingCompletedVersion")
            defer {
                ScreenRecordingPermission.probeOverride = nil
                ScreenRecordingPermission.requestOverride = nil
                CaptionStyle.current = oldStyle
                if let oldSetup { defaults.set(oldSetup, forKey: "onboardingCompletedVersion") }
                else { defaults.removeObject(forKey: "onboardingCompletedVersion") }
            }
            let app = AppDelegate()
            let prepared = await app.prepareCaptionTranslatorForTests(FailingTranslator(), target: "de")
            #expect(!prepared)
            #expect(app.translatorQuarantineForTests == [.madlad])
            #expect(app.captionStatusForTests == String(localized: "Translation stopped after an error. Captions continue."))

            app.startCaptionsForTests()
            #expect(app.translatorQuarantineForTests.isEmpty)
            await app.captionResourcesForTests.startTask?.value
        }
    }
}

extension SavedTranscriptOperationTests {
    @MainActor @Suite(.serialized)
    struct ListeningStatusTests {
        @Test("the status says Listening, and names a language only once it is detected")
        func listeningStatusIsHonest() {
            let oldStyle = CaptionStyle.current
            var style = oldStyle
            style.hidden = true
            CaptionStyle.current = style
            let app = AppDelegate()
            defer {
                app.setCaptionStateForTests(.idle)
                CaptionStyle.current = oldStyle
            }
            app.setCaptionStateForTests(.running)
            app.captureStateChangedForTests(.audible)
            #expect(app.captionStatusForTests == String(localized: "Listening"))
            app.detectLanguageForTests("de")
            let german = Locale.current.localizedString(forLanguageCode: "de") ?? "de"
            #expect(app.captionStatusForTests == String(localized: "Listening · \(german)"))
            app.captureStateChangedForTests(.audible)
            #expect(app.captionStatusForTests == String(localized: "Listening · \(german)"))
        }
    }
}

@MainActor
@Suite struct StartFailureTests {
    @Test("an offline download says to check the connection, also when wrapped")
    func offlineMessage() {
        let offline = String(localized: "Couldn't download the speech model. Check your internet connection, then start captions again.")
        #expect(AppDelegate.startFailure(for: URLError(.notConnectedToInternet), speechModelDamaged: false)
                == (offline, nil))
        let wrapped = NSError(domain: "FluidAudio", code: 7,
                              userInfo: [NSUnderlyingErrorKey: URLError(.networkConnectionLost) as NSError])
        #expect(AppDelegate.startFailure(for: wrapped, speechModelDamaged: false).message == offline)
    }

    @Test("each start failure names exactly the one action that fixes it")
    func oneActionPerFailure() {
        #expect(AppDelegate.startFailure(for: ScreenRecordingPermission.Missing(), speechModelDamaged: false).action
                == .openPrivacySettings)
        let damaged = AppDelegate.startFailure(for: NSError(domain: "x", code: 1), speechModelDamaged: true)
        #expect(damaged == (String(localized: "The speech model needs to be downloaded again."), .redownloadSpeechModel))
        #expect(AppDelegate.startFailure(for: BackendError.notPrepared, speechModelDamaged: false)
                == (String(localized: "Captions could not start. Try again."), nil))
    }

    @Test("Start refuses a download the disk cannot hold, before it begins")
    func diskShortfall() throws {
        let asset = try #require(ASREngine.nemotron.assetDescriptors.first)
        let required = try #require(asset.advertisedBytes)
        #expect(AppDelegate.diskShortfall(for: asset, available: required - 1)?
            .contains(ModelRegistry.format(required)) == true)
        #expect(AppDelegate.diskShortfall(for: asset, available: required) == nil)
        #expect(AppDelegate.diskShortfall(for: asset, available: nil) == nil)
    }
}
