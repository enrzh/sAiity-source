import AppKit
import Carbon.HIToolbox
import Observation
import Testing

@testable import Syllivra

extension SavedTranscriptOperationTests.SettingsWindowTests {
    @Test("Downloads and model removal have exclusive actor admission")
    func downloadAdmissionHonorsModelRemoval() async throws {
        let coordinator = DownloadCoordinator()
        let gate = AsyncStream<Void>.makeStream()
        var entered = false
        let download = Task {
            try await coordinator.run("synthetic") {
                await MainActor.run { entered = true }
                for await _ in gate.stream { break }
            }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !entered, ContinuousClock.now < deadline { await Task.yield() }
        #expect(entered)
        #expect(await !coordinator.beginModelRemoval())
        gate.continuation.yield(())
        gate.continuation.finish()
        try await download.value
        #expect(await coordinator.beginModelRemoval())
        #expect(await !coordinator.beginModelRemoval())
        var calls = 0
        do {
            try await coordinator.run("blocked") { await MainActor.run { calls += 1 } }
            Issue.record("Download was admitted during model removal")
        } catch { #expect(error is TranslationEngineError) }
        #expect(calls == 0)
        await coordinator.endModelRemoval()
        try await coordinator.run("after") { await MainActor.run { calls += 1 } }
        #expect(calls == 1)
    }
}

extension SavedTranscriptOperationTests.SettingsWindowTests {
    @Test("Delete refuses a busy runtime before cancellation, release or unlink")
    func deletionRefusesBusyRuntime() async throws {
        let scratch = try #require(ProcessInfo.processInfo.environment["CODEX_TASK_TMP"])
        let directory = URL(fileURLWithPath: scratch).appendingPathComponent("busy-model-\(UUID().uuidString)")
        let file = directory.appendingPathComponent("model.bin")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("fake".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = CaptionSession.shared
        let saved = session.releaseModels
        let removing = session.isRemovingModels
        defer { session.releaseModels = saved; session.setRemovingModels(removing) }
        var releases = 0
        session.releaseModels = { releases += 1 }
        let asset = ModelAsset(id: "test.busy", family: .translation, title: "Synthetic", detail: "",
            recommended: false, licence: nil, advertisedBytes: 4,
            directory: directory, markers: ["model.bin"],
            install: nil)
        let state = AppState()
        await state.delete(asset, prepareForCleanup: { false })
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(state.modelError != nil && releases == 0 && !session.isRemovingModels)
    }

    /// The production path end to end: the pipeline launch attaches (its own
    /// `releaseModels`, a real pool holding a warm recogniser), `AppState.delete`,
    /// and the unlink in `ModelRegistry.remove`. The unlink boundary is observed
    /// through `LoadHealth.changed`, which `remove` posts synchronously just
    /// before it removes the directory when the asset carries a load-failure
    /// record — so the probe runs at the last moment the files still exist.
    @Test("Delete stops the session, releases the model in use, then unlinks; Start and Download are refused throughout")
    func deletionReleasesBeforeUnlink() async throws {
        try await withIsolatedPreferences { preferences in
            let scratch = try #require(ProcessInfo.processInfo.environment["CODEX_TASK_TMP"])
            let directory = URL(fileURLWithPath: scratch).appendingPathComponent("in-use-\(UUID().uuidString)")
            let file = directory.appendingPathComponent("model.bin")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("fake".utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: directory) }
            let asset = ModelAsset(id: "test.in-use.\(UUID().uuidString)", family: .recognition,
                title: "Synthetic model in use", detail: "", recommended: false, licence: nil,
                advertisedBytes: 4, directory: directory, markers: ["model.bin"], install: nil)
            preferences.assetLoadFailures = [asset.id: "synthetic"]

            preferences.onboardingCompletedVersion = Onboarding.currentVersion
            let session = CaptionSession.shared
            try #require(!session.isRemovingModels)
            let backend = SavedTranscriptOperationTests.ModelLifecycleTests.FakeLifecycleBackend()
            let gated = CaptionPipeline(makeBackend: { backend },
                                        screenRecording: .init(probe: { false }, request: {}))
            let delegate = AppDelegate(captions: gated)
            delegate.connectSession()
            try #require(session.pipeline === gated)
            // The recogniser is warm: what a deletion has to release first.
            try await gated.resources.pool.prepare { _ in }
            try #require(gated.resources.pool.isPrepared && backend.releases == 0)

            var events: [String] = []
            gated.onStatusChanged = { if gated.statusLine == String(localized: "Stopping…") { events.append("stop") } }
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.yield(()); gate.continuation.finish() }
            var releaseEntered = false
            backend.onRelease = {
                await MainActor.run {
                    events.append("release-enter")
                    releaseEntered = true
                }
                for await _ in gate.stream { break }
                await MainActor.run { events.append("release-exit") }
            }
            var probed = false
            let probe = NotificationCenter.default.addObserver(forName: LoadHealth.changed, object: nil, queue: nil) { _ in
                // Other tests post this too, possibly off the main thread.
                // Only this asset's record being cleared is the unlink boundary.
                guard Thread.isMainThread, preferences.assetLoadFailures[asset.id] == nil else { return }
                MainActor.assumeIsolated {
                    guard !probed, FileManager.default.fileExists(atPath: file.path) else { return }
                    probed = true
                    events.append("unlink")
                    #expect(session.isRemovingModels, "files are removed with removal admission open")
                    #expect(backend.releases == 1, "files are removed while the model is still loaded")
                    gated.start()
                    #expect(gated.state == .idle, "Start was admitted at the unlink boundary")
                }
            }
            defer { NotificationCenter.default.removeObserver(probe) }

            let state = AppState(preferences: preferences)
            var deleteFinished = false
            let deletion = Task { @MainActor in await state.delete(asset); deleteFinished = true }
            let deadline = ContinuousClock.now + .seconds(3)
            while !releaseEntered, !deleteFinished, ContinuousClock.now < deadline { await Task.yield() }
            try #require(releaseEntered && !deleteFinished)

            // While the model is being released: removal is announced, the
            // files are there, and neither Start nor Download gets in.
            #expect(session.isRemovingModels)
            #expect(FileManager.default.fileExists(atPath: file.path))
            gated.start()
            #expect(gated.state == .idle)
            #expect(gated.statusLine == String(localized: "Model files are being removed. Wait for that to finish."))
            let other = AppState(preferences: preferences)
            let installs = SavedTranscriptOperationTests.SettingsWiringTests.Counter()
            let synthetic = ModelAsset(id: "test.download-during-removal", family: .translation, title: "Synthetic",
                detail: "", recommended: false, licence: nil, advertisedBytes: nil,
                directory: directory.appendingPathExtension("download"), markers: ["model.bin"],
                install: { _ in installs.value += 1 })
            #expect(await other.download(synthetic) == false)
            #expect(installs.value == 0, "a download ran during model removal")
            #expect(other.modelError == String(localized: "Model files are being removed. Wait for that to finish."))

            gate.continuation.yield(())
            gate.continuation.finish()
            await deletion.value
            #expect(probed, "the unlink boundary was never observed")
            // Cleanup preparation and the final release pass each stop the
            // session; the model is released once, inside the first, and the
            // files go last.
            #expect(events.first == "stop" && events.last == "unlink", "\(events)")
            #expect(events.filter { $0 != "stop" } == ["release-enter", "release-exit", "unlink"], "\(events)")
            #expect(backend.releases == 1)
            #expect(state.modelError == nil)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
            #expect(!session.isRemovingModels)
            #expect(!gated.resources.pool.isPrepared)
        }
    }

    @Test("Delete while captions run is refused before any release or unlink")
    func deletionRefusesARunningSession() async throws {
        try await withIsolatedPreferences { preferences in
            let scratch = try #require(ProcessInfo.processInfo.environment["CODEX_TASK_TMP"])
            let directory = URL(fileURLWithPath: scratch).appendingPathComponent("running-\(UUID().uuidString)")
            let file = directory.appendingPathComponent("model.bin")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("fake".utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: directory) }
            let asset = ModelAsset(id: "test.running.\(UUID().uuidString)", family: .recognition,
                title: "Synthetic model", detail: "", recommended: false, licence: nil,
                advertisedBytes: 4, directory: directory, markers: ["model.bin"], install: nil)
            let backend = SavedTranscriptOperationTests.ModelLifecycleTests.FakeLifecycleBackend()
            let pipeline = CaptionPipeline(makeBackend: { backend },
                                           screenRecording: .init(probe: { false }, request: {}))
            let delegate = AppDelegate(captions: pipeline)
            delegate.connectSession()
            try await pipeline.resources.pool.prepare { _ in }
            pipeline.setCaptionStateForTests(.running)
            defer { pipeline.setCaptionStateForTests(.idle) }

            let state = AppState(preferences: preferences)
            await state.delete(asset)
            #expect(state.modelError == String(localized: "Captions are running. Stop them first."))
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(backend.releases == 0 && pipeline.resources.pool.isPrepared)
            #expect(pipeline.state == .running, "a refused delete must not stop the user's session")
            #expect(!CaptionSession.shared.isRemovingModels)
            await pipeline.resources.pool.invalidate()
        }
    }
}

extension SavedTranscriptOperationTests {

@MainActor
@Suite struct SettingsWindowTests {
    private func key(_ type: NSEvent.EventType = .keyDown, code: Int, flags: NSEvent.ModifierFlags = [], window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                     characters: "q", charactersIgnoringModifiers: "q", isARepeat: false,
                                     keyCode: UInt16(code)))
    }

    @Test("caption shortcut capture consumes Command combinations before menu handling")
    func captionShortcutCapturesCommand() throws {
        let view = ShortcutRecorder.RecorderView(frame: .init(x: 0, y: 0, width: 130, height: 28))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.makeFirstResponder(nil); window.orderOut(nil) }
        var captured: Shortcut?
        view.onChange = { captured = $0 }
        #expect(view.accessibilityPerformPress())
        #expect(window.firstResponder === view)
        let event = try key(code: kVK_ANSI_Q, flags: .command, window: window)
        #expect(view.performKeyEquivalent(with: event))
        #expect(captured == Shortcut(keyCode: UInt32(kVK_ANSI_Q), modifiers: UInt32(cmdKey)))
        #expect(!view.performKeyEquivalent(with: event), "ordinary menus work after capture ends")
    }

    @Test("shortcut labels do not intercept clicks on the recorder")
    func shortcutLabelsLeaveFullClickTarget() {
        let views: [NSView] = [ShortcutRecorder.RecorderView()]
        for view in views {
            view.frame = .init(x: 0, y: 0, width: 170, height: 28)
            view.layoutSubtreeIfNeeded()
            #expect(view.hitTest(.init(x: 85, y: 14)) === view)
        }
    }

    @Test("caption shortcut recording suspends global shortcuts and restores them on focus loss")
    func captionShortcutSuspendsUntilFocusLeaves() {
        let view = ShortcutRecorder.RecorderView(frame: .init(x: 0, y: 0, width: 130, height: 28))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.makeFirstResponder(nil); window.orderOut(nil) }
        let idle = view.accessibilityValue() as? String
        #expect(!HotKeyCenter.shared.isSuspendedForTests)
        #expect(view.accessibilityPerformPress())
        #expect(view.accessibilityValue() as? String == String(localized: "Press keys…"))
        #expect(HotKeyCenter.shared.isSuspendedForTests)
        window.makeFirstResponder(nil)
        #expect(view.accessibilityValue() as? String == idle)
        #expect(!HotKeyCenter.shared.isSuspendedForTests, "focus loss must restore global shortcut handlers")
    }

    @Test("shortcut recording ends when the settings window loses key focus")
    func shortcutRecordingEndsWhenWindowDeactivates() {
        let view = ShortcutRecorder.RecorderView()
        view.frame = .init(x: 0, y: 0, width: 170, height: 28)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.makeFirstResponder(nil); window.orderOut(nil) }
        #expect(view.accessibilityPerformPress())
        #expect(view.accessibilityValue() as? String == String(localized: "Press keys…"))
        #expect(HotKeyCenter.shared.isSuspendedForTests)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(view.accessibilityValue() as? String != String(localized: "Press keys…"))
        #expect(!HotKeyCenter.shared.isSuspendedForTests, "switching apps must restore global shortcut handlers")
    }

    @Test("load health uses the frozen asset, clears only on a real load, and ignores absent files")
    func loadHealthBindsFrozenSyntheticAsset() async throws {
        try await withIsolatedPreferences { _ in
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("syllivra-health-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let weights = directory.appendingPathComponent("model.safetensors")
            try Data("fake".utf8).write(to: weights)
            // Frozen before any loader await or selection change.
            let id = "test.health.\(UUID().uuidString)"
            let asset = ModelAsset(id: id, family: .translation, title: "Synthetic translation fixture", detail: "",
                recommended: false, licence: nil, advertisedBytes: 4,
                directory: directory, markers: ["model.safetensors"],
                install: nil)
            try await LoadHealth.$scopedCatalogue.withValue([asset]) {
                let otherHealth = LoadHealth.all
                var calls = 0
                do {
                    let _: Int = try await LocalGeneration.loadModel(assetID: id, {
                        calls += 1
                        await Task.yield()
                        throw CocoaError(.fileReadCorruptFile)
                    })
                    Issue.record("synthetic loader failure became success")
                } catch { #expect(error is CocoaError) }
                #expect(calls == 1 && LoadHealth.reason(for: id) != nil)
                #expect(LoadHealth.all.filter { $0.key != id } == otherHealth.filter { $0.key != id })

                LoadHealth.recordFailureIfInstalled(id, reason: "synthetic prior fault")
                for error in [CancellationError() as any Error, URLError(.cancelled),
                              TranslationEngineError.runtimeUnavailable("synthetic resource shortage")] {
                    let before = LoadHealth.all
                    do {
                        let _: Int = try await LocalGeneration.loadModel(assetID: id, { throw error })
                        Issue.record("throwing loader became success")
                    } catch {}
                    #expect(LoadHealth.all == before) // No new damage and no clearing of an earlier fault.
                }
                let value = try await LocalGeneration.loadModel(assetID: id, { calls += 1; return 42 })
                #expect(value == 42 && calls == 2 && LoadHealth.reason(for: id) == nil)

                try FileManager.default.removeItem(at: weights)
                let beforeMissing = LoadHealth.all
                do {
                    let _: Int = try await LocalGeneration.loadModel(assetID: id, {
                        calls += 1; throw CocoaError(.fileReadCorruptFile)
                    })
                } catch {}
                #expect(calls == 3 && LoadHealth.all == beforeMissing) // Not installed, even though loader threw.
            }
        }
    }

    @Test("transcript content loads original and translated lines")
    func transcriptDisplaysBeforeLanguageAnalysis() async throws {
        try await TranscriptTestLibrary.withTemporaryDirectory { root in
            let lines = [Segment(i: 0, t0: 0, t1: 1, text: "Synthetic original 日本語", loc: "ja", tr: "Synthetic translation", trLoc: "en", words: nil)]
            let session = try TranscriptStore.saveSession(lines, locale: "ja", translateTo: "en", in: root)
            var displayed: [Segment] = []
            await TranscriptDetail.load(session: session, content: { displayed = $0 })
            #expect(displayed.map(\.text) == lines.map(\.text))
            #expect(displayed.map(\.tr) == lines.map(\.tr))
        }
    }

    @Test("synthetic long-transcript timings retain every original and translated line")
    func transcriptResponsivenessTimings() async throws {
        try await TranscriptTestLibrary.withTemporaryDirectory { root in
            let lines = (0..<2000).map { Segment(i: $0, t0: Double($0), t1: Double($0 + 1), text: "The project has 42 items. Keep the original facts and the complete sentence. Synthetic line \($0).", loc: "en", tr: "Das Projekt hat 42 Einträge. Synthetische Zeile \($0).", trLoc: "de", words: nil) }
            let session = try TranscriptStore.saveSession(lines, locale: "en", translateTo: "de", in: root)
            for run in 0..<3 {
                let began = ContinuousClock.now
                var ready: Duration = .zero
                await TranscriptDetail.load(session: session, content: { loaded in
                    ready = began.duration(to: .now)
                    #expect(loaded.map(\.text) == lines.map(\.text))
                    #expect(loaded.map(\.tr) == lines.map(\.tr))
                })
                print("SYLLIVRA_PERF transcript lines=2000 run=\(run) ready=\(ready) total=\(began.duration(to: .now))")
            }
        }
    }

    @Test("search opens the selected transcript at its actual matched segment")
    func dupSearchCarriesSegmentAnchor() {
        let state = AppState()
        let session = SessionRef(id: "synthetic", url: URL(fileURLWithPath: "/tmp/syllivra-synthetic-unwritten"),
                                 meta: .init(id: "synthetic", startedAt: Date(), locale: "ja", translateTo: nil))
        state.openTranscript(session, revealing: 47)
        #expect(state.transcriptToOpen?.id == session.id)
        #expect(state.transcriptSegmentToReveal == 47)
    }

    @Test("normal transcript open clears a previous search anchor")
    func dupSearchNormalOpenClearsAnchor() {
        let state = AppState()
        let session = SessionRef(id: "synthetic", url: URL(fileURLWithPath: "/tmp/syllivra-synthetic-unwritten"),
                                 meta: .init(id: "synthetic", startedAt: Date(), locale: "en", translateTo: nil))
        state.transcriptSegmentToReveal = 47
        state.openTranscript(session)
        #expect(state.transcriptToOpen?.id == session.id)
        #expect(state.transcriptSegmentToReveal == nil)
    }

    @Test("known model load failures offer repair even when installed bytes remain")
    func installedModelFailureNeedsRepair() throws {
        let state = AppState()
        let asset = SpeechModel.asset()
        let installed = AssetStatus(asset: asset, isInstalled: true, isPartial: false, bytesOnDisk: 100)
        state.loadFailures[asset.id] = nil
        #expect(!state.needsModelRepair(installed))
        state.loadFailures[asset.id] = "Synthetic damaged model"
        #expect(state.needsModelRepair(installed))
        state.loadFailures[asset.id] = nil
        #expect(!state.needsModelRepair(installed))
        #expect(state.needsModelRepair(.init(asset: asset, isInstalled: false, isPartial: true, bytesOnDisk: 50)))
    }

    @Test("persist-only settings use existing keys and still invalidate observed bindings")
    func defaultsBackedPreferencesRemainObservable() {
        withIsolatedPreferences { preferences in
            let defaults = preferences.defaults
            let state = AppState(preferences: preferences)
            let properties: [(String, ReferenceWritableKeyPath<AppState, Bool>)] = [
                ("captionClickThrough", \.preferences.captionClickThrough),
                ("announceCaptions", \.preferences.announceCaptions),
                ("speakerSeparation", \.preferences.speakerSeparation),
            ]
            for (key, property) in properties {
                defaults.set(false, forKey: key)
                #expect(state[keyPath: property] == false)
                let changed = NSLock()
                var notifications = 0
                withObservationTracking {
                    _ = state[keyPath: property]
                } onChange: {
                    changed.withLock { notifications += 1 }
                }
                state[keyPath: property] = true
                #expect(defaults.bool(forKey: key))
                #expect(state[keyPath: property])
                #expect(changed.withLock { notifications } == 1)
                state[keyPath: property] = false
            }
        }
    }

    @Test("the sidebar lists five panes, most used first")
    func settingsNavigationIsCompact() {
        #expect(SettingsPane.allCases == [.captions, .translation, .library, .transcripts, .general])
        #expect(SettingsPane.allCases.map(\.title) == ["Captions", "Translation", "Models", "Transcripts", "General"])
        #expect(Set(SettingsPane.allCases.map(\.symbol)).count == SettingsPane.allCases.count)
    }

    @Test("sidebar arrow keys and ⌘1…⌘5 move the selection and stop at the ends")
    func sidebarKeyboard() {
        let navigation = SettingsNavigation()
        #expect(navigation.selection == .captions)
        navigation.step(+1)  // ↑ at the top stays
        #expect(navigation.selection == .captions)
        navigation.step(-1)  // ↓
        #expect(navigation.selection == .translation)
        navigation.step(-1); navigation.step(-1); navigation.step(-1); navigation.step(-1)
        #expect(navigation.selection == .general)
        navigation.step(+1)
        #expect(navigation.selection == .transcripts)
        #expect(navigation.select(position: 3))
        #expect(navigation.selection == .library)
        #expect(!navigation.select(position: 0))
        #expect(!navigation.select(position: 6))
        #expect(navigation.selection == .library)
    }

    @Test("interrupted download cleanup preserves completed models")
    func interruptedDownloadCleanupPreservesCompletedModels() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("syllivra-interrupted-test-\(UUID().uuidString)")
        let partialURL = root.appendingPathComponent("partial", isDirectory: true)
        let completeURL = root.appendingPathComponent("complete", isDirectory: true)
        try FileManager.default.createDirectory(at: partialURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: completeURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let partial = ModelAsset(
            id: "test.partial", family: .translation, title: "Partial", detail: "",
            recommended: false, licence: nil, advertisedBytes: nil,
            directory: partialURL, markers: ["weights.bin"],
            install: nil)
        let complete = ModelAsset(
            id: "test.complete", family: .translation, title: "Complete", detail: "",
            recommended: false, licence: nil, advertisedBytes: nil,
            directory: completeURL, markers: ["weights.bin"],
            install: nil)
        try Data(repeating: 1, count: 2048)
            .write(to: partialURL.appendingPathComponent("weights.part"))
        try Data(repeating: 2, count: 16)
            .write(to: completeURL.appendingPathComponent("weights.bin"))

        let state = AppState()
        state.assets = [ModelRegistry.status(of: partial), ModelRegistry.status(of: complete)]
        let freed = await state.clearInterruptedDownloads()

        #expect(freed == 2048)
        #expect(!FileManager.default.fileExists(atPath: partialURL.path))
        #expect(FileManager.default.fileExists(atPath: completeURL.path))
    }

    /// The state of a Mac that ran the 0.18.6 build and was interrupted once:
    /// a complete 1120 ms install, the encoder_v2 that build fetched and its
    /// staging folder, the removed 2240 ms model, and a transfer's `.partial`
    /// leftovers. Clear… must take the leftovers and nothing else.
    @Test("complete speech model + stray encoder_v2 + staging leftovers: installed, old files listed, Clear takes only staging")
    func clearInterruptedKeepsACompleteSpeechModel() async throws {
        let base = try SpeechModelFixture.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        let fm = FileManager.default
        let marker = SpeechModel.completionMarker
        try SpeechModelFixture.write(SpeechModelFixture.installedTree + SpeechModelFixture.encoderV2 + [marker], in: base)
        try SpeechModelFixture.write(SpeechModelFixture.installedTree + [marker], in: base, chunkMs: 2240)
        let staging = ["encoder.mlmodelc/weights/weight.bin.partial", "encoder.mlmodelc/weights/weight.bin.partial.etag",
                       "tokenizer.json.partial"]
        try SpeechModelFixture.write(staging + ["encoder-v2/encoder_v2.mlmodelc/weights/weight.bin.partial"], in: base)
        let asset = SpeechModel.asset(base: base)
        let dir = asset.directory

        let status = ModelRegistry.status(of: asset)
        #expect(status.isInstalled && !status.isPartial)
        #expect(status.stagingBytes == Int64(staging.count * SpeechModelFixture.fileBytes))
        #expect(status.interruptedBytes == status.stagingBytes)
        let oldFiles = ["nemotron-multilingual/multilingual/1120ms/encoder-v2",
                        "nemotron-multilingual/multilingual/1120ms/encoder_v2.mlmodelc",
                        "nemotron-multilingual/multilingual/2240ms"]
        #expect(ModelRegistry.orphanedFiles(in: base, assets: [asset]).map(\.name) == oldFiles)

        let state = AppState()
        state.assets = [status]
        #expect(state.interruptedBytes == status.stagingBytes)
        let freed = await state.clearInterruptedDownloads()
        #expect(freed == status.stagingBytes)
        #expect(state.modelError == nil)
        for name in staging { #expect(!fm.fileExists(atPath: dir.appendingPathComponent(name).path), "\(name)") }
        for name in SpeechModelFixture.installedTree + [marker] {
            #expect(fm.fileExists(atPath: dir.appendingPathComponent(name).path), "\(name) was removed")
        }
        #expect(SpeechModel.isInstalled(base: base))
        #expect(ModelRegistry.stagingFiles(of: asset).isEmpty)
        #expect(ModelRegistry.orphanedFiles(in: base, assets: [asset]).map(\.name) == oldFiles,
                "old model files are left to Delete…, not to Clear")
    }

    @Test("an explicitly requested translation target wins over the captions target")
    func requestedPreparationTargetIsIndependent() {
        #expect(TranslationCoordinator.translationTargetForPreparation(
            captionsTarget: nil,
            requestedTarget: "de") == "de")
        #expect(TranslationCoordinator.translationTargetForPreparation(
            captionsTarget: "fr",
            requestedTarget: "de") == "de")
        #expect(TranslationCoordinator.translationTargetForPreparation(
            captionsTarget: "fr",
            requestedTarget: nil) == "fr")
    }

    @Test("recognition deletion releases the backend without a selected engine")
    func recognitionDeletionReleasesBackendWithoutSelectedEngine() async {
        await withIsolatedPreferences { _ in
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("syllivra-delete-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory,
                                                      withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let asset = ModelAsset(
                id: "test-recognition",
                family: .recognition,
                title: "Test recognition",
                detail: "",
                recommended: false,
                licence: nil,
                advertisedBytes: nil,
                directory: directory,
                markers: [],
                install: nil)
            let state = AppState()
            var released = 0
            let previousRelease = CaptionSession.shared.releaseModels
            #expect(CaptionSession.shared.state == .idle)
            CaptionSession.shared.releaseModels = { released += 1 }
            defer {
                CaptionSession.shared.releaseModels = previousRelease
            }

            await state.delete(asset)

            #expect(released == 1)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @Test("model inventory refresh completes asynchronously and caches its snapshot")
    func modelInventoryRefreshIsNonBlockingAndCached() async {
        let state = AppState()
        await state.refreshModelsAsync(force: true)
        #expect(!state.assets.isEmpty)
        #expect(!state.isModelsLoading)
        #expect(state.ownedBytes >= 0)
    }

    @Test("settings uses the navigation shell")
    func settingsUsesNavigationShell() {
        let defaults = UserDefaults.standard
        let keys = ["translateTo", "captionStyle"]
        let snapshot = keys.map { ($0, defaults.object(forKey: $0)) }
        defer {
            snapshot.forEach { key, value in
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            settingsWindow()?.close()
        }
        SettingsWindowController.show()

        guard let window = settingsWindow() else {
            Issue.record("settings window was not created")
            return
        }

        #expect(window.title == SettingsWindowController.selectedPane.title)
        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.titlebarAppearsTransparent)
        #expect(window.titleVisibility == .hidden)
        #expect(window.toolbar == nil)
        #expect(window.contentMinSize == SettingsWindowController.minimumSize)
        #expect(window.frameAutosaveName == SettingsWindowController.frameAutosaveName)
        // The traffic lights stay, over the sidebar.
        let close = window.standardWindowButton(.closeButton)
        #expect(close?.isHidden == false)
        #expect((close?.frame.maxX ?? .infinity) < KitMetrics.sidebarWidth)
        #expect(window.standardWindowButton(.miniaturizeButton)?.isEnabled == true)
        #expect(window.standardWindowButton(.zoomButton)?.isEnabled == true)
        #expect(window.contentViewController != nil)
        #expect(window.contentView?.bounds.width ?? 0 >= SettingsWindowController.minimumSize.width)
    }

    private func settingsWindow() -> NSWindow? {
        NSApp.windows.first {
            $0.identifier == SettingsWindowController.settingsWindowIdentifier
        }
    }
}
}
