import Foundation

/// Preferences of features this build no longer has: dictation, the Whisper,
/// Qwen and Granite recognizers, the GGUF cleanup models, and (version 2) the
/// recognition/translation engine choice, the speech-model latency tier and
/// the adaptive tier policy's measurements, and (version 3) the recent
/// translation targets nothing has written since, and (version 4) the
/// features removed when the app was reduced to subtitles: speaker
/// identification, the microphone mix, the caption vocabulary, the
/// diagnostics history, per-app capture, translation timing, the pause
/// settings and the Move to Applications offer. Nothing
/// reads them any more, but
/// they stayed in existing users' preference files. Removed once, at launch;
/// a raised `version` runs the removal again for installs that already ran an
/// earlier one.
enum LegacyDefaults {
    static let versionKey = "legacyDefaultsCleanupVersion"
    static let version = 4
    static let removedKeys = [
        "cleanupModelFile", "customLLMModels", "dictationBubbleStyle", "dictationChord",
        "dictationCleanupEnabled", "dictationEnabled", "dictationNemotronChunkMs",
        "dictationRealtimeText", "dictationRecognizer", "dictationStreamingEngine",
        "dictationToastFrame", "dictationTranslateTo", "dictationTranslateToMigrated",
        "dictationTranslationEngine", "qwenModelFile", "recentDictationTranslateTargets",
        "translateDictation", "whisperDictationLocale", "whisperDictationModel",
        "whisperDictationSelected",
        // Version 2: one speech model, one translation model.
        "asrEngine", "translationEngine", "nemotronChunkMs",
        "captionsASRRTF.1120", "captionsASRRTF.2240", "captionsASROverloaded",
        // Version 3: read to seed the target pickers, never written since.
        "recentTranslateTargets",
        // Version 4: features removed to keep the app to live subtitles.
        "captionIdentifySpeakers", "speakerLabelsEnabled",
        "includeMicrophone",
        "dictationVocabulary", "dictationCorrections",
        "saiityRecentRuntimeFailures", "saiityRecentRuntimeTimings",
        "captureAppBundleID", "translationTiming", "speechGapEnabled", "speechGapHoldMs",
        "suppressMoveToApplications", "permissionAsked.microphone",
    ]

    static func removeIfNeeded(from defaults: UserDefaults = .standard) {
        guard defaults.integer(forKey: versionKey) < version else { return }
        for key in removedKeys { defaults.removeObject(forKey: key) }
        defaults.set(version, forKey: versionKey)
    }
}
