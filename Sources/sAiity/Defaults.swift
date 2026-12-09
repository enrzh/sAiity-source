import Foundation

/// One way to persist a setting, instead of six.
///
/// The read-with-fallback / write-back pair was hand-rolled per setting across
/// six files, each with its own small differences — which is exactly how new
/// settings kept re-inventing the pattern and one of them ended up posting a
/// notification the others did not. `CaptionStyle.current` deliberately keeps a
/// custom accessor: it posts a change notification so the live bubble follows
/// the sliders.
@propertyWrapper
struct Defaults<Value>: Sendable where Value: Sendable {
    private let key: String
    private let fallback: Value
    private let read: @Sendable (UserDefaults, String) -> Value?
    private let write: @Sendable (UserDefaults, String, Value) -> Void

    var wrappedValue: Value {
        get { read(.standard, key) ?? fallback }
        set { write(.standard, key, newValue) }
    }

    /// Property-list types: Bool, Int, Double, String, [String]…
    init(wrappedValue: Value, _ key: String) {
        self.key = key
        self.fallback = wrappedValue
        self.read = { d, k in d.object(forKey: k) as? Value }
        self.write = { d, k, v in d.set(v, forKey: k) }
    }

    /// String-backed enums, stored by raw value with a fallback for anything
    /// unrecognised — which is also what makes removing an enum case safe: a
    /// stored value that no longer exists resolves to the fallback instead of
    /// crashing or resetting unrelated settings.
    init(wrappedValue: Value, rawKey key: String)
    where Value: RawRepresentable, Value.RawValue == String {
        self.key = key
        self.fallback = wrappedValue
        self.read = { d, k in d.string(forKey: k).flatMap(Value.init(rawValue:)) }
        self.write = { d, k, v in d.set(v.rawValue, forKey: k) }
    }

    /// A choice that may genuinely never have been made.
    ///
    /// The difference from `rawKey` is the whole point: with a non-optional
    /// fallback there is no way to say "nothing chosen", so a fresh install
    /// reported a model as selected that it had not downloaded. Writing nil
    /// removes the key, so "never chosen" and "chosen, then cleared" are the
    /// same state — which is what the UI needs in order to show neither.
    ///
    /// An unrecognised stored value also reads as nil rather than as a
    /// substitute, so a model that has been removed from the catalogue leaves
    /// the user with no selection instead of a silent replacement.
    init<Wrapped>(wrappedValue: Value = nil, optionalRawKey key: String)
    where Value == Wrapped?, Wrapped: RawRepresentable, Wrapped.RawValue == String {
        self.key = key
        self.fallback = wrappedValue
        self.read = { d, k in d.string(forKey: k).flatMap(Wrapped.init(rawValue:)).map { .some($0) } }
        self.write = { d, k, v in
            if let v { d.set(v.rawValue, forKey: k) } else { d.removeObject(forKey: k) }
        }
    }
}

/// Preferences of features this build no longer has: dictation, the Whisper,
/// Qwen and Granite recognizers, and the GGUF cleanup models. Nothing reads
/// them any more, but they stayed in existing users' preference files.
/// Removed once, at launch.
///
/// `dictationVocabulary` and `dictationCorrections` are deliberately absent:
/// the caption vocabulary is still stored under those names.
enum LegacyDefaults {
    static let versionKey = "legacyDefaultsCleanupVersion"
    static let version = 1
    static let removedKeys = [
        "cleanupModelFile", "customLLMModels", "dictationBubbleStyle", "dictationChord",
        "dictationCleanupEnabled", "dictationEnabled", "dictationNemotronChunkMs",
        "dictationRealtimeText", "dictationRecognizer", "dictationStreamingEngine",
        "dictationToastFrame", "dictationTranslateTo", "dictationTranslateToMigrated",
        "dictationTranslationEngine", "qwenModelFile", "recentDictationTranslateTargets",
        "translateDictation", "whisperDictationLocale", "whisperDictationModel",
        "whisperDictationSelected",
    ]

    static func removeIfNeeded(from defaults: UserDefaults = .standard) {
        guard defaults.integer(forKey: versionKey) < version else { return }
        for key in removedKeys { defaults.removeObject(forKey: key) }
        defaults.set(version, forKey: versionKey)
    }
}
