import Foundation

/// Which recognizer captions use.
enum RecognitionEngine: String, CaseIterable, Sendable {
    /// Hex when it is running with a model that writes while you talk,
    /// otherwise the built-in model.
    case auto
    /// Syllivra's own model, always.
    case builtIn
    /// Hex with whatever model it has loaded, also one that writes only after
    /// a pause. No fallback: when Hex can't serve, captions say so.
    case hex
}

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

/// Hex's speech models as Hex 3.7 lists them (`src/transcription/
/// definitions.rs` in anomalyco/hex): what each is called, whether it writes
/// while you talk, and which languages it is offered for. Used to suggest a
/// model for the spoken language; Hex itself picks and loads it.
struct HexModel: Equatable, Sendable {
    let id: String
    let name: String
    /// Writes while you talk (`partials`). The rest send text per window,
    /// after a pause of up to 25 seconds of speech.
    let live: Bool
    /// Base codes; ["*"] is almost any language.
    let languages: [String]

    func covers(_ language: String) -> Bool {
        languages == ["*"] || languages.contains(TranslationLanguage.baseCode(language))
    }

    private static let parakeetV3 = ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu",
                                     "it", "lv", "lt", "mt", "pl", "pt", "ro", "ru", "sk", "sl", "es", "sv", "uk"]
    private static let qwen = ["zh", "en", "yue", "ar", "de", "fr", "es", "pt", "id", "it", "ko", "ru", "th",
                               "vi", "ja", "tr", "hi", "ms", "nl", "sv", "da", "fi", "pl", "cs", "fil", "fa",
                               "el", "ro", "hu", "mk"]
    private static let cohere = ["en", "fr", "de", "es", "it", "pt", "nl", "pl", "el", "ar", "ja", "zh", "vi", "ko"]

    /// Most suitable first within each kind: live ones, then the most
    /// accurate of those that write after a pause.
    static let catalog: [HexModel] = [
        // English-only and more accurate in English, so it comes first.
        HexModel(id: "parakeet_unified_en", name: "Parakeet Unified English", live: true, languages: ["en"]),
        HexModel(id: "nemotron_3_5_asr", name: "Nemotron 3.5 ASR", live: true, languages: BuiltInLanguages.codes),
        HexModel(id: "cohere_transcribe_2", name: "Cohere Transcribe 2", live: false, languages: cohere),
        HexModel(id: "cohere_transcribe_2_nano", name: "Cohere Transcribe 2 Nano", live: false, languages: cohere),
        HexModel(id: "parakeet_v3", name: "Parakeet v3", live: false, languages: parakeetV3),
        HexModel(id: "qwen3_asr_1_7b", name: "Qwen3-ASR 1.7B", live: false, languages: qwen),
        HexModel(id: "qwen3_asr06_b", name: "Qwen3-ASR 0.6B", live: false, languages: qwen),
        HexModel(id: "ivrit_whisper_large_v3_turbo", name: "ivrit.ai Whisper large-v3-turbo", live: false, languages: ["he"]),
        HexModel(id: "gigaam_v3", name: "GigaAM v3", live: false, languages: ["ru"]),
        HexModel(id: "kb_whisper_medium", name: "KB-Whisper Medium", live: false, languages: ["sv"]),
        HexModel(id: "nb_whisper_medium", name: "NB-Whisper Medium", live: false, languages: ["no", "nb"]),
        HexModel(id: "granite_speech_5", name: "Granite Speech 5.0", live: false,
                 languages: ["en", "fr", "de", "es", "pt", "it", "ja"]),
        HexModel(id: "whisper_large_v3_turbo", name: "Whisper large-v3-turbo", live: false, languages: ["*"]),
    ]

    /// A display name for the id a stream reports; the id itself when unknown.
    static func displayName(for id: String) -> String {
        catalog.first { $0.id == id }?.name
            ?? id.split(separator: "-").first.map { stem in
                catalog.first { stem.hasPrefix($0.id) }?.name ?? id
            } ?? id
    }

    /// At most one live model and one that writes after a pause, for
    /// `language`. Without a language: the live multilingual one.
    static func suggestions(for language: String?) -> [HexModel] {
        guard let language else { return catalog.filter { $0.id == "nemotron_3_5_asr" } }
        let live = catalog.first { $0.live && $0.covers(language) }
        let later = catalog.first { !$0.live && $0.covers(language) }
        return [live, later].compactMap { $0 }
    }
}
