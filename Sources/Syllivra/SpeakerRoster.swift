import Foundation

/// What a caption session knows about its speakers, in one place: who has
/// been heard, the name the user gave each, the language each speaks, and the
/// language of each diarizer slot. The pipeline owns the only copy; the
/// bubble, the status menu and the line-language rule read it.
///
/// Slots are kept apart from speakers because a slot's language has to be
/// knowable before any line names its speaker again: the recogniser's
/// language prompt is set when a slot takes the turn, and only the slot is
/// known then. Slots map to speakers one to one for the whole session
/// (`CaptionSpeakerAttribution`), so both always agree.
struct SpeakerRoster: Equatable, Sendable {
    /// Longer lines than this tell their own language; shorter ones ("はい",
    /// "Okay") are too short to read, so they teach nothing.
    static let teachingLength = 24
    /// Consecutive long lines in another language before a known one is
    /// replaced. One line sets the first language; a single quoted sentence
    /// or code-switch in the middle of a conversation must not flip it.
    static let linesToChange = 2

    private var heard: Set<SpeakerID> = []
    private var names: [Int: String] = [:]
    private var languages: [Int: String] = [:]
    private var slotLanguages: [Int: String] = [:]
    /// A language that disagrees with the known one, and how many long lines
    /// in a row said so.
    private var challengers: [Int: (code: String, lines: Int)] = [:]

    // MARK: Who was heard

    /// A decided line named `speaker`.
    mutating func hear(_ speaker: SpeakerID) { heard.insert(speaker) }

    /// Everyone a decided line has named, in order of first appearance
    /// (which is their number).
    var heardSpeakers: [SpeakerID] { heard.sorted() }

    // MARK: Languages

    /// A decided line of `speaker` (on diarizer `slot`, when known) in
    /// language `code`. Only a line long enough to tell its own language
    /// counts; "auto" and "und" never do.
    mutating func learnLanguage(_ code: String, text: String, speaker: SpeakerID, slot: Int?) {
        hear(speaker)
        let base = TranslationLanguage.baseCode(code)
        guard base != "auto", base != "und", !base.isEmpty,
              SentenceAssembler.spokenLength(text) >= Self.teachingLength else { return }
        let number = speaker.number
        if let known = languages[number], known != base {
            let count = (challengers[number]?.code == base ? challengers[number]!.lines : 0) + 1
            guard count >= Self.linesToChange else { challengers[number] = (base, count); return }
        }
        challengers[number] = nil
        languages[number] = base
        if let slot { slotLanguages[slot] = base }
    }

    /// The language `speaker` speaks, once a long line has shown it.
    func language(of speaker: SpeakerID) -> String? { languages[speaker.number] }

    /// The language of the person on diarizer `slot`.
    func language(forSlot slot: Int) -> String? { slotLanguages[slot] }

    /// True once two people are known to speak different languages: a turn
    /// between them may change the language.
    var isMultilingual: Bool { Set(languages.values).count >= 2 }

    /// True once at least two people were heard and each is known to speak
    /// the same one language.
    var sharesOneLanguage: Bool {
        guard heard.count >= 2 else { return false }
        let known = heard.map { languages[$0.number] }
        return known.allSatisfy { $0 != nil && $0 == known[0] }
    }

    /// How long a conversation may still turn out to be multilingual.
    static let undecidedSeconds = 90.0

    /// Whether a turn at `seconds` of the session may change the language:
    /// always between people known to speak different ones, never between
    /// people known to share one, and otherwise only early on. Someone whose
    /// language is never learned (short lines, or a voice the diarizer
    /// imagined) must not keep the question open for the whole session.
    func turnMayChangeLanguage(at seconds: Double) -> Bool {
        isMultilingual || (!sharesOneLanguage && seconds < Self.undecidedSeconds)
    }

    // MARK: Names

    /// Name `speaker`; nil or blank goes back to "Speaker N". Returns the
    /// name as stored (trimmed, one line, at most 40 characters).
    @discardableResult
    mutating func setName(_ name: String?, for speaker: SpeakerID) -> String? {
        let clean = SpeakerID.cleanName(name)
        names[speaker.number] = clean
        return clean
    }

    func name(of speaker: SpeakerID) -> String? { names[speaker.number] }

    /// All names given, by speaker number.
    var givenNames: [Int: String] { names }

    /// The name, or "Speaker N".
    func label(of speaker: SpeakerID) -> String { speaker.label(named: names[speaker.number]) }

    // MARK: Session

    /// A new session: speakers are numbered afresh, so nothing carries over.
    mutating func reset() { self = SpeakerRoster() }

    static func == (a: Self, b: Self) -> Bool {
        a.heard == b.heard && a.names == b.names && a.languages == b.languages
            && a.slotLanguages == b.slotLanguages
    }
}
