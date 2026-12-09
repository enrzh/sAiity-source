import AVFoundation
import FluidAudio
import Foundation

/// NVIDIA Nemotron 3.5 streaming ASR, on-device via CoreML.
///
/// Why this one, out of everything evaluated:
///
///   - It is a **cache-aware FastConformer + RNN-T**, so it genuinely streams:
///     each audio chunk is encoded once with carried state.
///   - It ships as compiled `.mlmodelc`, so it runs on the Neural Engine.
///   - FluidAudio has **zero external dependencies**. The same Nemotron
///     checkpoint is reachable through MLX, but that drags in a 17-package tree.
///   - `languageCode: "auto"` gives a genuinely multilingual model plus
///     audio-level language identification — something Apple's Speech framework
///     exposes no public API for at all. The pinned library loads the language
///     prompts/tags from model metadata; it has no complete static source list.
///
/// The honest trade: this needs a 634 MB download where Apple's is a system
/// asset, and it is stronger on noisy or music-backed audio but not magic.
///
/// The buffering and teardown live in `StreamingASRBackend` — see that type
/// for why exactly one `process()` may be in flight.
final class NemotronEngine: FluidStreamingEngine, @unchecked Sendable {
    /// 2240 ms chunks — FluidAudio's default balance of latency against the
    /// encoder's efficiency, and the line between the standard and the fast
    /// tier. Fresh installs use `defaultChunkMs` instead.
    ///
    /// Each tier is a separate download of its own
    /// (`nemotron-multilingual/multilingual/<tier>ms`), not a runtime setting,
    /// so offering a choice here means offering another ~640 MB.
    static let chunkMs = 2240
    /// The tiers FluidAudio actually ships for this model. Anything else 404s.
    static let availableChunkMs = [1120, 2240]

    static let captionTierKey = "nemotronChunkMs"

    /// The tier for a fresh install. Measured on Apple silicon: first words
    /// after about 1.1 s instead of 2.4 s, same word error rate, real-time
    /// factor and memory as the 2240 ms tier.
    static let defaultChunkMs = 1120

    /// The tier the user selected. Persisted; invalid stored values fall back
    /// to the default rather than crashing a download against a bad URL.
    static var selectedChunkMs: Int {
        get { resolvedChunkMs(defaults: .standard, isInstalled: { isDownloaded(chunkMs: $0) }) }
        set { UserDefaults.standard.set(newValue, forKey: Self.captionTierKey) }
    }

    /// A stored choice wins. Without one, someone who has only the standard
    /// tier keeps it, so a new default never triggers a surprise download.
    static func resolvedChunkMs(defaults: UserDefaults, isInstalled: (Int) -> Bool) -> Int {
        if let stored = storedTier(forKey: captionTierKey, in: defaults) { return stored }
        if isInstalled(chunkMs), !isInstalled(defaultChunkMs) { return chunkMs }
        return defaultChunkMs
    }

    /// A missing preference means the user has not chosen a tier and the
    /// adaptive policy may select among tiers already on disk.
    static var hasExplicitChunkSelection: Bool {
        UserDefaults.standard.object(forKey: Self.captionTierKey) != nil
    }

    /// A stored tier, or nil when absent or nonsense.
    private static func storedTier(forKey key: String, in defaults: UserDefaults = .standard) -> Int? {
        let v = defaults.integer(forKey: key)
        return availableChunkMs.contains(v) ? v : nil
    }

    /// This instance's tier — fixed at init, because the tier IS the model: each
    /// one is its own ~640 MB directory with the chunk size baked into the
    /// encoder. Switching tiers means a different backend, not a setting.
    let tierChunkMs: Int

    init(chunkMs: Int = NemotronEngine.selectedChunkMs) {
        self.tierChunkMs = chunkMs
    }

    private let manager = StreamingNemotronMultilingualAsrManager()

    let sampleRate: Double = 16_000

    // MARK: - Where the weights live

    /// FluidAudio's cache ROOT, not this model's directory — it appends the repo
    /// folder name itself. Passing the shared root is correct, and is what keeps
    /// every FluidAudio engine in one place.
    ///
    /// Keeping this distinct from `assetDirectory` matters more than it looks:
    /// one constant used to serve as both, so "delete Nemotron" resolved to the
    /// root and would have taken every other model with it, and "how big is
    /// Nemotron" summed them all.
    static var downloadBase: URL { ModelRegistry.root }

    /// Everything this engine owns — the unit to measure and delete.
    static var assetDirectory: URL {
        downloadBase.appendingPathComponent("nemotron-multilingual", isDirectory: true)
    }

    static func variantDirectory(chunkMs: Int = chunkMs, base: URL = downloadBase) -> URL {
        base.appendingPathComponent("nemotron-multilingual/multilingual/\(chunkMs)ms", isDirectory: true)
    }

    /// FluidAudio writes `metadata.json` while it is still assembling the
    /// variant. It is useful to the runtime, but it is not a completion marker:
    /// treating it as one made a half-fetched Nemotron look ready to Settings.
    static let completionMarker = "saiity-download-complete"

    /// Exactly what FluidAudio 0.18.6's `loadModels(from:)` opens for this
    /// variant. Its mel front-end is native Swift, so no CoreML preprocessor
    /// is loaded, and `encoder_v2.mlmodelc` (the ANE-compilable rewrite of
    /// the encoder) is loaded whenever it is present, in place of
    /// `encoder.mlmodelc`. Every one of these must be on disk for the model to
    /// count as installed: without `encoder_v2` the library's own lookup would
    /// fetch it over the network on the next load.
    static let requiredRuntimeFiles = [
        "metadata.json",
        "tokenizer.json",
        "encoder_v2.mlmodelc/model.mil",
        "decoder.mlmodelc/model.mil",
        "joint.mlmodelc/model.mil",
        "decoder_joint.mlmodelc/model.mil",
    ]

    /// Fetched by FluidAudio's variant download as part of the tier folder but
    /// never loaded. Owned, so it is not reported as old files.
    static let downloadedUnusedFiles = ["preprocessor.mlmodelc"]

    /// Where FluidAudio stages `encoder_v2.mlmodelc` before moving it into
    /// place; an interrupted transfer resumes from here.
    static let encoderV2Staging = "encoder-v2"

    /// The encoder earlier releases downloaded and loaded. Once
    /// `encoder_v2.mlmodelc` is in place nothing opens it again.
    static let obsoleteFiles = ["encoder.mlmodelc"]

    /// Top-level entries of the variant directory this app owns. Anything else
    /// in there (an obsolete encoder) is listed as old model files.
    static var ownedEntries: [String] {
        Array(Set(requiredRuntimeFiles.map { String($0.split(separator: "/")[0]) }))
            .sorted() + downloadedUnusedFiles + [encoderV2Staging, completionMarker]
    }

    /// Bytes of the files a fresh download writes (measured on the published
    /// 1120 ms variant): encoder_v2 565.7 MB, decoder_joint 48.8 MB,
    /// decoder 29.9 MB, joint 18.9 MB, preprocessor 0.6 MB, tokenizer and
    /// metadata 0.3 MB.
    static let downloadBytes: Int64 = 664_152_739

    static func completionMarkerURL(chunkMs: Int = chunkMs, base: URL = downloadBase) -> URL {
        variantDirectory(chunkMs: chunkMs, base: base).appendingPathComponent(completionMarker)
    }

    static func hasCompletionMarker(chunkMs: Int = chunkMs, base: URL = downloadBase) -> Bool {
        FileManager.default.fileExists(atPath: completionMarkerURL(chunkMs: chunkMs, base: base).path)
    }

    static func hasCompleteRuntimeFiles(chunkMs: Int = chunkMs, base: URL = downloadBase) -> Bool {
        let directory = variantDirectory(chunkMs: chunkMs, base: base)
        return requiredRuntimeFiles.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    /// Both, and only both. The marker alone is not enough: an install made by
    /// an earlier release carries it but lacks `encoder_v2.mlmodelc`, and
    /// loading that tree would make FluidAudio fetch the encoder silently.
    /// The files alone are not enough either: a transfer in progress can have
    /// every `model.mil` before its weights.
    static func isDownloaded(chunkMs: Int = chunkMs, base: URL = downloadBase) -> Bool {
        hasCompletionMarker(chunkMs: chunkMs, base: base) && hasCompleteRuntimeFiles(chunkMs: chunkMs, base: base)
    }

    static func markDownloaded(chunkMs: Int = chunkMs, base: URL = downloadBase) {
        let marker = completionMarkerURL(chunkMs: chunkMs, base: base)
        try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? Data().write(to: marker, options: .atomic)
    }

    /// The library's own variant download. On a tree an earlier release
    /// fetched, it downloads only the missing `encoder_v2.mlmodelc`.
    typealias VariantFetch = @Sendable (_ chunkMs: Int, _ base: URL,
                                        _ progress: @escaping @Sendable (Double) -> Void) async throws -> Void

    static let fluidAudioFetch: VariantFetch = { chunkMs, base, progress in
        _ = try await StreamingNemotronMultilingualAsrManager.downloadVariant(
            languageCode: "auto", chunkMs: chunkMs, to: base,
            progressHandler: { p in progress(p.fractionCompleted) })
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
    /// FluidAudio keeps a cached `encoder.mlmodelc` and returns normally when
    /// it cannot fetch `encoder_v2.mlmodelc`, so the result is checked rather
    /// than trusted; the completion marker is written only for a tree that
    /// has every runtime file. The encoder earlier releases loaded is then
    /// deleted: nothing opens it once its replacement is in place.
    static func downloadWeights(chunkMs: Int = chunkMs, base: URL = downloadBase,
                                fetch: VariantFetch = fluidAudioFetch,
                                progress: @escaping ProgressSink) async throws {
        try await fetch(chunkMs, base) { fraction in
            progress(DownloadProgress(fraction: fraction, note: String(localized: "Downloading speech model…")))
        }
        guard hasCompleteRuntimeFiles(chunkMs: chunkMs, base: base) else { throw IncompleteDownload() }
        markDownloaded(chunkMs: chunkMs, base: base)
        let directory = variantDirectory(chunkMs: chunkMs, base: base)
        for name in obsoleteFiles {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// The variant directory, downloading first only when the files are not
    /// all there. Through the coordinator, so a Download pressed in Settings
    /// joins the fetch a session start is already doing rather than writing
    /// into the same tree behind it.
    ///
    /// An installed model is used straight from disk: asking FluidAudio for
    /// the directory again would run its download lookup, which reaches the
    /// network on its own whenever it decides a file is missing.
    static func ensureInstalled(chunkMs: Int, base: URL = downloadBase,
                                coordinator: DownloadCoordinator = .shared,
                                fetch: @escaping VariantFetch = fluidAudioFetch,
                                progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        if !isDownloaded(chunkMs: chunkMs, base: base) {
            try await coordinator.run(AssetID.nemotron(chunkMs: chunkMs)) {
                try await downloadWeights(chunkMs: chunkMs, base: base, fetch: fetch) { p in
                    progress(p.fraction ?? 0)
                }
            }
        }
        return variantDirectory(chunkMs: chunkMs, base: base)
    }

    // MARK: - FluidStreamingEngine

    func load(progress: @escaping @Sendable (String) -> Void) async throws {
        // "auto" is the multilingual variant: one model for every supported
        // language, with the language identified from audio. That removes the
        // per-locale model juggling — and the 5-slot allocation cap — that
        // Apple's engine forces on us.
        let dir = try await Self.ensureInstalled(chunkMs: tierChunkMs) { fraction in
            progress(String(localized: "Downloading speech model… \(Int(fraction * 100))%"))
        }

        progress(String(localized: "Preparing captions…"))
        try await LocalGeneration.loadModel { try await manager.loadModels(from: dir) }
        // nil = let the model identify the language itself, rather than forcing
        // one. Forcing is available via setLanguage if we ever want it.
        await manager.setLanguage(nil)
    }

    func setPartial(_ callback: @escaping @Sendable (String) -> Void) async {
        await manager.setPartialCallback(callback)
    }

    func reset() async {
        await manager.reset()
    }

    func process(_ samples: [Float]) async throws {
        _ = try await manager.process(samples: samples)
    }

    func finishSession() async -> String? {
        try? await manager.finish()
    }

    func teardown() async {
        await manager.cleanup()
    }

    /// The first language tag the model emitted from audio, if any. This is not
    /// a language declaration for every region or for the complete session.
    func detectedLanguage() async -> String? {
        await manager.detectedLanguage()
    }
}
