import Foundation
import Testing

@testable import Syllivra

/// The registry's job is to be right about paths and install state. Both fail
/// silently: a wrong removal path deletes someone else's model, and a wrong
/// install check either re-downloads gigabytes or loads a model that isn't there.
@MainActor
struct ModelRegistryTests {
    @Test("No asset can delete the models root")
    func removalNeverTargetsTheRoot() {
        // The bug this locks down: Nemotron's directory constant WAS the shared
        // models root, so "delete Nemotron" resolved to the parent of
        // madlad and the other models — 6.9 GB, one click, no confirmation. It was
        // unreachable only because the engine picker had a single case.
        let root = ModelRegistry.root.standardizedFileURL
        for asset in ModelRegistry.assets() {
            let target = asset.directory.standardizedFileURL
            #expect(target != root, "\(asset.id) would delete the entire models root")
            #expect(target.path.hasPrefix(root.path + "/"),
                    "\(asset.id) removes \(target.path), which is outside the models root")
        }
    }

    @Test("Every downloadable asset is represented exactly once")
    func catalogueIsCompleteAndUnique() {
        let assets = ModelRegistry.assets()
        let ids = assets.map(\.id)
        #expect(Set(ids).count == ids.count, "duplicate asset ids: \(ids)")

        // MADLAD is the reason this test exists: it was downloadable, 1.86 GB,
        // and had no row anywhere in the app.
        for expected in ["asr.nemotron.fast", "mt.madlad"] {
            #expect(ids.contains(expected), "missing asset \(expected)")
        }
        #expect(ids.filter { $0.hasPrefix("asr.") } == [AssetID.speech],
                "exactly one speech model; the 2240 ms tier is gone")
        #expect(!ids.contains("captions.speakers.lseend"), "speaker identification was removed; a stale asset remains")
        #expect(!ids.contains { $0.contains("diarization") }, "a retired diarization asset remains")
        // Apple went the same way: its translator needed no download but could
        // only reach the pairs macOS had, and it kept a whole second code path
        // alive for one engine.
        #expect(!ids.contains { $0.contains("apple") }, "Apple was removed; a stale asset remains")
    }

    @Test("Everything the app downloads can be downloaded and deleted from the UI")
    func ourAssetsAreFullyManageable() {
        for asset in ModelRegistry.assets() {
            #expect(asset.install != nil, "\(asset.id) has no download path")
        }
    }

    @Test("Install state needs a completion marker, not just bytes")
    func partialDownloadsAreNotReportedAsInstalled() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("syllivra-registry-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let asset = ModelAsset(
            id: "test", family: .translation, title: "T", detail: "",
            recommended: false, licence: nil, advertisedBytes: nil,
            directory: tmp, markers: ["weights.bin"],
            install: nil)

        // Bytes present, marker absent — an interrupted download. Reporting this
        // as installed is what made the app load models that were not there.
        try Data(repeating: 0, count: 2048).write(to: tmp.appendingPathComponent("tokenizer.json"))
        var s = ModelRegistry.status(of: asset)
        #expect(!s.isInstalled)
        #expect(s.isPartial)
        #expect(s.bytesOnDisk > 0)

        try Data(repeating: 0, count: 16).write(to: tmp.appendingPathComponent("weights.bin"))
        s = ModelRegistry.status(of: asset)
        #expect(s.isInstalled)
        #expect(!s.isPartial)
    }

    @Test("The speech model deletes its own variant directory, never the shared parent")
    func speechModelOwnsOnlyItsVariant() {
        let dir = SpeechModel.asset().directory.path
        #expect(dir.hasSuffix("nemotron-multilingual/multilingual/1120ms"), "\(dir) is not the 1120 ms variant")
        #expect(SpeechModel.asset().advertisedBytes == SpeechModel.downloadBytes)
    }

    @Test("Nemotron's install check is not satisfied by another model's metadata")
    func nemotronDoesNotSeeOtherModelsMarkers() {
        // Every .mlmodelc bundle ships a metadata.json, and the old check
        // scanned the whole tree for any file with that name — so three other
        // bundles made the app believe Nemotron was installed.
        let marker = SpeechModel.directory()
            .appendingPathComponent("metadata.json")
        #expect(marker.path.contains("nemotron-multilingual"))
        #expect(SpeechModel.isInstalled()
                == (SpeechModel.hasCompletionMarker()
                    && SpeechModel.hasCompleteRuntimeFiles()))
        #expect(SpeechModel.hasCompletionMarker()
                == FileManager.default.fileExists(
                    atPath: SpeechModel.completionMarkerURL().path))
    }

    // MARK: - The speech model's files (FluidAudio 0.15.5)

    private static func scratch() throws -> URL { try SpeechModelFixture.scratch() }
    nonisolated private static func write(_ names: [String], in base: URL, chunkMs: Int = SpeechModel.chunkMs) throws {
        try SpeechModelFixture.write(names, in: base, chunkMs: chunkMs)
    }
    nonisolated private static var installedTree: [String] { SpeechModelFixture.installedTree }
    private static func speechAsset(base: URL) -> ModelAsset { SpeechModel.asset(base: base) }
    private static let marker = SpeechModel.completionMarker

    @Test("The speech model needs exactly the files FluidAudio 0.15.5 loads, plus the marker")
    func speechModelFileList() throws {
        var expected = ["metadata.json", "tokenizer.json"]
        for bundle in ["encoder", "decoder", "joint", "decoder_joint"] {
            expected += ["coremldata.bin", "model.mil", "weights/weight.bin"].map { "\(bundle).mlmodelc/\($0)" }
        }
        #expect(SpeechModel.requiredRuntimeFiles.sorted() == expected.sorted())
        #expect(!SpeechModel.requiredRuntimeFiles.contains { $0.hasPrefix("encoder_v2") },
                "0.15.5 never opens encoder_v2")
        #expect(!SpeechModel.requiredRuntimeFiles.contains { $0.hasPrefix("preprocessor") },
                "the mel front-end is native Swift; the CoreML preprocessor is not loaded")
        #expect(SpeechModel.downloadBytes == 664_144_423, "the published 1120 ms variant, measured")
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }

        try Self.write(Self.installedTree, in: base)
        #expect(!SpeechModel.isInstalled(base: base), "files without the marker are a transfer in progress")
        SpeechModel.markInstalled(base: base)
        #expect(SpeechModel.isInstalled(base: base))
        let status = ModelRegistry.status(of: Self.speechAsset(base: base))
        #expect(status.isInstalled && !status.isPartial && status.stagingBytes == 0)
        #expect(ModelRegistry.orphanedFiles(in: base, assets: [Self.speechAsset(base: base)]).isEmpty,
                "a fresh download lists nothing as old files")
    }

    /// The folder every existing install has today: what FluidAudio 0.15.5's
    /// variant download wrote, plus this app's marker.
    @Test("An install made with FluidAudio 0.15.5 (encoder.mlmodelc + marker) is installed, with nothing old")
    func existingInstallIsInstalled() throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        try Self.write(Self.installedTree + [Self.marker], in: base)
        #expect(SpeechModel.isInstalled(base: base))
        let status = ModelRegistry.status(of: Self.speechAsset(base: base))
        #expect(status.isInstalled && !status.isPartial)
        #expect(status.interruptedBytes == 0)
        #expect(status.bytesOnDisk == Int64(Self.installedTree.count * SpeechModelFixture.fileBytes))
        #expect(ModelRegistry.orphanedFiles(in: base, assets: [Self.speechAsset(base: base)]).isEmpty)
    }

    @Test("Missing weights are not installed even with the marker: model.mil arrives before weight.bin")
    func missingWeightsAreNotInstalled() throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        try Self.write(Self.installedTree.filter { $0 != "encoder.mlmodelc/weights/weight.bin" } + [Self.marker], in: base)
        #expect(!SpeechModel.isInstalled(base: base))
        let status = ModelRegistry.status(of: Self.speechAsset(base: base))
        #expect(!status.isInstalled && status.isPartial)
    }

    /// A build on FluidAudio 0.18.6 fetched encoder_v2 and deleted the
    /// encoder after a successful upgrade.
    @Test("A tree whose encoder a 0.18.6 build replaced needs one download; encoder_v2 is old files")
    func encoderV2OnlyTreeIsPartial() async throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        let withoutEncoder = Self.installedTree.filter { !$0.hasPrefix("encoder.mlmodelc") }
        try Self.write(withoutEncoder + SpeechModelFixture.encoderV2 + [Self.marker], in: base)
        let assets = [Self.speechAsset(base: base)]
        #expect(!SpeechModel.isInstalled(base: base))
        let status = ModelRegistry.status(of: assets[0])
        #expect(!status.isInstalled && status.isPartial, "the next action is one download of what is missing")
        #expect(status.bytesOnDisk == Int64(withoutEncoder.count * SpeechModelFixture.fileBytes),
                "encoder_v2 is not counted as part of the model")
        #expect(ModelRegistry.orphanedFiles(in: base, assets: assets).map(\.name)
                == ["nemotron-multilingual/multilingual/1120ms/encoder_v2.mlmodelc"])

        let fetches = FetchCounter()
        _ = try await SpeechModel.ensureInstalled(base: base, coordinator: DownloadCoordinator(), fetch: { root, _ in
            await fetches.bump()
            try SpeechModelFixture.write(Self.installedTree.filter { $0.hasPrefix("encoder.mlmodelc") }, in: root)
        }, progress: { _ in })
        #expect(await fetches.value == 1)
        #expect(SpeechModel.isInstalled(base: base))
        #expect(ModelRegistry.orphanedFiles(in: base, assets: assets).map(\.name)
                == ["nemotron-multilingual/multilingual/1120ms/encoder_v2.mlmodelc"],
                "old files are the user's to delete, not the download's")
    }

    @Test("An install with only the removed 2240 ms model is not installed, and its folder is old files")
    func balancedOnlyInstallIsOldFiles() throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        try Self.write(Self.installedTree + [Self.marker], in: base, chunkMs: 2240)
        let assets = [Self.speechAsset(base: base)]
        #expect(!SpeechModel.isInstalled(base: base))
        let status = ModelRegistry.status(of: assets[0])
        #expect(!status.isInstalled && !status.isPartial, "nothing of the 1120 ms model is there: plain Download")
        let old = "nemotron-multilingual/multilingual/2240ms"
        #expect(ModelRegistry.orphanedFiles(in: base, assets: assets).map(\.name) == [old])
        #expect(ModelRegistry.orphanedFiles(in: base, assets: assets).first?.bytes
                == Int64(Self.installedTree.count * SpeechModelFixture.fileBytes))
        // Not reachable through the real registry either: the 2240 ms folder
        // is no current asset's.
        #expect(!ModelRegistry.assets().contains { $0.directory.path.hasSuffix("2240ms") })
        #expect(ModelRegistry.removeOrphan(named: old, in: base, assets: assets))
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent(old).path))
        #expect(ModelRegistry.orphanedFiles(in: base, assets: assets).isEmpty)
    }

    @Test("encoder_v2 beside a complete install is listed as old files, and only it can go")
    func strayEncoderV2IsListedAsOldFiles() throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        try Self.write(Self.installedTree + SpeechModelFixture.encoderV2 + [Self.marker], in: base)
        let assets = [Self.speechAsset(base: base)]
        #expect(SpeechModel.isInstalled(base: base))
        let orphans = ModelRegistry.orphanedFiles(in: base, assets: assets)
        let old = "nemotron-multilingual/multilingual/1120ms/encoder_v2.mlmodelc"
        #expect(orphans.map(\.name) == [old])
        #expect(orphans.first?.bytes == Int64(SpeechModelFixture.encoderV2.count * SpeechModelFixture.fileBytes))
        let status = ModelRegistry.status(of: assets[0])
        #expect(status.isInstalled && !status.isPartial && status.interruptedBytes == 0,
                "an old file beside the model does not make it look partially downloaded")
        #expect(status.bytesOnDisk == Int64(Self.installedTree.count * SpeechModelFixture.fileBytes),
                "the model's size counts its own files, not encoder_v2 beside them")

        // Nothing owned can be removed through the old-files path.
        for name in ["nemotron-multilingual", "nemotron-multilingual/multilingual",
                     "nemotron-multilingual/multilingual/1120ms",
                     "nemotron-multilingual/multilingual/1120ms/encoder.mlmodelc",
                     "nemotron-multilingual/multilingual/1120ms/preprocessor.mlmodelc",
                     "nemotron-multilingual/multilingual/1120ms/" + Self.marker,
                     "nemotron-multilingual/multilingual/1120ms/encoder_v2.mlmodelc/../encoder.mlmodelc",
                     "nemotron-multilingual//multilingual/1120ms/encoder_v2.mlmodelc"] {
            #expect(!ModelRegistry.removeOrphan(named: name, in: base, assets: assets), "\(name)")
        }
        #expect(ModelRegistry.removeOrphan(named: old, in: base, assets: assets))
        #expect(ModelRegistry.orphanedFiles(in: base, assets: assets).isEmpty)
        #expect(SpeechModel.isInstalled(base: base))
    }

    @Test("Old files are never found through a symlinked directory")
    func orphanWalkDoesNotFollowSymlinks() throws {
        let base = try Self.scratch()
        let outside = base.deletingLastPathComponent().appendingPathComponent("outside")
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("multilingual/1120ms/encoder_v2.mlmodelc"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("nemotron-multilingual"),
                                                   withDestinationURL: outside)
        let assets = [Self.speechAsset(base: base)]
        let orphans = ModelRegistry.orphanedFiles(in: base, assets: assets)
        #expect(orphans.map(\.name) == ["nemotron-multilingual"], "the link itself, not what it points at")
        #expect(!ModelRegistry.removeOrphan(named: "nemotron-multilingual/multilingual/1120ms/encoder_v2.mlmodelc",
                                            in: base, assets: assets))
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("multilingual/1120ms/encoder_v2.mlmodelc").path))
        #expect(ModelRegistry.stagingFiles(of: assets[0]).isEmpty)
    }

    @Test("The download fetches the variant's own files only: not encoder_v2, not packages")
    func fetchFilter() {
        let dir = "multilingual/1120ms"
        for kept in [dir, "\(dir)/metadata.json", "\(dir)/tokenizer.json", "\(dir)/encoder.mlmodelc",
                     "\(dir)/encoder.mlmodelc/weights/weight.bin", "\(dir)/decoder_joint.mlmodelc/model.mil",
                     "\(dir)/preprocessor.mlmodelc/coremldata.bin"] {
            #expect(!SpeechModel.skipsHubPath(kept), "\(kept)")
        }
        for skipped in ["\(dir)/encoder_v2.mlmodelc", "\(dir)/encoder_v2.mlmodelc/weights/weight.bin",
                        "\(dir)/encoder.mlpackage", "\(dir)/joint_noencproj_batched.mlmodelc"] {
            #expect(SpeechModel.skipsHubPath(skipped), "\(skipped)")
        }
    }

    @Test("The download marks the model installed only when every runtime file arrived")
    func downloadVerifiesWhatItFetched() async throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        // Cut off inside the encoder: its program is there, its weights are not.
        let missing = "encoder.mlmodelc/weights/weight.bin"
        try Self.write(Self.installedTree.filter { $0 != missing } + SpeechModelFixture.encoderV2, in: base)

        // A fetch that returns without delivering the files is an error, not
        // an install.
        await #expect(throws: SpeechModel.IncompleteDownload.self) {
            try await SpeechModel.download(base: base, fetch: { _, _ in }, progress: { _ in })
        }
        #expect(!SpeechModel.isInstalled(base: base))
        #expect(!SpeechModel.hasCompletionMarker(base: base), "no marker for an unverified tree")

        try await SpeechModel.download(base: base, fetch: { root, progress in
            try SpeechModelFixture.write([missing], in: root)
            progress(1)
        }, progress: { _ in })
        #expect(SpeechModel.isInstalled(base: base))
        let dir = SpeechModel.directory(base: base)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("encoder_v2.mlmodelc").path),
                "the download deletes nothing; old files are listed for the user")
    }

    @Test("Start uses an installed model without any download, even with transfers refused")
    func installedModelNeverTouchesTheNetwork() async throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        let fetches = FetchCounter()
        let fetch: SpeechModel.VariantFetch = { root, _ in
            await fetches.bump()
            try SpeechModelFixture.write(Self.installedTree, in: root)
        }

        // The shape of every existing install: loads with downloads refused at
        // the shared boundary, through the real FluidAudio fetch, too.
        try Self.write(Self.installedTree + [Self.marker], in: base)
        try await DownloadCoordinator.$downloadsAllowed.withValue(false) {
            for _ in 0..<3 {
                let dir = try await SpeechModel.ensureInstalled(base: base, coordinator: DownloadCoordinator(),
                                                                progress: { _ in })
                #expect(dir == SpeechModel.directory(base: base))
                _ = try await SpeechModel.ensureInstalled(base: base, coordinator: DownloadCoordinator(),
                                                          fetch: fetch, progress: { _ in })
            }
        }
        #expect(await fetches.value == 0, "an installed model was fetched")

        // A partial tree is the one case that fetches, exactly once.
        try FileManager.default.removeItem(at: SpeechModel.directory(base: base)
            .appendingPathComponent("tokenizer.json"))
        await #expect(throws: (any Error).self) {
            try await DownloadCoordinator.$downloadsAllowed.withValue(false) {
                _ = try await SpeechModel.ensureInstalled(base: base, coordinator: DownloadCoordinator(),
                                                          fetch: fetch, progress: { _ in })
            }
        }
        #expect(await fetches.value == 0, "a refused transfer never reached the fetch")
        for _ in 0..<3 {
            _ = try await SpeechModel.ensureInstalled(base: base, coordinator: DownloadCoordinator(),
                                                      fetch: fetch, progress: { _ in })
        }
        #expect(await fetches.value == 1)
        #expect(SpeechModel.isInstalled(base: base))
    }

    private func orphanFixture() throws -> (root: URL, outside: URL, assets: [ModelAsset]) {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("syllivra-orphans-\(UUID().uuidString)")
        let root = scratch.appendingPathComponent("Models")
        let outside = scratch.appendingPathComponent("outside")
        let fm = FileManager.default
        for dir in ["madlad/int4", "nemotron-multilingual/multilingual", "retired-a", "retired-b", "Sessions", ".incomplete"] {
            try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(count: 10).write(to: root.appendingPathComponent("retired-a/old.gguf"))
        try Data(count: 5).write(to: root.appendingPathComponent("stray.gguf"))
        try Data(count: 3).write(to: root.appendingPathComponent("kept.bin.part"))
        try Data(count: 100).write(to: outside.appendingPathComponent("keep.bin"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        func asset(_ id: String, _ url: URL) -> ModelAsset {
            ModelAsset(id: id, family: .translation, title: id, detail: "", recommended: false, licence: nil,
                       advertisedBytes: nil, directory: url, markers: [], install: nil)
        }
        let madlad = root.appendingPathComponent("madlad")
        let nemotron = root.appendingPathComponent("nemotron-multilingual/multilingual/2240ms")
        let kept = root.appendingPathComponent("kept.bin")
        return (root, outside, [asset("m", madlad),
                                asset("n", nemotron),
                                asset("k", kept)])
    }

    @Test("Entries under the models root that no current asset owns are listed as old files")
    func orphansAreListed() throws {
        let fixture = try orphanFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root.deletingLastPathComponent()) }
        let orphans = ModelRegistry.orphanedFiles(in: fixture.root, assets: fixture.assets)
        #expect(orphans.map(\.name) == ["link", "retired-a", "retired-b", "stray.gguf"])
        #expect(orphans.first { $0.name == "retired-a" }?.bytes == 10)
        #expect(orphans.first { $0.name == "stray.gguf" }?.bytes == 5)
        #expect(orphans.first { $0.name == "link" }?.bytes == 0, "a symlink is sized as the link")
        let owned = ModelRegistry.ownedTopLevelNames(of: ModelRegistry.assets(), in: ModelRegistry.root)
        #expect(owned.isSuperset(of: ["madlad", "nemotron-multilingual"]))
        // The removed speaker model's folder is no longer owned, so an
        // existing download is offered as old model files.
        #expect(!owned.contains("caption-speakers"))
    }

    @Test("Deleting an old entry never reaches the root, a kept asset, Sessions or a symlink target")
    func orphanRemovalIsConfined() throws {
        let fixture = try orphanFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root.deletingLastPathComponent()) }
        let fm = FileManager.default
        for name in ["", ".", "..", "../outside", "madlad", "nemotron-multilingual", "kept.bin.part",
                     "Sessions", ".incomplete", "missing"] {
            #expect(!ModelRegistry.removeOrphan(named: name, in: fixture.root, assets: fixture.assets), "\(name)")
        }
        #expect(fm.fileExists(atPath: fixture.root.appendingPathComponent("madlad/int4").path))
        #expect(fm.fileExists(atPath: fixture.root.appendingPathComponent("Sessions").path))
        #expect(fm.fileExists(atPath: fixture.root.appendingPathComponent("kept.bin.part").path))
        #expect(fm.fileExists(atPath: fixture.outside.path))

        #expect(ModelRegistry.removeOrphan(named: "link", in: fixture.root, assets: fixture.assets))
        #expect((try? fm.destinationOfSymbolicLink(atPath: fixture.root.appendingPathComponent("link").path)) == nil)
        #expect(fm.fileExists(atPath: fixture.outside.appendingPathComponent("keep.bin").path))
        for name in ["retired-a", "retired-b", "stray.gguf"] {
            #expect(ModelRegistry.removeOrphan(named: name, in: fixture.root, assets: fixture.assets))
            #expect(!fm.fileExists(atPath: fixture.root.appendingPathComponent(name).path))
        }
        #expect(ModelRegistry.orphanedFiles(in: fixture.root, assets: fixture.assets).isEmpty)
        #expect(fm.fileExists(atPath: fixture.root.path))
    }
}

@Suite("Download coordination")
struct DownloadCoordinatorTests {

    @Test("Offline benchmark policy refuses a transfer at the shared download boundary")
    func offlinePolicyNeverStartsTransfer() async {
        let counter = Counter()
        let coordinator = DownloadCoordinator()
        var refused = false
        do {
            try await DownloadCoordinator.$downloadsAllowed.withValue(false) {
                try await coordinator.run("synthetic.offline") { await counter.bumpAndWait() }
            }
        } catch { refused = true }
        #expect(refused)
        #expect(await counter.value == 0)
        // No transfer stayed registered: model removal, which needs none, is admitted.
        #expect(await coordinator.beginModelRemoval())
        await coordinator.endModelRemoval()
    }

    /// The defect: two callers wanting the same model each ran their own
    /// transfer. One run, two callers.
    @Test("A second caller joins the transfer instead of starting another")
    func secondCallerJoins() async throws {
        let counter = Counter()
        let c = DownloadCoordinator()
        async let a: Void = c.run("test.asset") { await counter.bumpAndWait() }
        async let b: Void = c.run("test.asset") { await counter.bumpAndWait() }
        _ = try await (a, b)
        #expect(await counter.value == 1, "the work ran more than once")
    }

    @Test("Different assets are not serialised against each other")
    func differentAssetsRunTogether() async throws {
        let counter = Counter()
        let c = DownloadCoordinator()
        async let a: Void = c.run("one") { await counter.bumpAndWait() }
        async let b: Void = c.run("two") { await counter.bumpAndWait() }
        _ = try await (a, b)
        // Two assets, two runs. A single global slot would still give 2 here,
        // so this pins intent rather than mechanism: nothing queues.
        #expect(await counter.value == 2)
    }

    @Test("A finished transfer is forgotten, so the next call really runs")
    func slotIsReleased() async throws {
        let counter = Counter()
        let c = DownloadCoordinator()
        try await c.run("test.asset") { await counter.bumpAndWait() }
        // Give the actor's cleanup hop a chance to land before asking again.
        try await Task.sleep(for: .milliseconds(50))
        try await c.run("test.asset") { await counter.bumpAndWait() }
        #expect(await counter.value == 2, "the id was never released")
    }

    /// The bug this exists for: the first version joined with
    /// `try await task.value`, which is NOT a cancellation point for the
    /// awaiting task — a caller cancelled 0.5 s into a 3 s transfer returned
    /// normally at 3.25 s. Since `stopAsync()` cancels the session task and then
    /// awaits it, that hung Stop for the length of a 634 MB download.
    @Test("A cancelled caller stops waiting instead of blocking on the transfer")
    func cancelledCallerReturnsPromptly() async throws {
        let c = DownloadCoordinator()
        let started = Date()
        let waiter = Task<Bool, Never> {
            do {
                try await c.run("slow") { try await Task.sleep(for: .seconds(5)) }
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        try await Task.sleep(for: .milliseconds(150))
        waiter.cancel()
        let threw = await waiter.value
        let elapsed = Date().timeIntervalSince(started)
        #expect(threw, "a cancelled caller must be resumed, not left waiting")
        // The transfer takes 5 s; the margin absorbs a busy thread pool when the
        // whole suite runs in parallel.
        #expect(elapsed < 4.0, "took \(elapsed)s — the caller was blocked on the transfer")
    }

    /// The other half: one caller leaving must not abort a transfer somebody
    /// else is still waiting for.
    @Test("A transfer survives one of two callers cancelling")
    func othersKeepTheTransfer() async throws {
        let counter = Counter()
        let c = DownloadCoordinator()
        let stayer = Task<Bool, Never> {
            do { try await c.run("shared") { await counter.bumpAndWait() }; return true }
            catch { return false }
        }
        try await Task.sleep(for: .milliseconds(30))
        let leaver = Task<Void, Never> {
            try? await c.run("shared") { await counter.bumpAndWait() }
        }
        try await Task.sleep(for: .milliseconds(30))
        leaver.cancel()
        let finished = await stayer.value
        #expect(finished, "the remaining caller lost its transfer when the other left")
        #expect(await counter.value == 1)
    }

    /// Ids are constructed in one place now; the descriptors and the engines
    /// used to spell them separately, which is why the engines never used them.
    @Test("Asset ids match the descriptors that carry them")
    func idsAgreeWithDescriptors() {
        #expect(AssetID.madlad == "mt.madlad")
        let ids = Set(ModelRegistry.snapshot().map(\.asset.id))
        #expect(ids.contains(AssetID.madlad))
    }
}

/// Speech-model folders shaped like the real ones (file for file what
/// FluidAudio 0.15.5 writes for the 1120 ms variant), with small contents.
enum SpeechModelFixture {
    static let fileBytes = 7

    private static func bundle(_ name: String) -> [String] {
        ["analytics/coremldata.bin", "coremldata.bin", "model.mil", "weights/weight.bin"].map { "\(name).mlmodelc/\($0)" }
    }

    /// What the published variant has, without the marker.
    static let installedTree: [String] = ["decoder", "decoder_joint", "encoder", "joint", "preprocessor"]
        .flatMap(bundle) + ["metadata.json", "tokenizer.json"]

    /// What a build on FluidAudio 0.18.6 (or the spike) added.
    static let encoderV2 = bundle("encoder_v2")

    static func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("syllivra-nemotron-\(UUID().uuidString)/Models")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes `names` (relative to the variant directory) as small files.
    static func write(_ names: [String], in base: URL, chunkMs: Int = SpeechModel.chunkMs) throws {
        let dir = base.appendingPathComponent("nemotron-multilingual/multilingual/\(chunkMs)ms")
        for name in names {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data(count: name == SpeechModel.completionMarker ? 0 : fileBytes).write(to: url)
        }
    }
}

private actor FetchCounter {
    var value = 0
    func bump() { value += 1 }
}

private actor Counter {
    var value = 0
    func bumpAndWait() async {
        value += 1
        try? await Task.sleep(for: .milliseconds(80))
    }
}
