import AppKit
import AVFoundation
import Testing

@testable import Syllivra

// Every CaptionSession command is a no-op until a pipeline is attached, and
// most tests never attach one, so a launch that forgot to connect them would
// pass everything else. These go through the launch wiring itself
// (`AppDelegate.connectSession()` on what `AppDelegate` builds) and issue each
// command the way the Settings UI does: through AppState and its Preferences,
// or the same CaptionSession call the button makes. Each asserts the effect on
// the running pipeline, not merely that a method was called.
//
// In the shared serial namespace: they attach to the process-wide session.
extension SavedTranscriptOperationTests {
@MainActor
@Suite(.serialized) struct SettingsWiringTests {
    typealias Backend = SavedTranscriptOperationTests.CaptionStartPermissionTests.PrepareCountingBackend
    final class Counter: @unchecked Sendable { var value = 0 }

    struct Launched {
        let delegate: AppDelegate
        let pipeline: CaptionPipeline
        let backend: Backend
        let permissionRequests: Counter
    }

    /// What launch builds, around a pipeline whose capture permission is
    /// missing and whose recogniser is a fake, so no real model or stream is
    /// ever touched. Connected exactly as `applicationDidFinishLaunching` does.
    static func launch(_ preferences: Preferences) -> Launched {
        preferences.onboardingCompletedVersion = Onboarding.currentVersion
        // setSaveTranscript(true) raises a modal notice the first time.
        preferences.recordingNoticeShown = true
        var style = preferences.captionStyle
        style.hidden = true
        preferences.captionStyle = style
        let backend = Backend()
        let requests = Counter()
        let pipeline = CaptionPipeline(makeBackend: { backend },
                                       screenRecording: .init(probe: { false },
                                                              request: { requests.value += 1 }))
        let delegate = AppDelegate(captions: pipeline)
        delegate.connectSession()
        return Launched(delegate: delegate, pipeline: pipeline, backend: backend, permissionRequests: requests)
    }

    static func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        return condition()
    }

    @Test("launch connects the caption session to the pipeline AppDelegate built")
    func launchAttachesThePipeline() async {
        await withIsolatedPreferences { preferences in
            let app = Self.launch(preferences)
            #expect(CaptionSession.shared.pipeline === app.pipeline)
            #expect(app.delegate.captions === app.pipeline)
            // Re-translating a saved transcript waits on the live session's
            // gate; it must be this pipeline's.
            #expect(CaptionSession.shared.translationInferenceGate === app.pipeline.translation.inferenceGate)
        }
    }

    @Test("Start/Stop in the Captions pane starts the launched pipeline")
    func toggleReachesThePipeline() async {
        await withIsolatedPreferences { preferences in
            let app = Self.launch(preferences)
            defer { app.pipeline.setCaptionStateForTests(.idle) }
            // The Captions pane's button.
            CaptionSession.shared.toggle()
            #expect(CaptionSession.shared.isCaptioning, "Start did not reach the pipeline")
            await app.pipeline.resources.startTask?.value
            #expect(app.permissionRequests.value == 1, "the start never ran its permission check")
            #expect(app.backend.prepares == 0)
            #expect(app.pipeline.statusLine == ScreenRecordingPermission.Missing().localizedDescription)
            #expect(!CaptionSession.shared.isCaptioning)

            // And Stop: a running pipeline stops.
            app.pipeline.setCaptionStateForTests(.running)
            CaptionSession.shared.toggle()
            #expect(await Self.eventually { app.pipeline.state == .idle }, "Stop did not reach the pipeline")
            #expect(!CaptionSession.shared.isCaptioning)
        }
    }

    @Test("setup's Start reaches the launched pipeline")
    func startAfterSetupReachesThePipeline() async {
        await withIsolatedPreferences { preferences in
            let app = Self.launch(preferences)
            defer { app.pipeline.setCaptionStateForTests(.idle) }
            // OnboardingView's default `startCaptions`.
            CaptionSession.shared.startAfterSetup()
            await app.pipeline.resources.startTask?.value
            #expect(app.permissionRequests.value == 1)
        }
    }

    @Test("Save transcripts in Settings switches the running session's recorder")
    func saveTranscriptReachesTheRecorder() async throws {
        try await TranscriptTestLibrary.withTemporaryDirectory { root in
            await withIsolatedPreferences { preferences in
                let app = Self.launch(preferences)
                let state = AppState(preferences: preferences)
                app.pipeline.setCaptionStateForTests(.running)
                defer { app.pipeline.setCaptionStateForTests(.idle) }

                state.saveTranscript = true
                #expect(preferences.saveTranscript, "the setting was not stored through the pipeline")
                #expect(app.pipeline.recorder.saveTranscript)
                #expect(state.saveTranscript)
                #expect(await Self.eventually { app.pipeline.recorder.isRecording },
                        "a running session did not start recording")
                #expect(TranscriptStore.list(in: root).count == 1)

                state.saveTranscript = false
                #expect(!preferences.saveTranscript)
                #expect(await Self.eventually { !app.pipeline.recorder.isRecording },
                        "switching it off did not stop the recorder")
            }
        }
    }

    @Test("Pause length and its switch reach the running capture's gap detector")
    func speechGapReachesTheCapture() async {
        await withIsolatedPreferences { preferences in
            let app = Self.launch(preferences)
            let state = AppState(preferences: preferences)
            let gate = app.pipeline.resources.capture.gapGate
            let before = gate.settings

            state.speechGapHoldMs = 900
            let hold = SpeechGap.frames(holdMs: 900, at: SystemAudioCapture.streamSampleRate)
            #expect(hold != before.holdFrames)
            #expect(gate.settings.holdFrames == hold, "the slider did not reach the running capture")

            state.speechGapEnabled = false
            #expect(gate.settings.enabled == false, "the switch did not reach the running capture")
            state.speechGapEnabled = true
            #expect(gate.settings.enabled && gate.settings.holdFrames == hold)
        }
    }

    @Test("Switching the microphone off mid-session reaches the running capture")
    func microphoneSettingReachesTheCapture() async {
        await withIsolatedPreferences { preferences in
            let app = Self.launch(preferences)
            let state = AppState(preferences: preferences)
            // On while idle: nothing runs, so nothing is said. The capture has
            // no stream, so the input is never opened in a test.
            state.includeMic = true
            #expect(preferences.includeMicrophone)
            try? await Task.sleep(for: .milliseconds(50))
            let idleStatus = app.pipeline.statusLine

            app.pipeline.setCaptionStateForTests(.running)
            defer { app.pipeline.setCaptionStateForTests(.idle) }
            state.includeMic = false
            #expect(!preferences.includeMicrophone)
            let released = String(localized: "Microphone released — captions continue from system audio")
            #expect(await Self.eventually { app.pipeline.statusLine == released },
                    "the change never reached the running pipeline (status: \(app.pipeline.statusLine), before: \(idleStatus))")
            #expect(app.pipeline.resources.capture.micStatus == .off)
        }
    }

    @Test("Switching translation timing to Realtime translates the open sentence of the running session")
    func translationTimingReachesTheSession() async {
        await withIsolatedPreferences { preferences in
            preferences.translationTiming = .sentence
            let app = Self.launch(preferences)
            // Realtime previews show only in a visible bubble with the
            // translation row on.
            var style = preferences.captionStyle
            style.hidden = false
            style.showTranslation = true
            preferences.captionStyle = style
            let state = AppState(preferences: preferences)
            let engine = TranslationProcedureTests.Engine()
            engine.outputs = ["Ein offener Satz"]
            app.pipeline.setCaptionStateForTests(.running)
            defer { app.pipeline.setCaptionStateForTests(.idle) }
            app.pipeline.translation.configureForTests(engine, target: "de")

            app.pipeline.renderCaptionForTests(.init(text: "An open sentence about the project", isFinal: false,
                                                     start: 0, end: 1))
            try? await Task.sleep(for: .milliseconds(700))
            #expect(engine.inputs.isEmpty, "whole-sentence timing translated an open sentence")

            state.translationTiming = .live
            #expect(preferences.translationTiming == .live)
            #expect(await Self.eventually { !engine.inputs.isEmpty },
                    "Realtime did not reach the running session's open sentence")
            #expect(engine.inputs.first?.text == "An open sentence about the project")
            await app.pipeline.translation.unloadTranslator(reason: "test")
        }
    }

    @Test("Reset Position in Settings moves the launched pipeline's bubble back")
    func resetBubblePositionReachesTheOverlay() async {
        await withIsolatedPreferences { preferences in
            let app = Self.launch(preferences)
            preferences.captionFrame = NSRect(x: 40, y: 40, width: 640, height: 120)
            preferences.captionUserWidth = 640
            // The Captions page's button.
            CaptionSession.shared.resetBubblePosition()
            #expect(preferences.captionFrame == nil, "the stored frame survived Reset Position")
            #expect(preferences.captionUserWidth == nil)
            _ = app
        }
    }

    @Test("Choosing Off as the translation target in Settings reaches the launched pipeline")
    func translationTargetReachesThePipeline() async {
        await withIsolatedPreferences { preferences in
            preferences.translateTo = "de"
            let app = Self.launch(preferences)
            app.pipeline.setTranslationTarget("de")
            let state = AppState(preferences: preferences)
            #expect(state.translateTo == "de")
            // The delegate owns the observer; keep it alive until the change lands.
            state.translateTo = nil
            #expect(await Self.eventually { app.pipeline.translation.translateTo == nil },
                    "the target change never reached the pipeline")
            withExtendedLifetime(app.delegate) {}
            await app.pipeline.translation.unloadTranslator(reason: "test")
        }
    }
}
}
