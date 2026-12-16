import Foundation

/// The languages the built-in model (NVIDIA Nemotron 3.5 ASR streaming) is
/// trained for, and the language prompt each one gets when pinned.
///
/// Its metadata lists prompts for about a hundred locales, but the model is
/// published for these 27; only they are offered.
enum BuiltInLanguages {
    static let prompts: [String: String] = [
        "en": "en", "es": "es", "fr": "fr", "de": "de", "it": "it", "pt": "pt", "nl": "nl",
        "tr": "tr", "ru": "ru", "uk": "uk", "pl": "pl", "cs": "cs", "sk": "sk", "bg": "bg",
        "hr": "hr", "ro": "ro", "hu": "hu", "sv": "sv", "da": "da", "fi": "fi", "et": "et",
        "ar": "ar", "hi": "hi", "ja": "ja-JP", "ko": "ko", "zh": "zh-CN", "vi": "vi-VN",
    ]

    static var codes: [String] { prompts.keys.sorted() }

    static func covers(_ language: String) -> Bool {
        prompts[TranslationLanguage.baseCode(language)] != nil
    }

    /// The model's prompt code for `language`; nil for auto or an unknown one.
    static func prompt(for language: String?) -> String? {
        language.flatMap { prompts[TranslationLanguage.baseCode($0)] }
    }
}
