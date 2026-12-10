import AVFoundation
import Foundation
import Testing

@testable import Syllivra

@Suite struct CaptionSpeakerTests {
    typealias Frame = CaptionSpeakerTimeline.Frame

    static func frames(_ speakers: [Int], start: Int, count: Int) -> [Frame] {
        (start..<(start + count)).map { .init(start: Double($0) / 10, end: Double($0 + 1) / 10, speakers: speakers) }
    }

    static func speaker(_ number: Int) -> SpeakerID { SpeakerID(number: number)! }

    // MARK: SpeakerID

    @Test("speaker ids are 1-based, stored as voice-N, and anything else reads as nobody")
    func speakerIDStorage() {
        #expect(SpeakerID(number: 0) == nil)
        #expect(Self.speaker(3).storageValue == "voice-3")
        #expect(SpeakerID(storageValue: "voice-3") == Self.speaker(3))
        for legacy in ["speaker-0", "voice-0", "voice-1,2", "voice-", "voice-01", "voice-+1", "voice-x", ""] {
            #expect(SpeakerID(storageValue: legacy) == nil, "\(legacy)")
        }
        #expect(Self.speaker(2).exportLabel == "Speaker 2")
        #expect(Self.speaker(9).paletteIndex == 0 && Self.speaker(2).paletteIndex == 1)
    }

    // MARK: Timeline

    @Test("invalid and duplicate frames never enter the timeline")
    func invalidFrames() {
        var timeline = CaptionSpeakerTimeline()
        timeline.append([.init(start: 0, end: 0.3, speakers: [0])])
        timeline.append([.init(start: 0, end: 0.3, speakers: [1]),
                         .init(start: 0.45, end: 0.5, speakers: []),
                         .init(start: .nan, end: .infinity, speakers: [0])])
        #expect(timeline.frames.count == 2)
        #expect(timeline.confirmedThrough == 0.5)
    }

    @Test("evidence: one clear voice, overlap, silence, and a line two voices share")
    func evidence() {
        var timeline = CaptionSpeakerTimeline()
        timeline.append(Self.frames([0], start: 0, count: 10))
        timeline.append(Self.frames([], start: 10, count: 10))
        timeline.append(Self.frames([1], start: 20, count: 10))
        timeline.append(Self.frames([0, 1], start: 30, count: 10))
        timeline.append(Self.frames([0], start: 40, count: 9))
        timeline.append(Self.frames([1], start: 49, count: 1))
        #expect(timeline.evidence(start: 0, end: 1) == .voice(0))
        #expect(timeline.evidence(start: 1, end: 2) == .nobody)
        #expect(timeline.evidence(start: 2, end: 3) == .voice(1))
        #expect(timeline.evidence(start: 3, end: 4) == .overlap)
        // Half and half is not guessed.
        #expect(timeline.evidence(start: 2.5, end: 3) == .voice(1))
        #expect(timeline.evidence(start: 0.5, end: 2.5) == .nobody)
        // 90 % one voice names it.
        #expect(timeline.evidence(start: 4, end: 5) == .voice(0))
        #expect(timeline.evidence(start: .nan, end: 1) == nil)
        #expect(timeline.evidence(start: 1, end: 1) == nil)
    }

    @Test("an hour of frames keeps two minutes in memory")
    func boundedTimeline() {
        var timeline = CaptionSpeakerTimeline()
        for minute in 0..<60 { timeline.append(Self.frames([minute % 3], start: minute * 600, count: 600)) }
        #expect(timeline.frames.count <= 1_201)
        #expect(timeline.confirmedThrough == 3_600)
    }

    // MARK: Attribution

    @Test("speakers are numbered in order of first appearance, whatever the diarizer slot")
    func firstAppearanceNumbering() {
        var a = CaptionSpeakerAttribution()
        a.lagSeconds = 0
        _ = a.engineStarted(at: 0)
        _ = a.append(Self.frames([7], start: 0, count: 10) + Self.frames([2], start: 10, count: 10)
                     + Self.frames([7], start: 20, count: 10) + Self.frames([4], start: 30, count: 10))
        var decisions: [CaptionSpeakerDecision] = []
        for line in 0..<4 { decisions += a.lineClosed(line, start: Double(line), end: Double(line + 1)) }
        #expect(decisions.map(\.speaker) == [Self.speaker(1), Self.speaker(2), Self.speaker(1), Self.speaker(3)])
        #expect(a.speakerCount == 3)
    }

    @Test("a voice that only appears between lines, or only in overlap, does not use up a number")
    func blipsDoNotBurnNumbers() {
        var a = CaptionSpeakerAttribution()
        a.lagSeconds = 0
        _ = a.engineStarted(at: 0)
        _ = a.append(Self.frames([5], start: 0, count: 10) + Self.frames([3], start: 10, count: 3)
                     + Self.frames([5, 3], start: 13, count: 10) + Self.frames([1], start: 30, count: 10))
        let decisions = a.lineClosed(0, start: 0, end: 1) + a.lineClosed(1, start: 1.3, end: 2.3)
            + a.lineClosed(2, start: 3, end: 4)
        #expect(decisions == [.init(line: 0, speaker: Self.speaker(1), overlapping: false),
                              .init(line: 1, speaker: nil, overlapping: true),
                              .init(line: 2, speaker: Self.speaker(2), overlapping: false)])
    }

    @Test("a line waits for frames that cover it, then settles once and never again")
    func settlesOnce() {
        var a = CaptionSpeakerAttribution()
        a.lagSeconds = 0
        _ = a.engineStarted(at: 0)
        #expect(a.lineClosed(0, start: 0, end: 1).isEmpty)
        #expect(a.waitingLines == 1)
        #expect(a.append(Self.frames([0], start: 0, count: 5)).isEmpty)
        let settled = a.append(Self.frames([0], start: 5, count: 5))
        #expect(settled == [.init(line: 0, speaker: Self.speaker(1), overlapping: false)])
        // Later evidence for the same audio, and a repeated close, change nothing.
        #expect(a.append(Self.frames([1], start: 10, count: 20)).isEmpty)
        #expect(a.lineClosed(0, start: 0, end: 1).isEmpty)
        #expect(a.lineClosed(1, start: 1, end: 3) == [.init(line: 1, speaker: Self.speaker(2), overlapping: false)])
    }

    @Test("without a diarizer (loading, downloading, missing) every line settles at once, unlabelled")
    func noEngineNeverWaits() {
        var a = CaptionSpeakerAttribution()
        #expect(a.lineClosed(0, start: 0, end: 2) == [.unknown(0)])
        #expect(a.waitingLines == 0)
        // It starts listening at 10 s: earlier audio stays unlabelled, later lines get labels.
        #expect(a.engineStarted(at: 10).isEmpty)
        _ = a.append(Self.frames([3], start: 100, count: 40))
        #expect(a.lineClosed(1, start: 8, end: 10.4) == [.unknown(1)])
        let late = a.lineClosed(2, start: 11 + a.lagSeconds, end: 13 + a.lagSeconds)
        #expect(late == [.init(line: 2, speaker: Self.speaker(1), overlapping: false)])
    }

    @Test("after a failure labels stay off for the session, even if frames or a restart arrive")
    func failureTurnsLabelsOff() {
        var a = CaptionSpeakerAttribution()
        a.lagSeconds = 0
        _ = a.engineStarted(at: 0)
        _ = a.lineClosed(0, start: 0, end: 1)
        #expect(a.engineOff() == [.unknown(0)])
        #expect(a.engineStarted(at: 2).isEmpty)
        #expect(a.append(Self.frames([0], start: 0, count: 40)).isEmpty)
        #expect(a.lineClosed(1, start: 1, end: 2) == [.unknown(1)])
        #expect(a.speakerCount == 0)
    }

    @Test("a diarizer that falls behind never holds more than a bounded number of lines")
    func boundedWaiting() {
        var a = CaptionSpeakerAttribution()
        _ = a.engineStarted(at: 0)
        var settled: [CaptionSpeakerDecision] = []
        for line in 0..<200 { settled += a.lineClosed(line, start: Double(line), end: Double(line) + 1) }
        #expect(a.waitingLines == CaptionSpeakerAttribution.maximumWaitingLines)
        #expect(settled.map(\.line) == Array(0..<(200 - CaptionSpeakerAttribution.maximumWaitingLines)))
        #expect(settled.allSatisfy { $0.speaker == nil && !$0.overlapping })
    }

    @Test("at session end the final frames settle every waiting line")
    func finishSettlesEverything() {
        var a = CaptionSpeakerAttribution()
        a.lagSeconds = 0
        _ = a.engineStarted(at: 0)
        _ = a.append(Self.frames([0], start: 0, count: 15))
        #expect(a.lineClosed(0, start: 0, end: 2).isEmpty)
        #expect(a.lineClosed(1, start: 2, end: 4).isEmpty)
        let final = a.engineFinished()
        #expect(final == [.init(line: 0, speaker: Self.speaker(1), overlapping: false), .unknown(1)])
        #expect(a.lineClosed(2, start: 0, end: 1.5) == [.init(line: 2, speaker: Self.speaker(1), overlapping: false)])
        #expect(a.engineOff().isEmpty)
    }

    @Test("the recognition lag moves the window back onto the words")
    func recognitionLag() {
        var a = CaptionSpeakerAttribution()
        _ = a.engineStarted(at: 0)
        // A speaks 0–2 s, B from 2 s. A line stamped 0.6 s late is A's.
        _ = a.append(Self.frames([0], start: 0, count: 20) + Self.frames([1], start: 20, count: 20))
        let lag = CaptionSpeakerAttribution.recognitionLagSeconds
        #expect(a.lineClosed(0, start: lag, end: 2 + lag).first?.speaker == Self.speaker(1))
    }

    // MARK: Bubble history

    @Test("the bubble attaches a speaker once, leads only a change of speaker, and counts the session")
    func historyRules() {
        var history = CaptionHistory()
        for id in 1...5 { history.upsertOriginal("line \(id)", sentenceID: id) }
        history.setSpeaker(Self.speaker(1), overlapping: false, forSentenceID: 1)
        history.setSpeaker(Self.speaker(1), overlapping: false, forSentenceID: 2)
        history.setSpeaker(nil, overlapping: true, forSentenceID: 3)
        history.setSpeaker(Self.speaker(2), overlapping: false, forSentenceID: 4)
        history.setSpeaker(nil, overlapping: false, forSentenceID: 5)
        #expect(history.entries.map(\.startsTurn) == [true, false, false, true, false])
        #expect(history.entries.map(\.speaker) == [Self.speaker(1), Self.speaker(1), nil, Self.speaker(2), nil])
        #expect(history.entries[2].overlapping)
        #expect(history.speakerCount == 2)
        // Never recoloured: a second attempt, a revision of the text, or a translation keeps it.
        history.setSpeaker(Self.speaker(2), overlapping: false, forSentenceID: 1)
        history.setSpeaker(Self.speaker(1), overlapping: false, forSentenceID: 3)
        history.upsertOriginal("line 1 revised", sentenceID: 1)
        history.upsertTranslation("Zeile", forSentenceID: 1, stale: false)
        #expect(history.entries[0].speaker == Self.speaker(1) && history.entries[0].startsTurn)
        #expect(history.entries[2].speaker == nil && history.entries[2].overlapping)
        // Clearing the screen keeps the session's count; a new session resets it.
        history.clear()
        #expect(history.speakerCount == 2)
        history.resetSpeakers()
        #expect(history.speakerCount == 0)
        history.upsertOriginal("again", sentenceID: 9)
        history.setSpeaker(Self.speaker(2), overlapping: false, forSentenceID: 9)
        #expect(history.entries[0].startsTurn)
    }

    @Test("a bubble row leads a turn with its speaker, marks overlap, and keeps the text apart from the label")
    func bubbleRowLead() {
        func row(_ entry: CaptionHistoryEntry, labels: Bool = true) -> BubbleRowContent {
            BubbleRowContent(entry: entry, labelsShown: labels, showTranslation: true, reserveTranslation: false,
                             isVolatile: false, isLatest: true)
        }
        let lead = CaptionHistoryEntry(sentenceID: 1, original: "Hi", speaker: Self.speaker(2), startsTurn: true,
                                       speakerSettled: true)
        let same = CaptionHistoryEntry(sentenceID: 2, original: "Again", speaker: Self.speaker(2), speakerSettled: true)
        let overlap = CaptionHistoryEntry(sentenceID: 3, original: "Both", overlapping: true, speakerSettled: true)
        let unsettled = CaptionHistoryEntry(sentenceID: 4, original: "Wait")
        #expect(row(lead).lead == .speaker(Self.speaker(2)) && row(lead).original == "Hi")
        #expect(row(same).lead == nil)
        #expect(row(overlap).lead == .overlap)
        #expect(row(unsettled).lead == nil, "an unsettled row reads as continuing the turn")
        #expect(row(lead, labels: false).lead == nil, "one voice needs no names")
    }

    // MARK: Transcript and exports

    @MainActor
    @Test("the recorder settles a line's speaker once; unknown leaves it unlabelled")
    func recorderSetsOnce() {
        let recorder = TranscriptRecorder()
        recorder.startSession()
        recorder.appendLine(Segment(i: 0, t0: 0, t1: 1, text: "a", loc: "en"))
        recorder.appendLine(Segment(i: 1, t0: 1, t1: 2, text: "b", loc: "en"))
        #expect(recorder.setSpeaker(.init(line: 0, speaker: Self.speaker(1), overlapping: false)))
        #expect(!recorder.setSpeaker(.init(line: 0, speaker: Self.speaker(2), overlapping: false)))
        #expect(!recorder.setSpeaker(.unknown(1)))
        #expect(!recorder.setSpeaker(.init(line: 7, speaker: Self.speaker(1), overlapping: false)))
        #expect(recorder.lines.map(\.speaker) == [Self.speaker(1), nil])
    }

    @Test("txt and srt lead each labelled line with its speaker; unlabelled lines are unchanged")
    func exports() {
        let segments = [
            Segment(i: 0, t0: 0, t1: 2, text: "Hello", loc: "en", tr: "Hallo", trLoc: "de", speaker: Self.speaker(1)),
            Segment(i: 1, t0: 2, t1: 4, text: "Both", loc: "en", overlappingSpeech: true),
            Segment(i: 2, t0: 4, t1: 6, text: "Plain", loc: "en"),
        ]
        let txt = Export.txt(segments)
        #expect(txt == "[Speaker 1] Hello\nHallo\n[Overlapping voices] Both\nPlain")
        let srt = Export.srt(segments)
        #expect(srt.contains("[Speaker 1] Hello\nHallo"))
        #expect(srt.contains("[Overlapping voices] Both"))
        #expect(srt.contains("\nPlain\n"))
    }

    @Test("saved sessions round-trip speakers; earlier files without them, or with legacy values, still open")
    func storage() throws {
        let segment = Segment(i: 3, t0: 1, t1: 2, text: "x", loc: "en", speaker: Self.speaker(2), overlappingSpeech: false)
        let data = try JSONEncoder().encode(segment)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"speaker\":\"voice-2\"") && !json.contains("overlappingSpeech"))
        let back = try JSONDecoder().decode(Segment.self, from: data)
        #expect(back.speaker == Self.speaker(2) && back.overlappingSpeech == nil)

        let lines = [
            #"{"i":0,"t0":0,"t1":1,"text":"today","loc":"en"}"#,
            #"{"i":1,"t0":1,"t1":2,"text":"legacy","loc":"en","speaker":"speaker-0"}"#,
            #"{"i":2,"t0":2,"t1":3,"text":"pair","loc":"en","speaker":"voice-1,2"}"#,
            #"{"i":3,"t0":3,"t1":4,"text":"named","loc":"en","speaker":"voice-4","overlappingSpeech":false}"#,
            #"{"i":4,"t0":4,"t1":5,"text":"late","loc":"en"}"#,
            #"{"speakerFor":4,"speaker":"voice-2","overlappingSpeech":false}"#,
            #"{"speakerFor":0,"speaker":null,"overlappingSpeech":true}"#,
            #"{"translationFor":4,"tr":"spät","trLoc":"de"}"#,
            #"{"speakerFor":99,"speaker":"voice-1","overlappingSpeech":false}"#,
        ]
        let segments = TranscriptStore.segments(from: Data(lines.joined(separator: "\n").utf8))
        #expect(segments.map(\.text) == ["today", "legacy", "pair", "named", "late"])
        #expect(segments.map(\.speaker) == [nil, nil, nil, Self.speaker(4), Self.speaker(2)])
        #expect(segments.map { $0.overlappingSpeech == true } == [true, false, false, false, false])
        #expect(segments[4].tr == "spät")
    }

    // MARK: Worker

    final class Observation: @unchecked Sendable {
        let lock = NSLock()
        var batches: [[Float]] = []
        var frames: [Frame] = []
        var concurrent = 0
        var peak = 0
        var stops = 0
        var failures = 0
        var finishes = 0
        func engine(blocked: DispatchSemaphore? = nil, failing: Bool = false,
                    finish: [Frame] = []) -> CaptionSpeakerTracker.Engine {
            .init(process: { samples in
                self.lock.withLock { self.concurrent += 1; self.peak = max(self.peak, self.concurrent) }
                blocked?.wait()
                self.lock.withLock { self.batches.append(samples); self.concurrent -= 1 }
                if failing { throw CancellationError() }
                return []
            }, finish: { self.lock.withLock { self.finishes += 1 }; return finish },
            stop: { self.lock.withLock { self.stops += 1 } })
        }
        func tracker(_ engine: CaptionSpeakerTracker.Engine, offset: Double = 0) -> CaptionSpeakerTracker {
            CaptionSpeakerTracker(engine: engine, offset: offset,
                                  onFrames: { new in self.lock.withLock { self.frames += new } },
                                  onFailure: { _ in self.lock.withLock { self.failures += 1 } })
        }
    }

    @Test("the worker serialises engine calls and drains all accepted audio before it stops")
    func processingOwnership() async {
        let observation = Observation()
        let tracker = observation.tracker(observation.engine(finish: Self.frames([0], start: 0, count: 3)), offset: 12)
        let samples = (0..<8_000).map(Float.init)
        tracker.feed(samples)
        #expect(await tracker.stop())
        await tracker.stop()
        #expect(observation.lock.withLock { observation.batches.flatMap { $0 }.elementsEqual(samples) })
        #expect(observation.peak == 1)
        #expect(observation.stops == 1)
        #expect(observation.finishes == 1)
        // Its frames are on the session's clock.
        #expect(observation.frames.map { ($0.start * 10).rounded() } == [120, 121, 122])
    }

    @Test("an overloaded worker fails once, keeps at most five seconds of audio, and captions are not involved")
    func boundedBacklog() async throws {
        let observation = Observation()
        let blocked = DispatchSemaphore(value: 0)
        let tracker = observation.tracker(observation.engine(blocked: blocked))
        tracker.feed(Array(repeating: 0.2, count: CaptionSpeakerTracker.batchSamples))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while observation.lock.withLock({ observation.concurrent }) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        for _ in 0..<40 { tracker.feed(Array(repeating: 0.2, count: 3_200)) }
        #expect(tracker.pendingSamples <= CaptionSpeakerTracker.maximumPendingSamples)
        blocked.signal()
        #expect(!(await tracker.stop()))
        #expect(observation.failures == 1)
        #expect(observation.stops == 1)
        #expect(observation.finishes == 0)
    }

    @Test("an engine error turns the worker off once")
    func engineError() async {
        let observation = Observation()
        let tracker = observation.tracker(observation.engine(failing: true))
        tracker.feed(Array(repeating: 0, count: 6_400))
        #expect(!(await tracker.stop()))
        #expect(observation.failures == 1)
        #expect(observation.stops == 1)
    }

    @Test("the sink counts session audio, so a late diarizer starts at the right point of the clock")
    func sinkClock() async {
        let sink = CaptionSpeakerSink()
        sink.reset()
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
        buffer.frameLength = 1_600
        for _ in 0..<25 { sink.feed(buffer) }
        let observation = Observation()
        let tracker = sink.attach { observation.tracker(observation.engine(), offset: $0) }
        #expect(tracker.offset == 2.5)
        sink.feed(buffer)
        sink.feed(buffer)
        #expect(sink.seconds == 2.7)
        await tracker.stop()
        #expect(observation.batches.flatMap { $0 }.count == 3_200)
        sink.reset()
        #expect(sink.seconds == 0)
    }

    // MARK: Model and setting

    @Test("the speaker model is one registry asset under the models root and never downloads implicitly")
    func asset() throws {
        if !CaptionSpeakerTracker.isInstalled {
            #expect(throws: TranslationEngineError.self) { _ = try CaptionSpeakerTracker.installedEngine() }
        }
        #expect(CaptionSpeakerTracker.asset.id == "captions.speakers.lseend")
        #expect(CaptionSpeakerTracker.asset.directory.standardizedFileURL.path.hasPrefix(ModelRegistry.root.path + "/"))
        #expect(ModelRegistry.assets().filter { $0.id == CaptionSpeakerTracker.assetID }.count == 1)
        #expect(AssetID.speakers == CaptionSpeakerTracker.assetID)
    }

    @Test("speaker separation is on for a fresh install, survives the version-4 cleanup, and an explicit off sticks")
    func preference() throws {
        let suite = "syllivra.CaptionSpeakerTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.speakerSeparation)
        #expect(!LegacyDefaults.removedKeys.contains(Preferences.Key.speakerSeparation))

        // An install upgraded from before the removal: its old keys go once,
        // the new setting is untouched either way.
        for explicit in [nil, false, true] as [Bool?] {
            defaults.removePersistentDomain(forName: suite)
            defaults.set(3, forKey: LegacyDefaults.versionKey)
            defaults.set(true, forKey: "captionIdentifySpeakers")
            defaults.set(true, forKey: "speakerLabelsEnabled")
            if let explicit { defaults.set(explicit, forKey: Preferences.Key.speakerSeparation) }
            LegacyDefaults.removeIfNeeded(from: defaults)
            #expect(defaults.object(forKey: "captionIdentifySpeakers") == nil)
            #expect(defaults.object(forKey: "speakerLabelsEnabled") == nil)
            #expect(Preferences(defaults: defaults).speakerSeparation == (explicit ?? true))
        }
        preferences.speakerSeparation = false
        #expect(defaults.object(forKey: Preferences.Key.speakerSeparation) as? Bool == false)
        LegacyDefaults.removeIfNeeded(from: defaults)
        #expect(!Preferences(defaults: defaults).speakerSeparation)
    }
}
