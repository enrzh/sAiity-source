import Foundation
import Testing
@testable import Syllivra

@Suite("Speaker names and per-speaker translation")
struct SpeakerNamesTests {
    @Test func aNameUpdateNamesEveryLineOfThatSpeaker() {
        let lines = [
            #"{"i":0,"t0":0,"t1":1,"text":"Hallo","loc":"de","speaker":"voice-1"}"#,
            #"{"i":1,"t0":1,"t1":2,"text":"Hi","loc":"en","speaker":"voice-2"}"#,
            #"{"nameFor":1,"speakerName":"Anna"}"#,
            #"{"i":2,"t0":2,"t1":3,"text":"Gut","loc":"de"}"#,
            #"{"speakerFor":2,"speaker":"voice-1","overlappingSpeech":false}"#,
        ].joined(separator: "\n")
        let segments = TranscriptStore.segments(from: Data(lines.utf8))
        #expect(segments.map(\.speakerLabel) == ["Anna", String(localized: "Speaker 2"), "Anna"])
        #expect(Export.txt(segments).contains("[Anna] Hallo"))
        #expect(Export.txt(segments).contains("[Speaker 2] Hi"))
    }

    @Test func anEmptyNameGoesBackToTheNumber() {
        let lines = [
            #"{"i":0,"t0":0,"t1":1,"text":"Hallo","loc":"de","speaker":"voice-1"}"#,
            #"{"nameFor":1,"speakerName":"Anna"}"#,
            #"{"nameFor":1,"speakerName":"  "}"#,
        ].joined(separator: "\n")
        #expect(TranscriptStore.segments(from: Data(lines.utf8)).first?.speakerLabel == String(localized: "Speaker 1"))
    }

    @Test func namesAreOneTrimmedLine() {
        #expect(SpeakerID.cleanName("  Anna\nMüller ") == "Anna Müller")
        #expect(SpeakerID.cleanName(String(repeating: "x", count: 60))?.count == 40)
        #expect(SpeakerID.cleanName("") == nil)
        #expect(SpeakerID(number: 3)!.label(named: "Kenji") == "Kenji")
    }

    @MainActor @Test func recorderAppliesNamesToPastAndFutureLines() {
        let recorder = TranscriptRecorder()
        recorder.startSession()
        recorder.appendLine(Segment(i: 0, t0: 0, t1: 1, text: "はい", loc: "ja"))
        recorder.setSpeaker(.init(line: 0, speaker: SpeakerID(number: 1), overlapping: false))
        recorder.nameSpeaker(SpeakerID(number: 1)!, "Kenji")
        recorder.appendLine(Segment(i: 1, t0: 1, t1: 2, text: "そうですね", loc: "ja"))
        recorder.setSpeaker(.init(line: 1, speaker: SpeakerID(number: 1), overlapping: false))
        #expect(recorder.lines.map(\.speakerLabel) == ["Kenji", "Kenji"])
    }

    @Test func understoodLanguagesStayUntranslatedOnlyWhenSure() {
        let understood = ["en"]
        #expect(TranslationCoordinator.isUnderstood("en", text: "We should ship it on Friday then", sure: false, understood: understood))
        // Too short to tell on its own…
        #expect(!TranslationCoordinator.isUnderstood("en", text: "Okay", sure: false, understood: understood))
        // …unless its speaker's language says so.
        #expect(TranslationCoordinator.isUnderstood("en", text: "Okay", sure: true, understood: understood))
        #expect(!TranslationCoordinator.isUnderstood("ja", text: "そうですね、来週にしましょう", sure: true, understood: understood))
        #expect(!TranslationCoordinator.isUnderstood("auto", text: "Okay", sure: true, understood: understood))
    }

    @MainActor @Test func bubbleMenuOffersNamesForHeardSpeakers() {
        var input = StatusMenuModel.Input(
            session: .running, statusLine: "Listening", recordingMinutes: nil,
            bubbleHidden: false, translateTo: nil, targets: [],
            needsSetup: false, failureAction: nil, toggleShortcut: nil, bubbleShortcut: nil)
        #expect(!StatusMenuModel.bubbleEntries(input).contains { $0.title == String(localized: "Name speakers") })
        input.speakers = [(1, "Kenji"), (2, String(localized: "Speaker 2"))]
        guard case let .submenu(_, children)? = StatusMenuModel.bubbleEntries(input)
            .first(where: { $0.title == String(localized: "Name speakers") }) else {
            Issue.record("no Name speakers submenu"); return
        }
        #expect(children.map(\.title) == ["Kenji…", String(localized: "Speaker 2") + "…"])
    }
}
