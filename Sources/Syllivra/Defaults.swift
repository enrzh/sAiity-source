import Foundation

/// A string-backed enum setting stored by raw value.
///
/// Every other setting lives in `Preferences`; this remains only for
/// `TranslationTiming.current`, whose file is not routed through it yet.
///
/// An unrecognised stored value resolves to the fallback, which is also what
/// makes removing an enum case safe: a stored value that no longer exists
/// reads as the default instead of crashing or resetting unrelated settings.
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

    init(wrappedValue: Value, rawKey key: String)
    where Value: RawRepresentable, Value.RawValue == String {
        self.key = key
        self.fallback = wrappedValue
        self.read = { d, k in d.string(forKey: k).flatMap(Value.init(rawValue:)) }
        self.write = { d, k, v in d.set(v.rawValue, forKey: k) }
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
