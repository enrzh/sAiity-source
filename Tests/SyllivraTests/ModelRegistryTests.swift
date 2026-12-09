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
            guard case .remove(let url) = asset.removal else {
                Issue.record("\(asset.id) has no removal path"); continue
            }
            let target = url.standardizedFileURL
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
        for expected in ["asr.nemotron", "asr.nemotron.fast", "mt.madlad"] {
            #expect(ids.contains(expected), "missing asset \(expected)")
        }
        #expect(ids.filter { $0 == CaptionSpeakerTracker.assetID }.count == 1,
                "the optional local speaker model must be represented exactly once")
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
            guard case .remove = asset.removal else {
                Issue.record("\(asset.id) has no delete path")
                continue
            }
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
            storage: .directory(tmp, markers: ["weights.bin"]),
            removal: .remove(tmp), use: .never, install: nil)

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

    @Test("The two Nemotron tiers are independent assets")
    func nemotronTiersAreIndependent() {
        // A tier is its own ~640 MB directory. Deleting Fast must not remove
        // Balanced, and neither may resolve to the shared parent.
        let tiers = ModelRegistry.assets().filter { $0.id.hasPrefix("asr.nemotron") }
        #expect(tiers.count == 2)
        let dirs = tiers.compactMap { a -> String? in
            guard case .remove(let url) = a.removal else { return nil }
            return url.path
        }
        #expect(Set(dirs).count == 2, "tiers share a removal directory: \(dirs)")
        for d in dirs {
            #expect(d.contains("ms"), "\(d) is not a variant directory")
            #expect(!d.hasSuffix("nemotron-multilingual"),
                    "\(d) would delete every tier at once")
        }
    }

    @Test("Nemotron's install check is not satisfied by another model's metadata")
    func nemotronDoesNotSeeOtherModelsMarkers() {
        // Every .mlmodelc bundle ships a metadata.json, and the old check
        // scanned the whole tree for any file with that name — so three other
        // bundles made the app believe Nemotron was installed.
        let marker = NemotronEngine.variantDirectory()
            .appendingPathComponent("metadata.json")
        #expect(marker.path.contains("nemotron-multilingual"))
        #expect(NemotronEngine.isDownloaded()
                == (NemotronEngine.hasCompletionMarker()
                    && NemotronEngine.hasCompleteRuntimeFiles()))
        #expect(NemotronEngine.hasCompletionMarker()
                == FileManager.default.fileExists(
                    atPath: NemotronEngine.completionMarkerURL().path))
    }

    // MARK: - The speech model's files (FluidAudio 0.18.6)

    private static func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("syllivra-nemotron-\(UUID().uuidString)/Models")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes `names` (relative to the variant directory) as small files.
    nonisolated private static func write(_ names: [String], in base: URL, chunkMs: Int = 1120) throws {
        let dir = NemotronEngine.variantDirectory(chunkMs: chunkMs, base: base)
        for name in names {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data(count: 7).write(to: url)
        }
    }

    /// What FluidAudio 0.18.6 downloads for the tier, and what 0.15.5 did.
    private static let freshTree = NemotronEngine.requiredRuntimeFiles + ["preprocessor.mlmodelc/model.mil"]
    private static let earlierTree = ["metadata.json", "tokenizer.json", "encoder.mlmodelc/model.mil",
                                      "decoder.mlmodelc/model.mil", "joint.mlmodelc/model.mil",
                                      "decoder_joint.mlmodelc/model.mil", "preprocessor.mlmodelc/model.mil",
                                      NemotronEngine.completionMarker]

    private static func speechAsset(base: URL, chunkMs: Int = 1120) -> ModelAsset {
        let dir = NemotronEngine.variantDirectory(chunkMs: chunkMs, base: base)
        return ModelAsset(id: "speech", family: .recognition, title: "Speech", detail: "", recommended: true,
                          licence: nil, advertisedBytes: NemotronEngine.downloadBytes,
                          storage: .directory(dir, markers: NemotronEngine.requiredRuntimeFiles
                                                + [NemotronEngine.completionMarker]),
                          removal: .remove(dir), use: .never, install: nil,
                          ownedEntries: NemotronEngine.ownedEntries)
    }

    @Test("The speech model needs encoder_v2 and every file FluidAudio loads, plus the marker")
    func speechModelFileList() throws {
        #expect(NemotronEngine.requiredRuntimeFiles.contains("encoder_v2.mlmodelc/model.mil"))
        #expect(!NemotronEngine.requiredRuntimeFiles.contains { $0.hasPrefix("encoder.mlmodelc") },
                "0.18.6 never opens encoder.mlmodelc once encoder_v2 is present")
        #expect(!NemotronEngine.requiredRuntimeFiles.contains { $0.hasPrefix("preprocessor") },
                "the mel front-end is native Swift; the CoreML preprocessor is not loaded")
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }

        try Self.write(Self.freshTree, in: base)
        #expect(!NemotronEngine.isDownloaded(chunkMs: 1120, base: base), "files without the marker are a transfer in progress")
        NemotronEngine.markDownloaded(chunkMs: 1120, base: base)
        #expect(NemotronEngine.isDownloaded(chunkMs: 1120, base: base))
        let status = ModelRegistry.status(of: Self.speechAsset(base: base))
        #expect(status.isInstalled && !status.isPartial)
        #expect(ModelRegistry.orphanedFiles(in: base, assets: [Self.speechAsset(base: base)]).isEmpty,
                "a fresh download lists nothing as old files")
    }

    @Test("An install made by the previous FluidAudio is not installed until encoder_v2 is fetched")
    func earlierInstallNeedsTheNewEncoder() throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        try Self.write(Self.earlierTree, in: base)
        #expect(!NemotronEngine.isDownloaded(chunkMs: 1120, base: base),
                "loading this tree would make FluidAudio fetch encoder_v2 without telling anyone")
        let status = ModelRegistry.status(of: Self.speechAsset(base: base))
        #expect(!status.isInstalled)
        #expect(status.isPartial, "the next action is one download of what is missing")
    }

    @Test("An unused encoder next to encoder_v2 is listed as old files, and only it can go")
    func obsoleteEncoderIsListedAsOldFiles() throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        try Self.write(Self.earlierTree + ["encoder_v2.mlmodelc/model.mil"], in: base)
        let assets = [Self.speechAsset(base: base)]
        #expect(NemotronEngine.isDownloaded(chunkMs: 1120, base: base))
        let orphans = ModelRegistry.orphanedFiles(in: base, assets: assets)
        let old = "nemotron-multilingual/multilingual/1120ms/encoder.mlmodelc"
        #expect(orphans.map(\.name) == [old])
        #expect(orphans.first?.bytes == 7)
        #expect(ModelRegistry.status(of: assets[0]).bytesOnDisk == 8 * 7,
                "the model's size counts its own files, not the old encoder beside them")

        // Nothing owned can be removed through the old-files path.
        for name in ["nemotron-multilingual", "nemotron-multilingual/multilingual",
                     "nemotron-multilingual/multilingual/1120ms",
                     "nemotron-multilingual/multilingual/1120ms/encoder_v2.mlmodelc",
                     "nemotron-multilingual/multilingual/1120ms/" + NemotronEngine.completionMarker,
                     "nemotron-multilingual/multilingual/1120ms/encoder.mlmodelc/../encoder_v2.mlmodelc",
                     "nemotron-multilingual//multilingual/1120ms/encoder.mlmodelc"] {
            #expect(!ModelRegistry.removeOrphan(named: name, in: base, assets: assets), "\(name)")
        }
        #expect(ModelRegistry.removeOrphan(named: old, in: base, assets: assets))
        #expect(ModelRegistry.orphanedFiles(in: base, assets: assets).isEmpty)
        #expect(NemotronEngine.isDownloaded(chunkMs: 1120, base: base))
    }

    @Test("Old files are never found through a symlinked directory")
    func orphanWalkDoesNotFollowSymlinks() throws {
        let base = try Self.scratch()
        let outside = base.deletingLastPathComponent().appendingPathComponent("outside")
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("multilingual/1120ms/encoder.mlmodelc"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("nemotron-multilingual"),
                                                   withDestinationURL: outside)
        let assets = [Self.speechAsset(base: base)]
        let orphans = ModelRegistry.orphanedFiles(in: base, assets: assets)
        #expect(orphans.map(\.name) == ["nemotron-multilingual"], "the link itself, not what it points at")
        #expect(!ModelRegistry.removeOrphan(named: "nemotron-multilingual/multilingual/1120ms/encoder.mlmodelc",
                                            in: base, assets: assets))
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("multilingual/1120ms/encoder.mlmodelc").path))
    }

    @Test("The download marks the model installed only when FluidAudio really delivered encoder_v2")
    func downloadVerifiesWhatItFetched() async throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        try Self.write(Self.earlierTree, in: base)

        // FluidAudio keeps the cached encoder and returns normally when the
        // encoder_v2 transfer fails. That must not become "installed".
        await #expect(throws: NemotronEngine.IncompleteDownload.self) {
            try await NemotronEngine.downloadWeights(chunkMs: 1120, base: base,
                                                     fetch: { _, _, _ in }, progress: { _ in })
        }
        #expect(!NemotronEngine.isDownloaded(chunkMs: 1120, base: base))
        let dir = NemotronEngine.variantDirectory(chunkMs: 1120, base: base)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("encoder.mlmodelc").path),
                "a failed upgrade keeps what was there")

        try await NemotronEngine.downloadWeights(chunkMs: 1120, base: base, fetch: { ms, root, progress in
            try Self.write(["encoder_v2.mlmodelc/model.mil"], in: root, chunkMs: ms)
            progress(1)
        }, progress: { _ in })
        #expect(NemotronEngine.isDownloaded(chunkMs: 1120, base: base))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("encoder.mlmodelc").path),
                "the encoder nothing loads any more is removed after a successful upgrade")
        #expect(ModelRegistry.orphanedFiles(in: base, assets: [Self.speechAsset(base: base)]).isEmpty)
    }

    @Test("Start uses an installed model without any download; an earlier install fetches exactly once")
    func installedModelNeverTouchesTheNetwork() async throws {
        let base = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: base.deletingLastPathComponent()) }
        let fetches = FetchCounter()
        let fetch: NemotronEngine.VariantFetch = { ms, root, _ in
            await fetches.bump()
            try Self.write(["encoder_v2.mlmodelc/model.mil"], in: root, chunkMs: ms)
        }

        try Self.write(Self.earlierTree, in: base)
        let first = try await NemotronEngine.ensureInstalled(chunkMs: 1120, base: base,
                                                             coordinator: DownloadCoordinator(),
                                                             fetch: fetch, progress: { _ in })
        #expect(await fetches.value == 1)
        #expect(first == NemotronEngine.variantDirectory(chunkMs: 1120, base: base))
        for _ in 0..<3 {
            _ = try await NemotronEngine.ensureInstalled(chunkMs: 1120, base: base,
                                                         coordinator: DownloadCoordinator(),
                                                         fetch: fetch, progress: { _ in })
        }
        #expect(await fetches.value == 1, "an installed model was fetched again")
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
        func asset(_ id: String, _ storage: AssetStorage, _ url: URL) -> ModelAsset {
            ModelAsset(id: id, family: .translation, title: id, detail: "", recommended: false, licence: nil,
                       advertisedBytes: nil, storage: storage, removal: .remove(url), use: .never, install: nil)
        }
        let madlad = root.appendingPathComponent("madlad")
        let nemotron = root.appendingPathComponent("nemotron-multilingual/multilingual/2240ms")
        let kept = root.appendingPathComponent("kept.bin")
        return (root, outside, [asset("m", .directory(madlad, markers: []), madlad),
                                asset("n", .directory(nemotron, markers: []), nemotron),
                                asset("k", .directory(kept, markers: []), kept)])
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
        #expect(owned.isSuperset(of: ["madlad", "nemotron-multilingual", "caption-speakers"]))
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
