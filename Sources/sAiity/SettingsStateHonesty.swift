import Foundation

/// Stored settings that claim work the Mac cannot do.
///
/// Recognition stays unset until the recommended model is actually on disk.
/// Translation stays off while its target is Off. Callers in Setup and
/// Captions read the corrected values instead of each inventing a fallback.
struct SettingsStateHonesty: Equatable {
    var recognition: ASREngine?
    var showCaptionTranslation: Bool

    static func reconcile(recognition: ASREngine?,
                          recommendedRecognitionInstalled: Bool,
                          showCaptionTranslation: Bool,
                          captionTarget: String?) -> SettingsStateHonesty {
        SettingsStateHonesty(
            recognition: ASREngine.visibleSelection(recognition)
                ?? (recommendedRecognitionInstalled ? ASREngine.recommended : nil),
            showCaptionTranslation: showCaptionTranslation && !isOff(captionTarget))
    }

    /// "Not set" only while no recognizer is chosen. Auto describes the
    /// recognition mode, independently of declared coverage or exposed tags.
    static func languageLabel(for engine: ASREngine?) -> String {
        guard engine != nil else { return String(localized: "Not set") }
        // Every engine, and any legacy stored value, recognizes the language
        // automatically, so an old preference cannot leak retired engine copy
        // into the UI.
        return String(localized: "Auto")
    }

    private static func isOff(_ target: String?) -> Bool {
        target?.isEmpty != false
    }
}
