import Foundation
import Testing
@testable import Syllivra

@Suite("Speaker roster")
struct SpeakerRosterTests {
    static let english = "We should ship the release on Friday afternoon"
    static let japanese = "来週の水曜日に新しい版を出しましょう"
    static let one = SpeakerID(number: 1)!
    static let two = SpeakerID(number: 2)!

    @Test("a conversation is multilingual once two people are known to speak different languages")
    func multilingual() {
        var roster = SpeakerRoster()
        roster.hear(Self.one); roster.hear(Self.two)
        roster.learnLanguage("en", text: Self.english, speaker: Self.one, slot: 0)
        #expect(!roster.isMultilingual, "the second is unknown")
        roster.learnLanguage("en", text: Self.english, speaker: Self.two, slot: 1)
        #expect(!roster.isMultilingual)
        var mixed = roster
        mixed.learnLanguage("ja", text: Self.japanese, speaker: Self.two, slot: 1)
        #expect(!mixed.isMultilingual, "one line does not change a known language")
        mixed.learnLanguage("ja", text: Self.japanese, speaker: Self.two, slot: 1)
        #expect(mixed.isMultilingual)
        #expect(mixed.turnMayChangeLanguage(at: 3_600))
    }

    @Test("an undecided conversation may change language only early on; a shared language never")
    func undecidedTurns() {
        var roster = SpeakerRoster()
        roster.hear(Self.one); roster.hear(Self.two)
        roster.learnLanguage("en", text: Self.english, speaker: Self.one, slot: 0)
        #expect(roster.turnMayChangeLanguage(at: 10))
        #expect(!roster.turnMayChangeLanguage(at: SpeakerRoster.undecidedSeconds))
        roster.learnLanguage("en", text: Self.english, speaker: Self.two, slot: 1)
        #expect(roster.sharesOneLanguage)
        #expect(!roster.turnMayChangeLanguage(at: 10))
    }

    // MARK: Languages

    @Test("a long line sets the language; a short one, auto and und do not")
    func learning() {
        var roster = SpeakerRoster()
        roster.learnLanguage("en", text: "Okay", speaker: Self.one, slot: 0)
        roster.learnLanguage("auto", text: Self.english, speaker: Self.one, slot: 0)
        roster.learnLanguage("und", text: Self.english, speaker: Self.one, slot: 0)
        #expect(roster.language(of: Self.one) == nil)
        #expect(roster.language(forSlot: 0) == nil)
        roster.learnLanguage("en-US", text: Self.english, speaker: Self.one, slot: 0)
        #expect(roster.language(of: Self.one) == "en")
        #expect(roster.language(of: Self.two) == nil)
    }

    @Test("the length rule counts spoken length: 8 kana are long enough, 8 Latin letters are not")
    func lengthIsScriptAware() {
        var roster = SpeakerRoster()
        roster.learnLanguage("en", text: "Yes, sure", speaker: Self.one, slot: nil)
        roster.learnLanguage("ja", text: "そうですね、そうしましょう", speaker: Self.two, slot: nil)
        #expect(roster.language(of: Self.one) == nil)
        #expect(roster.language(of: Self.two) == "ja")
    }

    @Test("a known language is replaced only after two long lines in a row in another")
    func changingLanguage() {
        var roster = SpeakerRoster()
        roster.learnLanguage("en", text: Self.english, speaker: Self.one, slot: 3)
        roster.learnLanguage("ja", text: Self.japanese, speaker: Self.one, slot: 3)
        #expect(roster.language(of: Self.one) == "en")
        #expect(roster.language(forSlot: 3) == "en")
        roster.learnLanguage("ja", text: Self.japanese, speaker: Self.one, slot: 3)
        #expect(roster.language(of: Self.one) == "ja")
        #expect(roster.language(forSlot: 3) == "ja")
    }

    @Test("a line in the known language, or a short one, breaks the run of disagreeing lines")
    func aRunMustBeUnbroken() {
        var roster = SpeakerRoster()
        roster.learnLanguage("en", text: Self.english, speaker: Self.one, slot: 0)
        roster.learnLanguage("ja", text: Self.japanese, speaker: Self.one, slot: 0)
        roster.learnLanguage("en", text: Self.english, speaker: Self.one, slot: 0)
        roster.learnLanguage("ja", text: Self.japanese, speaker: Self.one, slot: 0)
        #expect(roster.language(of: Self.one) == "en")
        // A short line says nothing either way.
        roster.learnLanguage("ja", text: "はい", speaker: Self.one, slot: 0)
        #expect(roster.language(of: Self.one) == "en")
        // Two different new languages do not add up.
        roster.learnLanguage("fr", text: "Nous devrions publier la version vendredi", speaker: Self.one, slot: 0)
        roster.learnLanguage("ja", text: Self.japanese, speaker: Self.one, slot: 0)
        #expect(roster.language(of: Self.one) == "en")
    }

    @Test("speakers keep their own languages, and a slot knows its language before any new line")
    func slots() {
        var roster = SpeakerRoster()
        roster.learnLanguage("en", text: Self.english, speaker: Self.one, slot: 7)
        roster.learnLanguage("ja", text: Self.japanese, speaker: Self.two, slot: 2)
        #expect(roster.language(forSlot: 7) == "en")
        #expect(roster.language(forSlot: 2) == "ja")
        #expect(roster.language(forSlot: 5) == nil)
        #expect(roster.language(of: Self.two) == "ja")
    }

    // MARK: Names

    @Test("names are cleaned, labels fall back to the number, an empty name clears")
    func names() {
        var roster = SpeakerRoster()
        #expect(roster.label(of: Self.two) == Self.two.label)
        #expect(roster.setName("  Anna\nMüller ", for: Self.one) == "Anna Müller")
        #expect(roster.name(of: Self.one) == "Anna Müller")
        #expect(roster.label(of: Self.one) == "Anna Müller")
        #expect(roster.givenNames == [1: "Anna Müller"])
        roster.setName(String(repeating: "x", count: 60), for: Self.two)
        #expect(roster.name(of: Self.two)?.count == 40)
        roster.setName("   ", for: Self.one)
        #expect(roster.name(of: Self.one) == nil)
        #expect(roster.label(of: Self.one) == Self.one.label)
        #expect(roster.givenNames.keys.sorted() == [2])
    }

    @Test("heard speakers are listed in order, however they were heard")
    func heard() {
        var roster = SpeakerRoster()
        roster.hear(Self.two)
        roster.learnLanguage("en", text: "Okay", speaker: Self.one, slot: nil)
        roster.hear(Self.two)
        #expect(roster.heardSpeakers == [Self.one, Self.two])
    }

    @Test("reset forgets names, languages, slots and who was heard")
    func reset() {
        var roster = SpeakerRoster()
        roster.learnLanguage("en", text: Self.english, speaker: Self.one, slot: 0)
        roster.setName("Anna", for: Self.one)
        roster.reset()
        #expect(roster == SpeakerRoster())
        #expect(roster.heardSpeakers.isEmpty)
        #expect(roster.language(forSlot: 0) == nil)
        // The first long line after a reset sets a language at once.
        roster.learnLanguage("ja", text: Self.japanese, speaker: Self.one, slot: 0)
        #expect(roster.language(of: Self.one) == "ja")
    }

    // MARK: Decision

    @Test("a decision carries its slot but is equal to one without")
    func decisionSlot() {
        var a = CaptionSpeakerAttribution()
        a.lagSeconds = 0
        _ = a.engineStarted(at: 0)
        _ = a.append(CaptionSpeakerTests.frames([4], start: 0, count: 10))
        let decided = a.lineClosed(0, start: 0, end: 1)
        #expect(decided.first?.slot == 4)
        #expect(decided == [.init(line: 0, speaker: Self.one, overlapping: false)])
        #expect(CaptionSpeakerDecision.unknown(1).slot == nil)
    }

    // MARK: The language of a line

    /// Slot 0 speaks until 6 s, slot 1 from 6 s to 9 s (frames of 0.1 s).
    private static func conversation() -> (CaptionSpeakerAttribution, SpeakerRoster) {
        var attribution = CaptionSpeakerAttribution()
        _ = attribution.engineStarted(at: 0)
        _ = attribution.append(CaptionSpeakerTests.frames([0], start: 0, count: 60)
                               + CaptionSpeakerTests.frames([1], start: 60, count: 30))
        var roster = SpeakerRoster()
        roster.learnLanguage("en", text: english, speaker: one, slot: 0)
        roster.learnLanguage("ja", text: japanese, speaker: two, slot: 1)
        return (attribution, roster)
    }

    /// What the pipeline does for a short line: the voice of the line's own
    /// window, looked up in the roster.
    private static func language(_ a: CaptionSpeakerAttribution, _ r: SpeakerRoster,
                                 start: Double, end: Double) -> String? {
        a.voice(start: start, end: end).flatMap { r.language(forSlot: $0) }
    }

    @Test("a short reply right after a turn change takes the language of who said it, not of who holds the turn now")
    func windowNotNewestFrame() {
        let (attribution, roster) = Self.conversation()
        // The newest frames are slot 1's (Japanese), but these words were
        // spoken one second earlier, by slot 0.
        #expect(Self.language(attribution, roster, start: 5.2, end: 6.9) == "en")
        // And a line that really is slot 1's.
        #expect(Self.language(attribution, roster, start: 7.5, end: 9.0) == "ja")
    }

    @Test("a window whose frames are not in yet is unknown, not the newest voice")
    func notYetKnown() {
        let (attribution, roster) = Self.conversation()
        #expect(attribution.voice(start: 8.5, end: 12) == nil)
        #expect(Self.language(attribution, roster, start: 8.5, end: 12) == nil)
        // No engine, no voice.
        #expect(Self.language(CaptionSpeakerAttribution(), roster, start: 1, end: 3) == nil)
    }

    @Test("a voice whose language is not known yet gives no language")
    func unknownSlotLanguage() {
        var (attribution, _) = Self.conversation()
        _ = attribution.append(CaptionSpeakerTests.frames([2], start: 90, count: 30))
        #expect(attribution.voice(start: 10.5, end: 12) == 2)
        #expect(Self.language(attribution, SpeakerRoster(), start: 10.5, end: 12) == nil)
    }
}
