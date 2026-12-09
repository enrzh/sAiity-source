import AudioCommon
import Foundation
import SaiityMADLAD

/// MADLAD-400-3B-MT — a T5 encoder-decoder run on MLX via
/// `soniqo/speech-swift`, the only Swift package that compiles a dedicated
/// seq2seq translation model on this toolchain (verified: green build, 0 errors).
///
/// Apache-2.0 weights, so unlike NLLB it can ship. int4 is 1.86 GB; int8 is
/// 3.33 GB. Decoding is memory-bandwidth-bound at roughly 0.8–1.1 GB read per
/// token, so expect a couple of seconds per sentence on a laptop — good enough
/// for the translation line, not for captioning.
final class MADLADTranslator: Translating, @unchecked Sendable {
    let name = "MADLAD-400-3B (MLX)"

    private var translator: SaiityMADLAD.MADLADTranslator?

    static var modelsDirectory: URL {
        ModelRegistry.root.appendingPathComponent("madlad", isDirectory: true)
    }

    /// The five files `fromPretrained` fetches. Naming them explicitly matters:
    /// `downloadWeights` only skips its implicit `*.safetensors` glob when the
    /// list already contains one, and without that it also pulls int8 — 3.33 GB
    /// nobody asked for on top of the 1.86 GB we want.
    private static let weightFiles = [
        "int4/model.safetensors",
        "int4/config.json",
        "int4/tokenizer.json",
        "int4/tokenizer_config.json",
        "int4/special_tokens_map.json",
    ]

    /// Fetch without loading, for the Models page.
    static func downloadWeights(progress: @escaping ProgressSink) async throws {
        try await HuggingFaceDownloader.downloadWeights(
            modelId: SaiityMADLAD.MADLADTranslator.defaultModelId,
            to: modelsDirectory,
            additionalFiles: weightFiles,
            progressHandler: { f in
                progress(DownloadProgress(fraction: f, note: String(localized: "Downloading MADLAD…")))
            })
    }

    /// The weights sit in an `int4/` subdirectory of the cache, not at its root.
    private static var weightsDirectory: URL {
        modelsDirectory.appendingPathComponent("int4", isDirectory: true)
    }

    /// Checks for the weights file itself. "Directory is non-empty" was not
    /// enough — an interrupted download leaves the tokenizer JSONs behind, and
    /// that made this claim a model was ready that could not load.
    static func isDownloaded() -> Bool {
        FileManager.default.fileExists(
            atPath: weightsDirectory.appendingPathComponent("model.safetensors").path)
    }

    static var isAvailable: Bool { true }

    /// MLX aborts from native code when its default shader library is absent;
    /// that failure cannot be caught by Swift. A hand-built app bundle is the
    /// common way to lose this resource, so fail before touching MLX and leave
    /// the original caption visible instead of terminating the app.
    static var hasBundledMetalLibrary: Bool {
        #if SAIITY_TEST_HOOKS
        // A test process is not an app: `Bundle.main` is the SwiftPM test
        // helper inside the toolchain, so the default root is a directory that
        // has never contained a metallib and the preflight would refuse a run
        // that is in fact fine. Absent from the shipping binary entirely.
        if let root = metalLibraryRootOverride {
            return TranslationPreflight.hasBundledMetalLibrary(resourceRoot: root)
        }
        #endif
        return TranslationPreflight.hasBundledMetalLibrary()
    }

    #if SAIITY_TEST_HOOKS
    /// Where a real-model test says its metallib is, for the same reason.
    static var metalLibraryRootOverride: URL?
    #endif

    func prepare(from source: String, to target: String,
                 progress: @escaping @Sendable (String) -> Void) async throws {
        // MADLAD wants its own spelling of the language, not BCP-47 — the
        // tokenizer looks up a literal `<2xx>` token and throws on anything
        // else. Resolve before loading 1.86 GB for a target we cannot use.
        guard let native = MADLADLanguageProvider.nativeCode(for: target) else {
            throw TranslationEngineError.notAvailable(
                String(localized: "MADLAD cannot translate into \(AppLanguage(code: target).displayName)."))
        }
        guard Self.hasBundledMetalLibrary else {
            throw TranslationEngineError.runtimeUnavailable(
                String(localized: "Translation is unavailable because the MLX Metal library is missing from this app build."))
        }
        if translator != nil { return }

        // Two defects in speech-swift's loader shape this, both verified against
        // the library in isolation:
        //
        //  1. `progressHandler` is a plain non-@Sendable closure, so it inherits
        //     the caller's actor isolation — and the loader invokes it from a
        //     background thread. Under the Swift 6 runtime that is a hard
        //     isolation assertion: SIGTRAP inside dispatch_assert_queue, with no
        //     Swift error to catch. Passing nil is what makes the load survive.
        //  2. `offlineMode` looks for the weights at the cache ROOT while
        //     `fromPretrained` writes them to `int4/`, so it reports a cache miss
        //     on a complete download.
        //
        // Going through `fromLocal` once the weights are on disk sidesteps both,
        // and skips the network entirely on every later launch.
        // Bound MLX's buffer pool before the first allocation goes through it.
        // Left at its default the pool will grow to a large fraction of physical
        // RAM and never shrink, which is how this app came to hold ~2 GB it was
        // no longer using. Done here rather than at launch so a user who never
        // runs an MLX model never initialises Metal at all.
        MemoryPolicy.prepareForMLX()

        let madlad = SaiityMADLAD.MADLADTranslator.self
        if Self.isDownloaded() {
            progress(String(localized: "Loading MADLAD…"))
            translator = try await LocalGeneration.loadModel {
                try await madlad.fromLocal(directory: Self.weightsDirectory, bits: 4, progressHandler: nil)
            }
        } else {
            // First run only. The progress closure is safe here because this
            // method is nonisolated, so the closure carries no isolation for the
            // runtime to assert against.
            progress(String(localized: "Downloading MADLAD (1.86 GB)…"))
            // Fetch through the coordinator, then load locally — rather than
            // fromPretrained, which does both and so cannot be shared with a
            // Settings download of the same tree. downloadWeights is the same
            // call the registry's install uses, with the file list pinned so it
            // does not also pull the int8 copy nobody asked for.
            try await DownloadCoordinator.shared.run(AssetID.madlad) {
                try await Self.downloadWeights { p in
                    if let f = p.fraction {
                        progress(String(localized: "MADLAD: \(p.note) \(Int(f * 100))%"))
                    } else {
                        progress(String(localized: "Downloading MADLAD (1.86 GB)…"))
                    }
                }
            }
            progress(String(localized: "Loading MADLAD…"))
            translator = try await LocalGeneration.loadModel {
                try await madlad.fromLocal(directory: Self.weightsDirectory, bits: 4, progressHandler: nil)
            }
        }
        // The first translation pays a one-off ~2.9 s graph warm-up. Spend it
        // here rather than on the viewer's first subtitle.
        //
        // Deliberately `try`, not `try?`: this is also the check that the
        // shipped language table still matches the weights on disk, since it
        // resolves the token against the real vocabulary. Swallowing it meant
        // reporting "MADLAD ready." and then translating nothing, forever.
        progress(String(localized: "Warming up MADLAD…"))
        if let translator {
            let warming = ContinuousClock.now
            do {
                _ = try translator.translate("Guten Morgen.", to: native, deadline: LocalGeneration.deadline)
                await LocalGeneration.recordModelTiming("model.generation", since: warming, cold: false, calls: 1)
            } catch {
                await LocalGeneration.recordModelTiming("model.generation", since: warming, cold: false, calls: 1)
                throw error
            }
        }
        progress(String(localized: "MADLAD ready."))
    }

    /// MLX evaluation is not safe to enter concurrently, and `translate` is
    /// synchronous, so serialise it rather than relying on captions never
    /// overlapping.
    private let lock = NSLock()

    static func validatedTranslation(_ text: String, target: String, source: String? = nil,
                                     decode: (Float) throws -> String) throws -> String? {
        for temperature in [Float(0), Float(0.15)] {
            try LocalGeneration.checkDeadline()
            let raw = try decode(temperature)
            try LocalGeneration.checkDeadline()
            switch TranslationOutputValidator.sanitize(raw, input: text, target: target, source: source) {
            case .ok(let valid): return valid
            case .rejected(let why, let retryable):
                NSLog("sAiity madlad: rejected (%@), retry=%@", why, temperature == 0 && retryable ? "yes" : "no")
                if !retryable { return nil }
            }
        }
        return nil
    }

    func translate(_ text: String, from source: String, to target: String) async throws -> String? {
        guard let t = translator, let native = MADLADLanguageProvider.nativeCode(for: target) else {
            return nil
        }
        // MADLAD infers the source language itself; only the target is given,
        // and it must be the model's own spelling: "zh", never "zh-Hans".
        //
        // A throw propagates. This used to be `try?`, which turned a native
        // failure into "no output" and then into "the model declined this
        // line" — the user saw their untranslated caption with no explanation
        // and no log line, and the engine was never charged for the failure.
        // withLock releases the native inference lock on the throwing path too.
        let decoding = ContinuousClock.now
        var calls = 0
        do {
            let result = try lock.withLock {
                try Self.validatedTranslation(text, target: target, source: source) { temperature in
                    calls += 1
                    return try t.translate(text, to: native, sampling: .init(temperature: temperature), deadline: LocalGeneration.deadline)
                }
            }
            await LocalGeneration.recordModelTiming("model.generation", since: decoding, cold: false, calls: calls)
            return result
        } catch {
            await LocalGeneration.recordModelTiming("model.generation", since: decoding, cold: false, calls: calls)
            throw error
        }
    }

    /// MADLAD can decode a marked batch in one serialized graph invocation.
    /// The strict marker parser makes this an optimization only: any model
    /// response that edits the framing returns nil and the caller retries the
    /// same regions one by one.
    func translateRegions(_ regions: [TranslationRegion], to target: String) async throws -> [String]? {
        guard let t = translator,
              let native = MADLADLanguageProvider.nativeCode(for: target),
              let prompt = TranslationBatchMarkers.encode(regions) else { return nil }
        // A throw propagates for the same reason as in `translate`: a framing
        // miss is nil and stays nil, but a native failure must not look like
        // one. The caller falls back to the sequential path on nil, and that
        // fallback would just throw again.
        let decoding = ContinuousClock.now
        var calls = 0
        let raw: String
        do {
            raw = try lock.withLock {
                try Task.checkCancellation()
                calls = 1
                let value = try t.translate(prompt, to: native)
                try Task.checkCancellation()
                return value
            }
            await LocalGeneration.recordModelTiming("model.generation", since: decoding, cold: false, calls: calls)
        } catch {
            await LocalGeneration.recordModelTiming("model.generation", since: decoding, cold: false, calls: calls)
            throw error
        }
        // The shared procedure validates slices, retaining good ones while
        // retrying only rejected slices through the single-region path.
        return TranslationBatchMarkers.decode(raw, count: regions.count)
    }

    /// Dropping the reference is not enough to get the memory back.
    ///
    /// MLX pools freed buffers rather than returning them, so nilling the model
    /// moved ~1.9 GB of weights into MLX's cache, where it stayed for the life
    /// of the process — the app looked like it had released the translator while
    /// still holding every byte of it, and a subsequent load allocated on top.
    /// `releaseCaches()` is what actually hands the pages back.
    func stop() async {
        translator = nil
        MemoryPolicy.releaseCaches()
        NSLog("sAiity madlad: released — \(MemoryPolicy.describeFootprint())")
    }
}

enum TranslationEngineError: LocalizedError {
    case notAvailable(String)
    case runtimeUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .notAvailable(let why): return why
        case .runtimeUnavailable(let why): return why
        }
    }
}
