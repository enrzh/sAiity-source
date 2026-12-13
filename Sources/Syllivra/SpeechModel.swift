import FluidAudio
import Foundation

/// The one speech model: NVIDIA Nemotron multilingual streaming, the 1120 ms
/// chunk variant, run through FluidAudio. Its folder, its files, its size and
/// how it is installed and removed. `NemotronEngine` runs it.
///
/// There used to be a second, 2240 ms variant and a picker between them. The
/// 1120 ms variant showed first words about a second sooner at the same word
/// error rate and load, so it is the only one now. An install that only has
/// the 2240 ms folder counts as not installed; that folder is listed under
/// old model files on the Models page, which is how its space comes back.
enum SpeechModel {
    /// Baked into the encoder: a different chunk size is a different model.
    static let chunkMs = 1120

    /// FluidAudio's cache ROOT, not this model's directory — it appends the
    /// repo folder name itself.
    ///
    /// Keeping this distinct from `directory` matters more than it looks: one
    /// constant used to serve as both, so "delete Nemotron" resolved to the
    /// root and would have taken every other model with it, and "how big is
    /// Nemotron" summed them all.
    static var downloadBase: URL { ModelRegistry.root }

    /// The unit to measure and delete. FluidAudio's layout, so its download
    /// lands exactly here.
    static func directory(base: URL = downloadBase) -> URL {
        base.appendingPathComponent("nemotron-multilingual/multilingual/\(chunkMs)ms", isDirectory: true)
    }

    // MARK: - Files

    /// FluidAudio writes `metadata.json` while it is still assembling the
    /// variant. It is useful to the runtime, but it is not a completion marker:
    /// treating it as one made a half-fetched model look ready to Settings.
    static let completionMarker = "saiity-download-complete"

    /// The CoreML bundles FluidAudio 0.15.5's `loadModels(from:)` opens for
    /// this variant: the encoder (required by the library), the bare decoder
    /// and joint, and the fused decoder_joint it prefers for the inner loop.
    /// Its mel front-end is native Swift, so the CoreML preprocessor the
    /// variant also ships is never loaded.
    static let loadedBundles = ["encoder.mlmodelc", "decoder.mlmodelc",
                                "joint.mlmodelc", "decoder_joint.mlmodelc"]

    /// Every file the model needs on disk to load without the network:
    /// `metadata.json` and `tokenizer.json` plus, for each loaded bundle, its
    /// spec, program and weights. The weights are listed because the Hub
    /// transfer writes `model.mil` before `weights/weight.bin`, so a tree cut
    /// off mid-bundle has every `model.mil` and is still unusable.
    static let requiredRuntimeFiles: [String] = ["metadata.json", "tokenizer.json"]
        + loadedBundles.flatMap { bundle in
            ["coremldata.bin", "model.mil", "weights/weight.bin"].map { "\(bundle)/\($0)" }
        }

    /// Part of the published variant and fetched with it, but never loaded.
    /// Owned, so it is not reported as old files, and not required.
    static let downloadedUnusedFiles = ["preprocessor.mlmodelc"]

    /// FluidAudio streams each file into `<file>.partial` (with its HTTP
    /// validator in `<file>.partial.etag`) and moves it into place when it is
    /// complete. These are what an interrupted transfer leaves behind, inside
    /// a complete model as much as inside a partial one.
    static let stagingSuffixes = [".partial", ".partial.etag"]

    /// Top-level entries of the model directory this app owns. Anything else
    /// in there is listed as old model files — notably `encoder_v2.mlmodelc`
    /// and its `encoder-v2` staging folder, which a build on FluidAudio 0.18.6
    /// fetched and this one never opens.
    static var ownedEntries: [String] {
        let files = ["metadata.json", "tokenizer.json"]
        return files + files.flatMap { name in stagingSuffixes.map { name + $0 } }
            + loadedBundles + downloadedUnusedFiles + [completionMarker]
    }

    /// Bytes of the published 1120 ms variant as the download writes it
    /// (Hugging Face listing, equal to a real install): encoder 565.6 MB,
    /// decoder_joint 48.8 MB, decoder 29.9 MB, joint 18.9 MB, preprocessor
    /// 0.6 MB, tokenizer and metadata 0.3 MB.
    static let downloadBytes: Int64 = 664_144_423

    static func completionMarkerURL(base: URL = downloadBase) -> URL {
        directory(base: base).appendingPathComponent(completionMarker)
    }

    static func hasCompletionMarker(base: URL = downloadBase) -> Bool {
        FileManager.default.fileExists(atPath: completionMarkerURL(base: base).path)
    }

    static func hasCompleteRuntimeFiles(base: URL = downloadBase) -> Bool {
        let dir = directory(base: base)
        return requiredRuntimeFiles.allSatisfy {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    /// Both, and only both. The marker alone is not enough: a build on
    /// FluidAudio 0.18.6 replaced `encoder.mlmodelc` with `encoder_v2` and
    /// deleted the original, leaving a marked tree this library cannot load.
    /// The files alone are not enough either: the marker is written only after
    /// a transfer has returned and been checked.
    static func isInstalled(base: URL = downloadBase) -> Bool {
        hasCompletionMarker(base: base) && hasCompleteRuntimeFiles(base: base)
    }

    static func markInstalled(base: URL = downloadBase) {
        let marker = completionMarkerURL(base: base)
        try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? Data().write(to: marker, options: .atomic)
    }

    // MARK: - Download

    /// Fetches the variant's files into `base`.
    typealias VariantFetch = @Sendable (_ base: URL,
                                        _ progress: @escaping @Sendable (Double) -> Void) async throws -> Void

    /// FluidAudio's per-file Hub download of the variant folder. Not
    /// `downloadVariant`: that one treats the folder as cached as soon as
    /// `metadata.json` exists and returns without fetching anything, so a
    /// transfer interrupted after metadata.json (or a tree whose encoder a
    /// 0.18.6 build deleted) could never be completed. This one skips each
    /// file that is already in place and fetches the rest, resuming a
    /// `.partial`. Only what this app owns is fetched: `encoder_v2` and
    /// uncompiled packages are skipped.
    static let fluidAudioFetch: VariantFetch = { base, progress in
        let repo = base.appendingPathComponent(Repo.nemotronMultilingual.folderName, isDirectory: true)
        try await ModelHub.download(
            .nemotronMultilingual, subdirectory: hubSubdirectory, to: repo,
            progressHandler: { p in progress(p.fractionCompleted) },
            shouldSkip: { skipsHubPath($0) })
    }

    /// The variant's folder inside the Hub repository (and inside
    /// `nemotron-multilingual` on disk).
    static var hubSubdirectory: String { "multilingual/\(chunkMs)ms" }

    /// True for a Hub path the download leaves alone: anything in the variant
    /// folder that is not one of this app's own entries.
    static func skipsHubPath(_ path: String) -> Bool {
        let prefix = hubSubdirectory + "/"
        guard path.hasPrefix(prefix) else { return false }
        let entry = path.dropFirst(prefix.count).split(separator: "/").first.map(String.init) ?? ""
        return !ownedEntries.contains(entry)
    }

    struct IncompleteDownload: LocalizedError {
        var errorDescription: String? {
            String(localized: "The speech model download did not finish. Check the connection and try again.")
        }
    }

    /// Fetch the weights WITHOUT loading them. This is the only path that
    /// touches the network for the speech model: Settings, setup and Start
    /// all come through here.
    ///
    /// The result is checked rather than trusted: the completion marker is
    /// written only for a tree that has every runtime file, and a fetch that
    /// returned without delivering them is an error, never a silent install.
    static func download(base: URL = downloadBase,
                         fetch: VariantFetch = fluidAudioFetch,
                         progress: @escaping ProgressSink) async throws {
        try await fetch(base) { fraction in
            progress(DownloadProgress(fraction: fraction, note: String(localized: "Downloading speech model…")))
        }
        guard hasCompleteRuntimeFiles(base: base) else { throw IncompleteDownload() }
        markInstalled(base: base)
    }

    /// The model directory, downloading first only when the files are not
    /// all there. Through the coordinator, so a Download pressed in Settings
    /// joins the fetch a session start is already doing rather than writing
    /// into the same tree behind it.
    ///
    /// An installed model is used straight from disk: no Hub listing or other
    /// network lookup runs on Start.
    static func ensureInstalled(base: URL = downloadBase,
                                coordinator: DownloadCoordinator = .shared,
                                fetch: @escaping VariantFetch = fluidAudioFetch,
                                progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        if !isInstalled(base: base) {
            try await coordinator.run(AssetID.speech) {
                try await download(base: base, fetch: fetch) { p in progress(p.fraction ?? 0) }
            }
        }
        return directory(base: base)
    }

    // MARK: - What the app shows and runs

    static var title: String { String(localized: "Speech model") }

    static var summary: String {
        String(localized: "Recognises many languages and works out which one is spoken. \(ModelRegistry.format(downloadBytes)), stays on this Mac.")
    }

    /// The Models row, the setup step and Start all describe the model with
    /// this. In use once it is on disk: it is the recogniser every caption
    /// session runs.
    static func asset(base: URL = downloadBase) -> ModelAsset {
        ModelAsset(
            id: AssetID.speech,
            family: .recognition,
            title: title,
            detail: summary,
            recommended: true,
            licence: "NVIDIA Open Model License · huggingface.co/FluidInference",
            advertisedBytes: downloadBytes,
            directory: directory(base: base),
            markers: requiredRuntimeFiles + [completionMarker],
            install: { sink in try await download(base: base, progress: sink) },
            ownedEntries: ownedEntries,
            stagingSuffixes: stagingSuffixes,
            isInUse: { isInstalled(base: base) })
    }

    /// The recogniser a caption session runs. Dropped audio is reported as
    /// the last error for the problem report.
    static var engine: RecognitionEngine {
        let chosen = Preferences.shared.recognitionEngine
        // Without Hex on this Mac, auto is the built-in model.
        return chosen == .auto && !HexLocalAPI.isInstalled() ? .builtIn : chosen
    }

    static var usesHex: Bool { engine != .builtIn }

    /// The built-in model's language prompt; nil is auto.
    static var pinnedLanguage: String? { BuiltInLanguages.prompt(for: Preferences.shared.spokenLanguage) }

    /// Distinct per engine and pinned language, so the warm backend is
    /// replaced when either changes.
    static var backendName: String {
        let language = pinnedLanguage.map { " [\($0)]" } ?? ""
        switch engine {
        case .auto: return String(localized: "Hex (local, when running) or NVIDIA Nemotron") + language
        case .builtIn: return String(localized: "NVIDIA Nemotron (streaming, on-device)") + language
        case .hex: return String(localized: "Hex (local)")
        }
    }

    /// The built-in model must be on disk before a session can start.
    static var needsBuiltInModel: Bool { engine == .builtIn }

    static func makeBackend() -> TranscriptionBackend {
        let language = pinnedLanguage
        let engine: any FluidStreamingEngine
        switch self.engine {
        case .auto: engine = PreferredEngine(primary: HexStreamEngine(), fallback: NemotronEngine(language: language))
        case .builtIn: engine = NemotronEngine(language: language)
        case .hex: engine = HexStreamEngine(requiresLivePartials: false)
        }
        return StreamingASRBackend(
            name: backendName,
            engine: engine,
            onMetrics: { metrics in
                Task { @MainActor in
                    if metrics.droppedAudioSeconds > 0 {
                        Diagnostics.recordFailure(
                            operation: "captions.audio",
                            reason: String(format: "dropped %.3fs of backlog audio",
                                           metrics.droppedAudioSeconds))
                    }
                }
            })
    }
}
