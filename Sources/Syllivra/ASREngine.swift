import Foundation

/// Which recognition engine to run. Nemotron is the supported on-device path.
/// A stored value naming a removed engine has no case and reads as unset.
enum ASREngine: String, CaseIterable, Sendable {
    case nemotron

    /// The engines a user may pick.
    static let userSelectableCases: [ASREngine] = [.nemotron]

    static func visibleSelection(_ engine: ASREngine?) -> ASREngine? {
        guard let engine, userSelectableCases.contains(engine) else { return nil }
        return engine
    }

    /// What the user has chosen — or nothing, which is the honest state of a
    /// Mac where no recognition model has been downloaded yet. Legacy values
    /// are deliberately normalized away rather than silently selecting a model
    /// the user can no longer choose.
    static var selected: ASREngine? {
        get {
            visibleSelection(UserDefaults.standard.string(forKey: "asrEngine")
                .flatMap(ASREngine.init(rawValue:)))
        }
        set {
            if let value = visibleSelection(newValue) {
                UserDefaults.standard.set(value.rawValue, forKey: "asrEngine")
            } else {
                UserDefaults.standard.removeObject(forKey: "asrEngine")
            }
        }
    }

    /// The engine to suggest when nothing is chosen. A suggestion is not a
    /// selection: it is rendered as a badge and a Download button, never as a
    /// filled radio.
    static let recommended: ASREngine = .nemotron

    /// The engine the pipeline runs. There is only one, so an unset selection
    /// still runs it; Start downloads it when its files are missing.
    static var effective: ASREngine { selected ?? recommended }

    var displayName: String {
        switch self {
        case .nemotron: return String(localized: "Speech model")
        }
    }

    var summary: String {
        switch self {
        case .nemotron:
            return String(localized: "Recognises many languages and works out which one is spoken. \(ModelRegistry.format(NemotronEngine.downloadBytes)), stays on this Mac.")
        }
    }

    /// True when this engine needs weights fetched before use.
    var needsDownload: Bool {
        switch self {
        case .nemotron:
            return !NemotronEngine.isDownloaded(chunkMs: NemotronEngine.selectedChunkMs)
        }
    }

    /// The registry id of the files this engine would load right now. The
    /// selected Nemotron tier matters: each tier is its own model directory,
    /// so damage in one says nothing about the other.
    var activeAssetID: String {
        switch self {
        case .nemotron:
            return AssetID.nemotron(chunkMs: NemotronEngine.selectedChunkMs)
        }
    }

    func makeBackend(onPerformance: (@Sendable (Double, Double) -> Void)? = nil,
                     onMetrics: (@Sendable (StreamingASRMetrics) -> Void)? = nil) -> TranscriptionBackend {
        switch self {
        case .nemotron:
            return StreamingASRBackend(name: String(localized: "NVIDIA Nemotron (streaming, on-device)"),
                                       engine: NemotronEngine(),
                                       onPerformance: onPerformance,
                                       onMetrics: onMetrics)
        }
    }

    /// This engine's registry entries. Owning the descriptors here rather than
    /// in a central switch is what makes a new engine case produce working
    /// Models rows without touching the UI. Plural, because Nemotron's latency
    /// tiers are each their own ~640 MB download with the chunk size baked into
    /// the encoder — a tier is a model, not a setting.
    var assetDescriptors: [ModelAsset] {
        switch self {
        case .nemotron:
            return NemotronEngine.availableChunkMs.map { ms in
                let fast = ms < NemotronEngine.chunkMs
                return ModelAsset(
                    id: AssetID.nemotron(chunkMs: ms),
                    family: .recognition,
                    title: fast ? String(localized: "Speech model (faster)")
                                 : String(localized: "Speech model"),
                    detail: fast
                        ? String(localized: "Captions appear about a second sooner. A separate \(ModelRegistry.format(NemotronEngine.downloadBytes)) download.")
                        : summary,
                    // Measured: the fast tier halves the delay at the same
                    // accuracy and load, so it is what fresh installs get.
                    recommended: ms == NemotronEngine.defaultChunkMs,
                    licence: "NVIDIA Open Model License · huggingface.co/FluidInference",
                    advertisedBytes: NemotronEngine.downloadBytes,
                    // Each tier is measured and deleted as ITS OWN directory —
                    // removing one must not take the other tier with it.
                    storage: .directory(NemotronEngine.variantDirectory(chunkMs: ms),
                                        markers: NemotronEngine.requiredRuntimeFiles + [NemotronEngine.completionMarker]),
                    removal: .remove(NemotronEngine.variantDirectory(chunkMs: ms)),
                    use: .whenNemotronTier(chunkMs: ms),
                    install: { sink in
                        try await NemotronEngine.downloadWeights(chunkMs: ms, progress: sink)
                    },
                    ownedEntries: NemotronEngine.ownedEntries)
            }
        }
    }
}
