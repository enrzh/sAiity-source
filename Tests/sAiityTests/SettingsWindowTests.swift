import AppKit
import Carbon.HIToolbox
import Observation
import Testing

@testable import sAiity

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

    @Test("load health uses the frozen asset, clears only on a real load, and ignores absent files")
    func loadHealthBindsFrozenSyntheticAsset() async throws {
        let defaults = UserDefaults.standard
        let keys = ["customLLMModels", "cleanupModelFile", "qwenModelFile", "assetLoadFailures"]
        let previous = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in previous { defaults.set(value, forKey: key) } }
        let model = LocalModel(source: .importedFile, file: "gemma-health-\(UUID().uuidString).gguf",
            label: "Synthetic cleanup fixture", bytes: 4, recommended: false, note: "", licence: "test")
        let id = AssetID.llm(file: model.file) // Frozen before any loader await/selection change.
        try FileManager.default.createDirectory(at: LocalModel.directory, withIntermediateDirectories: true)
        try Data("fake".utf8).write(to: model.localURL)
        defer { try? FileManager.default.removeItem(at: model.localURL) }
        LocalModel.custom = LocalModel.custom + [model]
        LocalModel.cleanupSelected = model
        let otherHealth = LoadHealth.all
        var calls = 0
        do {
            let _: Int = try await LocalGeneration.loadModel(assetID: id, {
                calls += 1
                await Task.yield()
                LocalModel.cleanupSelected = nil // An asset selected later must not inherit this failure.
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

        try FileManager.default.removeItem(at: model.localURL)
        let beforeMissing = LoadHealth.all
        do {
            let _: Int = try await LocalGeneration.loadModel(assetID: id, { calls += 1; throw CocoaError(.fileReadCorruptFile) },
                onTiming: { _ in })
        } catch {}
        #expect(calls == 3 && LoadHealth.all == beforeMissing) // Not installed, even though loader threw.
    }
}

extension SavedTranscriptOperationTests.SettingsWindowTests {
    @Test("Delete refuses a busy runtime before cancellation, release or unlink")
    func deletionRefusesBusyRuntime() async throws {
        let scratch = try #require(ProcessInfo.processInfo.environment["CODEX_TASK_TMP"])
        let file = URL(fileURLWithPath: scratch).appendingPathComponent("busy-model-\(UUID().uuidString).gguf")
        try Data("fake".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let session = CaptionSession.shared
        let saved = session.releaseModels
        let removing = session.isRemovingModels
        defer { session.releaseModels = saved; session.setRemovingModels(removing) }
        var releases = 0
        session.releaseModels = { releases += 1 }
        let asset = ModelAsset(id: "test.busy", family: .cleanup, title: "Synthetic", detail: "",
            recommended: false, licence: nil, advertisedBytes: 4, storage: .file(file, expectedBytes: 4),
            removal: .remove(file), use: .never, install: nil)
        let state = AppState()
        await state.delete(asset, prepareForCleanup: { false })
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(state.modelError != nil && releases == 0 && !session.isRemovingModels)
    }

    @Test("Forget keeps custom metadata until native release and uses the guarded removal path")
    func forgetWaitsForNativeBeforeMetadata() async throws {
        let defaults = UserDefaults.standard
        let keys = ["customLLMModels", "cleanupModelFile", "qwenModelFile", "assetLoadFailures", "translationEngine"]
        let previous = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in previous { defaults.set(value, forKey: key) } }
        let model = LocalModel(source: .importedFile, file: "gemma-forget-\(UUID().uuidString).gguf",
            label: "Synthetic", bytes: 4, recommended: false, note: "", licence: "test")
        try FileManager.default.createDirectory(at: LocalModel.directory, withIntermediateDirectories: true)
        try Data("fake".utf8).write(to: model.localURL)
        defer { try? FileManager.default.removeItem(at: model.localURL) }
        LocalModel.custom += [model]
        let state = AppState()
        state.llmModel = model
        let session = CaptionSession.shared
        let saved = session.releaseModels, removing = session.isRemovingModels
        defer { session.releaseModels = saved; session.setRemovingModels(removing) }
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.yield(()); gate.continuation.finish() }
        var releaseEntered = false, finished = false
        session.releaseModels = {
            releaseEntered = true
            #expect(session.isRemovingModels)
            #expect(LocalModel.custom.contains { $0.file == model.file })
            #expect(state.llmModel?.file == model.file)
            for await _ in gate.stream { break }
        }
        let forget = Task { await state.forgetCustomModel(model); finished = true }
        let deadline = ContinuousClock.now + .seconds(2)
        while !releaseEntered, !finished, ContinuousClock.now < deadline { await Task.yield() }
        #expect(releaseEntered && !finished)
        if releaseEntered { #expect(FileManager.default.fileExists(atPath: model.localURL.path)) }
        gate.continuation.yield(())
        gate.continuation.finish()
        await forget.value
        #expect(state.modelError == nil && !session.isRemovingModels)
        #expect(!LocalModel.custom.contains { $0.file == model.file })
        #expect(state.llmModel == nil && LocalModel.cleanupSelected == nil)
        #expect(!FileManager.default.fileExists(atPath: model.localURL.path))
    }

    @Test("unselected old warm owner drains before unlink and keeps removal admission closed")
    func oldWarmOwnerDrainsBeforeUnlink() async throws {
        let scratch = try #require(ProcessInfo.processInfo.environment["CODEX_TASK_TMP"])
        let file = URL(fileURLWithPath: scratch)
            .appendingPathComponent("old-warm-\(UUID().uuidString).gguf")
        try Data("fake".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let defaults = UserDefaults.standard
        let keys = ["asrEngine", "translationEngine",
                    "translateTo",
                    CaptionStyle.key,
                    "cleanupModelFile", "qwenModelFile", "assetLoadFailures"]
        let previous = keys.map { ($0, defaults.object(forKey: $0)) }
        let session = CaptionSession.shared
        let previousRelease = session.releaseModels
        let wasRunning = session.isRunning, wasStopping = session.isStopping
        let wasRemoving = session.isRemovingModels
        try #require(!wasRemoving && !session.isProcessingTranscript)
        defer {
            session.releaseModels = previousRelease
            session.setRunning(wasRunning, stopping: wasStopping)
            session.setRemovingModels(wasRemoving)
            for (key, value) in previous { defaults.set(value, forKey: key) }
        }
        session.setRunning(false)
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
        let asset = ModelAsset(id: "test.old-warm.\(UUID().uuidString)", family: .cleanup,
            title: "Synthetic old warm owner", detail: "", recommended: false, licence: nil,
            advertisedBytes: 4, storage: .file(file, expectedBytes: 4),
            removal: .remove(file), use: .never, install: nil,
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

    @Test("transcript content is available while summary-language analysis is still pending")
    func transcriptDisplaysBeforeLanguageAnalysis() async throws {
        try await TranscriptTestLibrary.withTemporaryDirectory { root in
            let lines = [Segment(i: 0, t0: 0, t1: 1, text: "Synthetic original 日本語", loc: "ja", tr: "Synthetic translation", trLoc: "en", words: nil)]
            let session = try TranscriptStore.saveSession(lines, locale: "ja", translateTo: "en", in: root)
            let (gate, release) = AsyncStream<[String]>.makeStream()
            var entered = false
            var displayed: [Segment] = []
            var analyzed: [String]?
            let loading = Task {
                await TranscriptViewerSheet.load(session: session, analyze: { _ in
                    await MainActor.run { entered = true }
                    for await codes in gate { return codes }
                    return []
                }, content: { displayed = $0; #expect($1 == nil) }, languages: { analyzed = $0 })
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while !entered, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
            #expect(entered)
            #expect(displayed.map(\.text) == lines.map(\.text))
            #expect(displayed.map(\.tr) == lines.map(\.tr))
            #expect(analyzed == nil)
            release.yield(["ja"]); release.finish()
            await loading.value
            #expect(analyzed == ["ja"])
        }
    }

    @Test("closing a transcript cancels its detached language analysis")
    func transcriptClosingCancelsLanguageAnalysis() async throws {
        try await TranscriptTestLibrary.withTemporaryDirectory { root in
            let session = try TranscriptStore.saveSession([Segment(i: 0, t0: 0, t1: 1, text: "Synthetic test", loc: "en", tr: nil, trLoc: nil, words: nil)], locale: "en", translateTo: nil, in: root)
            let (gate, release) = AsyncStream<[String]>.makeStream()
            var entered = false
            var cancelled = false
            var publishedLanguages = false
            let loading = Task {
                await TranscriptViewerSheet.load(session: session, analyze: { _ in
                    await MainActor.run { entered = true }
                    for await codes in gate { return codes }
                    await MainActor.run { cancelled = Task.isCancelled }
                    return []
                }, content: { _, _ in }, languages: { _ in publishedLanguages = true })
            }
            var deadline = ContinuousClock.now + .seconds(2)
            while !entered, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
            #expect(entered)
            loading.cancel()
            deadline = ContinuousClock.now + .seconds(2)
            while !cancelled, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
            #expect(cancelled)
            #expect(!publishedLanguages)
            release.finish()
            await loading.value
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
                await TranscriptViewerSheet.load(session: session, content: { loaded, _ in
                    ready = began.duration(to: .now)
                    #expect(loaded.map(\.text) == lines.map(\.text))
                    #expect(loaded.map(\.tr) == lines.map(\.tr))
                }, languages: { #expect($0 == ["en"]) })
                print("SYLLIVRA_PERF transcript lines=2000 run=\(run) ready=\(ready) total=\(began.duration(to: .now))")
            }
        }
    }

    @Test("search opens the selected transcript at its actual matched segment")
    func dupSearchCarriesSegmentAnchor() {
        let state = AppState()
        let session = SessionRef(id: "synthetic", url: URL(fileURLWithPath: "/tmp/saiity-synthetic-unwritten"),
                                 meta: .init(id: "synthetic", startedAt: Date(), locale: "ja", translateTo: nil))
        state.openTranscript(session, revealing: 47)
        #expect(state.transcriptToOpen?.id == session.id)
        #expect(state.transcriptSegmentToReveal == 47)
    }

    @Test("normal transcript open clears a previous search anchor")
    func dupSearchNormalOpenClearsAnchor() {
        let state = AppState()
        let session = SessionRef(id: "synthetic", url: URL(fileURLWithPath: "/tmp/saiity-synthetic-unwritten"),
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
        let defaults = UserDefaults.standard
        let keys = ["captionClickThrough", "announceCaptions", CaptionSpeakerTracker.preferenceKey]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer {
            for (key, value) in saved {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        let state = AppState()
        let properties: [(String, ReferenceWritableKeyPath<AppState, Bool>)] = [
            ("captionClickThrough", \.captionClickThrough),
            ("announceCaptions", \.announceCaptions),
            (CaptionSpeakerTracker.preferenceKey, \.identifyCaptionSpeakers)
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

    @Test("settings keeps the everyday destinations separate")
    func settingsNavigationIsCompact() {
        #expect(SettingsPane.allCases == [.setup, .captions, .library, .transcripts])
        #expect(SettingsPane.setup.windowTitle == "General")
    }

    @Test("interrupted download cleanup preserves completed models")
    func interruptedDownloadCleanupPreservesCompletedModels() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("saiity-interrupted-test-\(UUID().uuidString)")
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
        let freed = await state.clearInterruptedDownloads(includeRetired: false)

        #expect(freed == 2048)
        #expect(!FileManager.default.fileExists(atPath: partialURL.path))
        #expect(FileManager.default.fileExists(atPath: completeURL.path))
    }

    @Test("legacy Qwen translation selections fall back to MADLAD")
    func legacyQwenSelectionDoesNotRemainInVisiblePicker() {
        let defaults = UserDefaults.standard
        let keys = ["translationEngine"]
        let snapshot = keys.map { ($0, defaults.object(forKey: $0)) }
        defer {
            snapshot.forEach { key, value in
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(TranslationEngine.qwen.rawValue, forKey: "translationEngine")
        #expect(TranslationEngine.visibleSelection(TranslationEngine.selected) == nil)
        #expect(TranslationEngine.effective == .madlad)
    }

    @Test("an explicitly requested translation target wins over the captions target")
    func requestedPreparationTargetIsIndependent() {
        #expect(AppDelegate.translationTargetForPreparation(
            captionsTarget: nil,
            requestedTarget: "de") == "de")
        #expect(AppDelegate.translationTargetForPreparation(
            captionsTarget: "fr",
            requestedTarget: "de") == "de")
        #expect(AppDelegate.translationTargetForPreparation(
            captionsTarget: "fr",
            requestedTarget: nil) == "fr")
    }

    @Test("recognition deletion releases the backend without a selected engine")
    func recognitionDeletionReleasesBackendWithoutSelectedEngine() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saiity-delete-\(UUID().uuidString)", isDirectory: true)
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
        let keys = ["asrEngine", "translateTo", CaptionStyle.key]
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
        let previousRunning = CaptionSession.shared.isRunning
        CaptionSession.shared.releaseModels = { released += 1 }
        CaptionSession.shared.setRunning(false)
        defer {
            CaptionSession.shared.releaseModels = previousRelease
            CaptionSession.shared.setRunning(previousRunning)
        }

        await state.delete(asset)

        #expect(released == 1)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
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
        let keys = ["asrEngine", "translateTo", CaptionStyle.key]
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
