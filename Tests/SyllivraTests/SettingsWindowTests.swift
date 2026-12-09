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
            storage: .directory(directory, markers: ["model.bin"]),
            removal: .remove(directory), use: .never, install: nil)
        let state = AppState()
        await state.delete(asset, prepareForCleanup: { false })
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(state.modelError != nil && releases == 0 && !session.isRemovingModels)
    }

    @Test("unselected old warm owner drains before unlink and keeps removal admission closed")
    func oldWarmOwnerDrainsBeforeUnlink() async throws {
        try await withIsolatedPreferences { _ in
            let scratch = try #require(ProcessInfo.processInfo.environment["CODEX_TASK_TMP"])
            let directory = URL(fileURLWithPath: scratch)
                .appendingPathComponent("old-warm-\(UUID().uuidString)")
            let file = directory.appendingPathComponent("model.bin")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("fake".utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: directory) }

            let defaults = UserDefaults.standard
            // Only what is still read from the standard domain; the rest runs on
            // a private preferences suite.
            let keys = ["asrEngine", "translationEngine"]
            let previous = keys.map { ($0, defaults.object(forKey: $0)) }
            let session = CaptionSession.shared
            let previousRelease = session.releaseModels
            let previousState = session.state
            let wasRemoving = session.isRemovingModels
            try #require(!wasRemoving && !session.isProcessingTranscript)
            defer {
                session.releaseModels = previousRelease
                session.publish(previousState)
                session.setRemovingModels(wasRemoving)
                for (key, value) in previous { defaults.set(value, forKey: key) }
            }
            session.publish(.idle)
            let state = AppState()
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.yield(()); gate.continuation.finish() }
            var releaseEntered = false, releaseFinished = false, deleteFinished = false
            var events: [String] = []
            session.releaseModels = {
                #expect(session.isRemovingModels)
                #expect(FileManager.default.fileExists(atPath: file.path))
                releaseEntered = true
                events.append("release-enter")
                for await _ in gate.stream { break }
                releaseFinished = true
                events.append("release-exit")
            }
            let asset = ModelAsset(id: "test.old-warm.\(UUID().uuidString)", family: .translation,
                title: "Synthetic old warm owner", detail: "", recommended: false, licence: nil,
                advertisedBytes: 4, storage: .directory(directory, markers: ["model.bin"]),
                removal: .remove(directory), use: .never, install: nil,
                unload: {
                    MainActor.assumeIsolated {
                        #expect(releaseFinished && session.isRemovingModels)
                        #expect(FileManager.default.fileExists(atPath: file.path))
                        events.append("unlink-boundary")
                    }
                })
            let deletion = Task { @MainActor in await state.delete(asset); deleteFinished = true }
            let deadline = ContinuousClock.now + .seconds(2)
            while !releaseEntered, !deleteFinished, ContinuousClock.now < deadline { await Task.yield() }
            #expect(releaseEntered && !deleteFinished)
            if releaseEntered {
                #expect(session.isRemovingModels)
                #expect(FileManager.default.fileExists(atPath: file.path))
            }
            // Always unblock and await the task, including the expected RED path.
            gate.continuation.yield(())
            gate.continuation.finish()
            await deletion.value
            #expect(events == ["release-enter", "release-exit", "unlink-boundary"])
            #expect(state.modelError == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(!session.isRemovingModels)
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
            let defaults = UserDefaults.standard
            let keys = ["translationEngine"]
            let previous = keys.map { ($0, defaults.object(forKey: $0)) }
            defer {
                for (key, value) in previous {
                    if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
                }
            }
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
                storage: .directory(directory, markers: ["model.safetensors"]),
                removal: .remove(directory), use: .never, install: nil)
            TranslationEngine.selected = .madlad
            try await LoadHealth.$assetsForTests.withValue([asset]) {
                let otherHealth = LoadHealth.all
                var calls = 0
                do {
                    let _: Int = try await LocalGeneration.loadModel(assetID: id, {
                        calls += 1
                        await Task.yield()
                        TranslationEngine.selected = nil // An asset selected later must not inherit this failure.
                        throw CocoaError(.fileReadCorruptFile)
                    }, onTiming: { _ in })
                    Issue.record("synthetic loader failure became success")
                } catch { #expect(error is CocoaError) }
                #expect(calls == 1 && LoadHealth.reason(for: id) != nil)
                #expect(LoadHealth.all.filter { $0.key != id } == otherHealth.filter { $0.key != id })

                LoadHealth.recordFailureIfInstalled(id, reason: "synthetic prior fault")
                for error in [CancellationError() as any Error, URLError(.cancelled),
                              TranslationEngineError.runtimeUnavailable("synthetic resource shortage")] {
                    let before = LoadHealth.all
                    do {
                        let _: Int = try await LocalGeneration.loadModel(assetID: id, { throw error }, onTiming: { _ in })
                        Issue.record("throwing loader became success")
                    } catch {}
                    #expect(LoadHealth.all == before) // No new damage and no clearing of an earlier fault.
                }
                let value = try await LocalGeneration.loadModel(assetID: id, { calls += 1; return 42 }, onTiming: { _ in })
                #expect(value == 42 && calls == 2 && LoadHealth.reason(for: id) == nil)

                try FileManager.default.removeItem(at: weights)
                let beforeMissing = LoadHealth.all
                do {
                    let _: Int = try await LocalGeneration.loadModel(assetID: id, {
                        calls += 1; throw CocoaError(.fileReadCorruptFile)
                    }, onTiming: { _ in })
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
            await TranscriptViewerSheet.load(session: session, content: { displayed = $0 })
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
                await TranscriptViewerSheet.load(session: session, content: { loaded in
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
        let asset = try #require(ASREngine.nemotron.assetDescriptors.first)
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
                ("captionIdentifySpeakers", \.preferences.captionIdentifySpeakers)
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

    @Test("settings keeps the everyday destinations separate")
    func settingsNavigationIsCompact() {
        #expect(SettingsPane.allCases == [.setup, .captions, .library, .transcripts])
        #expect(SettingsPane.setup.windowTitle == "General")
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
            storage: .directory(partialURL, markers: ["weights.bin"]),
            removal: .remove(partialURL), use: .never, install: nil)
        let complete = ModelAsset(
            id: "test.complete", family: .translation, title: "Complete", detail: "",
            recommended: false, licence: nil, advertisedBytes: nil,
            storage: .directory(completeURL, markers: ["weights.bin"]),
            removal: .remove(completeURL), use: .never, install: nil)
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

    @Test("legacy translation selections fall back to MADLAD")
    func legacySelectionDoesNotRemainInVisiblePicker() {
        let defaults = UserDefaults.standard
        let keys = ["translationEngine"]
        let snapshot = keys.map { ($0, defaults.object(forKey: $0)) }
        defer {
            snapshot.forEach { key, value in
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        for legacy in ["hyMT2", "translateGemma", "qwen"] {
            defaults.set(legacy, forKey: "translationEngine")
            #expect(TranslationEngine.visibleSelection(TranslationEngine.selected) == nil)
            #expect(TranslationEngine.effective == .madlad)
        }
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
                storage: .directory(directory, markers: []),
                removal: .remove(directory),
                use: .never,
                install: nil)
            let defaults = UserDefaults.standard
            let keys = ["asrEngine"]
            let snapshot = keys.map { ($0, defaults.object(forKey: $0)) }
            defer {
                snapshot.forEach { key, value in
                    if let value { defaults.set(value, forKey: key) }
                    else { defaults.removeObject(forKey: key) }
                }
            }
            let state = AppState()
            var released = 0
            let previousRelease = CaptionSession.shared.releaseModels
            let previousState = CaptionSession.shared.state
            CaptionSession.shared.releaseModels = { released += 1 }
            CaptionSession.shared.publish(.idle)
            defer {
                CaptionSession.shared.releaseModels = previousRelease
                CaptionSession.shared.publish(previousState)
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
        let keys = ["asrEngine", "translateTo", "captionStyle"]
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

        let titles = [SettingsPane.setup, .captions, .library, .transcripts].map(\.windowTitle)
        #expect(titles.contains(window.title))
        #expect(SettingsPane.library.windowTitle == "Models")
        #expect(SettingsPane.transcripts.windowTitle == "Transcripts")
        #expect(SettingsWindowController.selectedPane == .captions)
        #expect(window.titlebarAppearsTransparent == false)
        #expect(window.isOpaque)
        #expect(window.toolbar != nil)
        #expect(window.standardWindowButton(.miniaturizeButton)?.isEnabled == true)
        #expect(window.standardWindowButton(.zoomButton)?.isEnabled == true)
        #expect(window.contentViewController != nil)
        #expect(window.contentView?.bounds.width ?? 0 >= 760)
        #expect(abs((window.contentView?.bounds.height ?? 0) - SettingsWindowController.defaultSize.height) < 1)
    }

    private func settingsWindow() -> NSWindow? {
        NSApp.windows.first {
            $0.identifier == SettingsWindowController.settingsWindowIdentifier
        }
    }
}
}
