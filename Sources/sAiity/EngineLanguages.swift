import Foundation

/// What an engine can translate into, and what string it wants to be told.
///
/// Deliberately static rather than a method on `Translating`: the picker has to
/// answer "can MADLAD do Swahili?" for an engine the user has not selected and
/// whose 1.86 GB of weights are not on disk. An instance method could not.
protocol TranslationLanguageProvider {
    /// Immutable capability metadata used by language pickers and warnings.
    static var canonicalCodes: Set<String> { get }

    /// Canonical BCP-47 codes this engine accepts.
    static func supportedCanonicalCodes() async -> Set<String>

    /// Canonical code → the exact string this engine's API wants. Nil when the
    /// engine cannot do it. Pure and synchronous, so it is trivially testable —
    /// which matters, because getting it wrong produces silence rather than an
    /// error.
    static func nativeCode(for canonical: String) -> String?
}

extension TranslationEngine {
    var languages: any TranslationLanguageProvider.Type {
        switch self {
        case .madlad: return MADLADLanguageProvider.self
        }
    }
}

// MARK: - MADLAD

enum MADLADLanguageProvider: TranslationLanguageProvider {
    static let canonicalCodes = MADLADLanguages.canonicalCodes

    static func supportedCanonicalCodes() async -> Set<String> { MADLADLanguages.canonicalCodes }

    /// Resolution ladder, most specific first. MADLAD demands an exact vocab
    /// token — `languageTokenId(for:)` throws `unsupportedLanguage` on anything
    /// else — so guessing is not an option, but neither is refusing every
    /// regional spelling macOS might hand us.
    static func nativeCode(for canonical: String) -> String? {
        if let alias = MADLADLanguages.aliases[canonical] { return alias }

        let underscored = canonical.replacingOccurrences(of: "-", with: "_")
        if MADLADLanguages.tokens.contains(underscored) { return underscored }

        // Drop the region but keep the script: de-DE → de, sr-Cyrl-RS → sr_Cyrl.
        var parts = underscored.split(separator: "_").map(String.init)
        while parts.count > 1 {
            parts.removeLast()
            let candidate = parts.joined(separator: "_")
            if let alias = MADLADLanguages.aliases[candidate.replacingOccurrences(of: "_", with: "-")] {
                return alias
            }
            if MADLADLanguages.tokens.contains(candidate) { return candidate }
        }
        return nil
    }
}
