import Foundation

/// Which recognition engine to run. Nemotron is the supported on-device path.
/// A stored value naming a removed engine has no case and reads as unset.
enum ASREngine: String, CaseIterable, Sendable {
    case nemotron

    /// The engines a user may pick.
    static let userSelectableCases: [ASREngine] = [.nemotron]

    static let primaryCases: [ASREngine] = [.nemotron]
    /// Empty. Kept as a named list so the shape survives the measurement that
    /// emptied it, and so a future engine has somewhere obvious to go.
    static let advancedCases: [ASREngine] = []

    var isAdvanced: Bool { !Self.primaryCases.contains(self) }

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

    /// The engine the pipeline runs. Only reached once `selected` is non-nil —
    /// `AppDelegate.start()` refuses to begin otherwise — so the fallback here
    /// keeps the backend types non-optional without ever deciding anything.
    static var effective: ASREngine { selected ?? recommended }

    var displayName: String {
        switch self {
        case .nemotron: return String(localized: "Nemotron")
        }
    }

    var summary: String {
        switch self {
        case .nemotron:
            return String(localized: "634 MB. Automatic recognition with continuous caption updates. The adapter can expose the first audio language tag; complete source-language coverage is not declared here.")
        }
    }

    /// The compact label used in the everyday settings surface. The full
    /// explanation stays available in help and on the Models page.
    var shortSummary: String {
        switch self {
        case .nemotron:
            return String(localized: "Multilingual · 634 MB · detects language automatically")
        }
    }

    /// True when this engine needs weights fetched before use.
    var needsDownload: Bool {
        switch self {
        case .nemotron:
            return !NemotronEngine.isDownloaded(chunkMs: NemotronEngine.selectedChunkMs)
        }
    }

    /// Declared source coverage, independent of installation and measured quality.
    /// The pinned Nemotron library does not expose a complete static code
    /// set here. Automatic recognition alone does not establish that set.
    var coverage: LanguageCoverage {
        switch self {
        case .nemotron: return .unknown
        }
    }

    /// Auto recognition does not require a source-language selection, even when
    /// complete coverage or an audio language tag is unavailable to the app.
    var automaticallyRecognizesLanguage: Bool { true }

    /// Whether this adapter can expose an audio language tag. Nemotron returns
    /// its first tag, which does not promise a language for every region.
    var identifiesLanguageFromAudio: Bool {
        switch self {
        case .nemotron: return true
        }
    }

    /// Whether source support is declared. False for unknown coverage means
    /// unconfirmed, not known unsupported; callers must check `coverage` before
    /// warning that an engine cannot recognize a language.
    func canHear(_ bcp47: String) -> Bool {
        let base = bcp47.split(separator: "-").first.map(String.init) ?? bcp47
        switch coverage {
        case .unknown: return false
        case .only(let codes): return codes.contains(base)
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
                    title: fast ? String(localized: "Nemotron (multilingual, fast)")
                                 : String(localized: "Nemotron (multilingual)"),
                    // The balanced tier, not the fast one: its own detail text
                    // warns the fast tier costs roughly double the encoder work.
                    detail: fast
                        ? String(localized: "The same multilingual model decoding every \(ms) ms instead of \(NemotronEngine.chunkMs) — captions appear about twice as fast, for roughly double the encoder work per second of audio. Noticeable on battery. A separate download; both tiers can be installed.")
                        : summary,
                    // The balanced tier, not the fast one: its own detail text
                    // warns the fast tier costs roughly double the encoder work.
                    recommended: !fast,
                    licence: "NVIDIA Open Model License · huggingface.co/FluidInference",
                    advertisedBytes: 634 * 1_048_576,
                    // Each tier is measured and deleted as ITS OWN directory —
                    // removing one must not take the other tier with it.
                    storage: .directory(NemotronEngine.variantDirectory(chunkMs: ms),
                                        markers: ["metadata.json", NemotronEngine.completionMarker]),
                    removal: .remove(NemotronEngine.variantDirectory(chunkMs: ms)),
                    use: .whenNemotronTier(chunkMs: ms),
                    install: { sink in
                        try await NemotronEngine.downloadWeights(chunkMs: ms, progress: sink)
                    })
            }
        }
    }
}

/// Declared source languages, not installation or measured recognition quality.
enum LanguageCoverage: Sendable {
    /// No complete source code set is available from the pinned declarations.
    case unknown
    case only(Set<String>)
}
