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
/// The honest trade: this needs a 634 MiB download where Apple's is a system
/// asset, and it is stronger on noisy or music-backed audio but not magic.
///
/// The buffering and teardown live in `StreamingASRBackend` — see that type
/// for why exactly one `process()` may be in flight. Its files, download and
/// removal are `SpeechModel`.
final class NemotronEngine: FluidStreamingEngine, @unchecked Sendable {
    private let manager = StreamingNemotronMultilingualAsrManager()

    let sampleRate: Double = 16_000
    let restartsMidSession = true
    /// The language prompt (`BuiltInLanguages.prompt`); nil lets the model
    /// identify the language itself.
    let language: String?

    init(language: String? = nil) { self.language = language }

    // MARK: - FluidStreamingEngine

    func load(progress: @escaping @Sendable (String) -> Void) async throws {
        // "auto" is the multilingual variant: one model for every supported
        // language, with the language identified from audio. That removes the
        // per-locale model juggling — and the 5-slot allocation cap — that
        // Apple's engine forces on us.
        let dir = try await SpeechModel.ensureInstalled { fraction in
            progress(String(localized: "Downloading speech model… \(Int(fraction * 100))%"))
        }

        progress(String(localized: "Preparing captions…"))
        try await LocalGeneration.loadModel { try await manager.loadModels(from: dir) }
        // nil = let the model identify the language itself. A pinned language
        // is strict: measured on FLEURS en+ja and en+zh dialogues, pinning
        // ja or zh dropped the English almost entirely (CER 0.33 → 0.86),
        // while single-language ja/zh/ko/ar/hi read the same either way.
        await manager.setLanguage(language)
    }

    func setPartial(_ callback: @escaping @Sendable (String) -> Void) async {
        await manager.setPartialCallback(callback)
    }

    /// Back to the configured language: a hint from the last session must not
    /// carry over to the next one, which may be another video.
    func reset() async {
        await manager.reset()
        await manager.setLanguage(language)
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
