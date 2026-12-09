import Foundation

/// Stored settings that claim work the Mac cannot do.
///
/// Recognition stays unset until the recommended model is actually on disk.
/// Callers in Setup and Captions read the corrected value instead of each
/// inventing a fallback.
struct SettingsStateHonesty: Equatable {
    var recognition: ASREngine?

    static func reconcile(recognition: ASREngine?,
                          recommendedRecognitionInstalled: Bool) -> SettingsStateHonesty {
        SettingsStateHonesty(
            recognition: ASREngine.visibleSelection(recognition)
                ?? (recommendedRecognitionInstalled ? ASREngine.recommended : nil))
    }
}
