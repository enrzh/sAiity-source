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

    /// Top-level entries of the model directory this app owns. Anything else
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

    /// Both, and only both. The marker alone is not enough: an install made by
    /// an earlier release carries it but lacks `encoder_v2.mlmodelc`, and
    /// loading that tree would make FluidAudio fetch the encoder silently.
    /// The files alone are not enough either: a transfer in progress can have
    /// every `model.mil` before its weights.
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

    /// The library's own variant download. On a tree an earlier release
    /// fetched, it downloads only the missing `encoder_v2.mlmodelc`.
    typealias VariantFetch = @Sendable (_ base: URL,
                                        _ progress: @escaping @Sendable (Double) -> Void) async throws -> Void

    static let fluidAudioFetch: VariantFetch = { base, progress in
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
    static func download(base: URL = downloadBase,
                         fetch: VariantFetch = fluidAudioFetch,
                         progress: @escaping ProgressSink) async throws {
        try await fetch(base) { fraction in
            progress(DownloadProgress(fraction: fraction, note: String(localized: "Downloading speech model…")))
        }
        guard hasCompleteRuntimeFiles(base: base) else { throw IncompleteDownload() }
        markInstalled(base: base)
        let dir = directory(base: base)
        for name in obsoleteFiles {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// The model directory, downloading first only when the files are not
    /// all there. Through the coordinator, so a Download pressed in Settings
    /// joins the fetch a session start is already doing rather than writing
    /// into the same tree behind it.
    ///
    /// An installed model is used straight from disk: asking FluidAudio for
    /// the directory again would run its download lookup, which reaches the
    /// network on its own whenever it decides a file is missing.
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
            isInUse: { isInstalled(base: base) })
    }

    /// The recogniser a caption session runs, reporting its measurements to
    /// Diagnostics.
    static func makeBackend() -> TranscriptionBackend {
        StreamingASRBackend(
            name: String(localized: "NVIDIA Nemotron (streaming, on-device)"),
            engine: NemotronEngine(),
            onMetrics: { metrics in
                Task { @MainActor in
                    Diagnostics.recordTiming(operation: "captions.asr.rtf",
                                             seconds: metrics.realTimeFactor, cold: false)
                    Diagnostics.recordTiming(operation: "captions.asr.backlog",
                                             seconds: metrics.peakBacklogSeconds, cold: false)
                    if metrics.droppedAudioSeconds > 0 {
                        Diagnostics.recordTiming(operation: "captions.asr.dropped",
                                                 seconds: metrics.droppedAudioSeconds, cold: false)
                        Diagnostics.recordFailure(
                            operation: "captions.audio",
                            reason: String(format: "dropped %.3fs of backlog audio",
                                           metrics.droppedAudioSeconds))
                    }
                }
            },
            onBackpressure: { backlogSeconds in
                Task { @MainActor in
                    Diagnostics.recordTiming(operation: "captions.asr.backpressure",
                                             seconds: backlogSeconds, cold: false)
                }
            })
    }
}
