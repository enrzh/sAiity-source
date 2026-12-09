import Foundation
import Testing

@testable import Syllivra

/// Properties for `CaptionSpeakerTimeline` and `CaptionSpeakerAnnotation`
/// (B27, I24, I25). Frames are generated on a 0.1 s grid so coverage can be
/// stated in whole frames; invalid frames are mixed in.
@Suite struct CaptionSpeakerTimelinePropertyTests {
    private typealias Frame = CaptionSpeakerTimeline.Frame

    private static func invalidFrame(_ random: inout SeededRandom, through: Double) -> Frame {
        switch random.int(in: 0...7) {
        case 0: return Frame(start: .nan, end: 1, speakers: [0])
        case 1: return Frame(start: 0, end: .infinity, speakers: [0])
        case 2: return Frame(start: -1, end: 0.5, speakers: [0])
        case 3: return Frame(start: 2, end: 2, speakers: [0])               // zero length
        case 4: return Frame(start: 3, end: 2, speakers: [0])               // reversed
        case 5: return Frame(start: max(0, through - 0.5), end: through + 0.1, speakers: [1])   // starts before confirmedThrough
        case 6: return Frame(start: -.infinity, end: -.infinity, speakers: [])
        default: return Frame(start: .nan, end: .nan, speakers: [2])
        }
    }

    private static func validFrame(_ random: inout SeededRandom, after through: Double) -> Frame {
        let start = through + (random.bool(0.2) ? Double(random.int(in: 1...20)) / 10 : 0)   // sometimes a hole
        let length = Double(random.int(in: 1...5)) / 10
        let speakers = random.element(of: [[], [0], [1], [0, 1], [3], [0, 1, 2]])
        return Frame(start: start, end: start + length, speakers: speakers)
    }

    private static func snapshot(_ t: CaptionSpeakerTimeline) -> [[Double]] {
        t.frames.map { [$0.start, $0.end] + $0.speakers.map(Double.init) } + [[t.confirmedThrough]]
    }

    @Test("appending arbitrary frames keeps the timeline sorted, finite, gap-aware and bounded; confirmedThrough never decreases (B27, I24)")
    func appendInvariants() {
        Property.check("CaptionSpeakerTimeline append", maxSize: 80) { random, size in
            var timeline = CaptionSpeakerTimeline()
            var throughBefore = 0.0
            var acceptedAll: [Frame] = []
            for _ in 0..<(size * 2) {
                var batch: [Frame] = []
                var cursor = timeline.confirmedThrough
                for _ in 0..<random.int(in: 0...6) {
                    if random.bool(0.3) { batch.append(Self.invalidFrame(&random, through: cursor)) }
                    else { let f = Self.validFrame(&random, after: cursor); batch.append(f); cursor = f.end }
                }
                let before = timeline
                timeline.append(batch)
                try require(timeline.confirmedThrough >= throughBefore, "confirmedThrough decreased")
                throughBefore = timeline.confirmedThrough
                for (a, b) in zip(timeline.frames, timeline.frames.dropFirst()) {
                    try require(b.start >= a.end - 1e-6, "frames overlap: \(a) then \(b)")
                }
                for f in timeline.frames {
                    try require(f.start.isFinite && f.end.isFinite && f.start >= 0 && f.end > f.start, "bad stored frame \(f)")
                    try require(f.end >= timeline.confirmedThrough - CaptionSpeakerTimeline.retainedSeconds, "frame older than retention kept")
                }
                try require(timeline.frames.last.map { $0.end == timeline.confirmedThrough } ?? true, "last frame does not define confirmedThrough")
                if batch.allSatisfy({ !($0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.start >= before.confirmedThrough - 1e-6) }) {
                    try require(Self.snapshot(timeline) == Self.snapshot(before), "a batch of only invalid frames changed the timeline")
                }
                acceptedAll += batch
            }
        }
    }

    @Test("every frame inside the retention window survives; older ones are dropped (B27 retention)")
    func retention() {
        Property.check("CaptionSpeakerTimeline retention", maxSize: 30) { random, size in
            var timeline = CaptionSpeakerTimeline()
            var all: [Frame] = []
            var cursor = 0.0
            for _ in 0..<(size * 6) {
                let length = random.element(of: [0.1, 0.5, 5, 40, 130])
                let f = Frame(start: cursor, end: cursor + length, speakers: [0])
                all.append(f); cursor = f.end
                timeline.append([f])
                let expected = all.filter { $0.end >= cursor - CaptionSpeakerTimeline.retainedSeconds }
                try require(timeline.frames.map(\.end) == expected.map(\.end), "retained \(timeline.frames.count) frames, expected \(expected.count)")
            }
        }
    }

    @Test("an annotation exists only for a valid window fully covered by confirmed frames without a hole (B27)")
    func annotationNeedsCoverage() {
        var nonNil = 0
        Property.check("CaptionSpeakerTimeline coverage", maxSize: 60) { random, size in
            var timeline = CaptionSpeakerTimeline()
            var cursor = 0.0
            for _ in 0..<(size + 3) {
                let f = Self.validFrame(&random, after: cursor)
                timeline.append([f]); cursor = f.end
            }
            for _ in 0..<12 {
                let start = random.double(in: -1...(cursor + 1)), end = start + random.double(in: -0.5...6)
                let a = timeline.annotation(start: start, end: end)
                if a != nil { nonNil += 1 }
                // Independent coverage computation from the public frames.
                let frames = timeline.frames.filter { $0.end > start && $0.start < end }
                var through = start
                var hole = false
                var covered = 0.0
                for f in frames {
                    if max(f.start, start) > through + 1e-6 { hole = true }
                    through = max(through, min(f.end, end))
                    covered += max(0, min(f.end, end) - max(f.start, start))
                }
                if let a {
                    try require(start.isFinite && end.isFinite && start >= 0 && end > start, "annotation for an invalid window")
                    try require(end <= timeline.confirmedThrough + 0.05, "annotation beyond confirmed audio")
                    try require(!hole && through >= end - 1e-6, "annotation over a hole in coverage")
                    try require(covered >= (end - start) * 0.8 - 1e-9, "annotation with under 80% coverage")
                    try require(a.overlapping == (a.speaker == nil), "overlap flag and speaker disagree: \(a)")
                    if let speaker = a.speaker { try require(speaker.hasPrefix("voice-"), "speaker \(speaker)") }
                } else if !hole, start.isFinite, end.isFinite, start >= 0, end > start, end <= timeline.confirmedThrough - 0.2,
                          through >= end - 1e-6, covered >= (end - start) * 0.8 + 1e-6 {
                    // Covered window: nil is allowed only when there is no clear evidence, i.e. under 0.2 s of speech,
                    // no single voice with 0.2 s, and no sizeable overlap.
                    var perSpeaker: [Int: Double] = [:]
                    var speech = 0.0, overlap = 0.0
                    for f in frames where !f.speakers.isEmpty {
                        let d = max(0, min(f.end, end) - max(f.start, start))
                        speech += d
                        if f.speakers.count > 1 { overlap += d }
                        for sp in f.speakers { perSpeaker[sp, default: 0] += d }
                    }
                    let evidence = speech >= 0.2 + 1e-6
                        && (overlap >= max(0.2, speech * 0.15) + 1e-6 || perSpeaker.values.contains { $0 >= 0.2 + 1e-6 })
                    try require(!evidence, "window \(start)...\(end) with \(speech) s speech, per-speaker \(perSpeaker), overlap \(overlap) got no annotation")
                }
            }
        }
        if Property.replaySeed == nil { #expect(nonNil > 0, "generator never produced an annotation") }
    }

    @Test("windows with invalid bounds or beyond the confirmed audio never get an annotation (B27)")
    func invalidWindows() {
        var timeline = CaptionSpeakerTimeline()
        timeline.append((0..<20).map { Frame(start: Double($0) / 10, end: Double($0 + 1) / 10, speakers: [0]) })
        #expect(timeline.annotation(start: 0, end: 1)?.speaker == "voice-1")
        for (s, e) in [(Double.nan, 1.0), (0, .nan), (0, .infinity), (-.infinity, 1), (-0.5, 1), (1, 1), (1, 0.5), (0, 2.06), (5, 6)] {
            #expect(timeline.annotation(start: s, end: e) == nil, "window \(s)...\(e)")
        }
        // Nothing past confirmedThrough is labelled: the window must be covered to its end.
        #expect(timeline.annotation(start: 0, end: 2.04) == nil)
        #expect(timeline.annotation(start: 0, end: 2.000002) == nil)
        #expect(timeline.annotation(start: 0, end: 2)?.speaker == "voice-1")
        #expect(timeline.annotation(start: 1.8, end: 2)?.speaker == "voice-1")
    }

    @Test("a hole between frames blocks every annotation spanning it, wherever it falls (B27)")
    func holeBlocksLabel() {
        Property.check("CaptionSpeakerTimeline hole") { random, size in
            var timeline = CaptionSpeakerTimeline()
            let before = random.int(in: 3...20), after = random.int(in: 3...20)
            timeline.append((0..<before).map { Frame(start: Double($0) / 10, end: Double($0 + 1) / 10, speakers: [0]) })
            let hole = Double(random.int(in: 1...5)) / 10
            let resume = Double(before) / 10 + hole
            timeline.append((0..<after).map { Frame(start: resume + Double($0) / 10, end: resume + Double($0 + 1) / 10, speakers: [0]) })
            let spanStart = Double(random.int(in: 0...(before - 1))) / 10, spanEnd = resume + Double(random.int(in: 1...after)) / 10
            try require(timeline.annotation(start: spanStart, end: spanEnd) == nil, "labelled across a hole \(Double(before) / 10)..<\(resume)")
        }
    }

    @Test("a run of single-speaker frames yields that speaker for every sub-window of at least 0.3 s; silence yields none; overlap is flagged (B27)")
    func labelRules() {
        Property.check("CaptionSpeakerTimeline labels", maxSize: 20) { random, size in
            var timeline = CaptionSpeakerTimeline()
            // Runs of 1 s each: speaker A, silence, speaker B, overlap.
            let kinds: [[Int]] = [[0], [], [random.int(in: 1...8)], [0, 1]]
            for (index, speakers) in kinds.enumerated() {
                timeline.append((0..<10).map { Frame(start: Double(index * 10 + $0) / 10, end: Double(index * 10 + $0 + 1) / 10, speakers: speakers) })
            }
            let offsetTenths = random.int(in: 0...6)
            let offset = Double(offsetTenths) / 10
            let len = Double(random.int(in: 3...(10 - offsetTenths))) / 10
            for (index, speakers) in kinds.enumerated() {
                let a = timeline.annotation(start: Double(index) + offset, end: Double(index) + offset + len)
                switch speakers.count {
                case 0: try require(a == nil, "silence got \(String(describing: a))")
                case 1: try require(a == CaptionSpeakerAnnotation(speaker: "voice-\(speakers[0] + 1)", overlapping: false), "run \(index): \(String(describing: a))")
                default: try require(a == CaptionSpeakerAnnotation(speaker: nil, overlapping: true), "overlap run got \(String(describing: a))")
                }
            }
        }
    }

    @Test("exactly 0.2 s of single-speaker audio is labelled regardless of where it falls on the grid")
    func exactTwoTenthsWindow() {
        var timeline = CaptionSpeakerTimeline()
        timeline.append((0..<60).map { Frame(start: Double($0) / 10, end: Double($0 + 1) / 10, speakers: [0]) })
        let missed = (0...30).map { Double($0) / 10 }.filter { timeline.annotation(start: $0, end: $0 + 0.2)?.speaker != "voice-1" }
        #expect(missed.isEmpty, "unlabelled window starts: \(missed)")
        // The same holds for 0.2 s of overlap, and for windows off the grid.
        var overlap = CaptionSpeakerTimeline()
        overlap.append((0..<60).map { Frame(start: Double($0) / 10, end: Double($0 + 1) / 10, speakers: [0, 1]) })
        let missedOverlap = (0...30).map { Double($0) / 10 }.filter { overlap.annotation(start: $0, end: $0 + 0.2)?.overlapping != true }
        #expect(missedOverlap.isEmpty, "unflagged overlap window starts: \(missedOverlap)")
        let offGrid = (0...300).map { Double($0) / 100 }.filter { timeline.annotation(start: $0, end: $0 + 0.2)?.speaker != "voice-1" }
        #expect(offGrid.isEmpty, "unlabelled off-grid window starts: \(offGrid)")
    }

    @Test("the tolerance does not move the threshold: under 0.2 s of speech or of one voice is never labelled")
    func belowThresholdStaysUnlabelled() {
        var timeline = CaptionSpeakerTimeline()
        timeline.append((0..<60).map { Frame(start: Double($0) / 10, end: Double($0 + 1) / 10, speakers: [0]) })
        for length in [0.19, 0.1999, 0.19999] {
            let labelled = (0...300).map { Double($0) / 100 }.filter { timeline.annotation(start: $0, end: $0 + length) != nil }
            #expect(labelled.isEmpty, "\(length) s windows labelled at \(labelled)")
        }
        // 0.15 s of each of two voices: 0.3 s of speech, no single voice with 0.2 s.
        var split = CaptionSpeakerTimeline()
        split.append([Frame(start: 0, end: 0.15, speakers: [0]), Frame(start: 0.15, end: 0.3, speakers: [1])])
        #expect(split.annotation(start: 0, end: 0.3) == nil)
    }

    // MARK: label(speaker:overlapping:)

    @Test("label: overlap wins; only well-formed unique voice-1...10 lists label; formatting is stable (B27, I25)")
    func labelRulesProperty() {
        Property.check("CaptionSpeakerAnnotation label", maxSize: 20) { random, _ in
            let overlapping = random.bool(0.2)
            let pieces = ["voice-", "speaker-", "", "1", "2", "10", "11", "0", "-1", "x", ",", ", ", " ", "01"]
            let raw = random.bool(0.5)
                ? (0..<random.int(in: 0...4)).map { _ in random.element(of: pieces) }.joined()
                : "voice-" + (0..<random.int(in: 1...4)).map { _ in String(random.int(in: -1...12)) }.joined(separator: ",")
            let speaker: String? = random.bool(0.1) ? nil : raw
            let label = CaptionSpeakerAnnotation.label(speaker: speaker, overlapping: overlapping, localized: false)
            if overlapping { try require(label == "Overlapping voices", "overlap label \(String(describing: label))"); return }
            // Independent parse.
            var expected: String?
            if let s = speaker, s.hasPrefix("voice-") {
                let parts = s.dropFirst(6).split(separator: ",", omittingEmptySubsequences: false).map { Int($0) }
                if !parts.contains(where: { $0 == nil }), Set(parts.compactMap { $0 }).count == parts.count,
                   parts.allSatisfy({ (1...10).contains($0!) }) {
                    let numbers = parts.map { $0! }
                    expected = numbers.count == 1 ? "Speaker \(numbers[0])" : "Speakers " + numbers.sorted().map(String.init).joined(separator: ", ")
                }
            }
            try require(label == expected, "label(\(String(describing: speaker))) = \(String(describing: label)), expected \(String(describing: expected))")
        }
    }

    /// The diarizer's slot count comes from the downloaded model's metadata, so
    /// an index of 10 or more is not excluded by this code. Checked for every
    /// speaker index 0...12 as the sole voice in a confirmed window.
    @Test("annotation names only voices label can render: index 0...9 is annotated and labelled, 10 and above neither (I25)")
    func annotationLabelRange() {
        for index in 0...12 {
            var timeline = CaptionSpeakerTimeline()
            timeline.append([Frame(start: 0, end: 1, speakers: [index])])
            let annotation = timeline.annotation(start: 0, end: 1)
            let label = CaptionSpeakerAnnotation.label(speaker: annotation?.speaker, overlapping: false, localized: false)
            if index < 10 {
                #expect(annotation?.speaker == "voice-\(index + 1)")
                #expect(label == "Speaker \(index + 1)")
            } else {
                #expect(annotation == nil, "index \(index): \(String(describing: annotation))")
            }
        }
        // A labelled voice next to an unlabelled one: the row names the voice it can.
        var mixed = CaptionSpeakerTimeline()
        mixed.append([Frame(start: 0, end: 0.5, speakers: [0]), Frame(start: 0.5, end: 1, speakers: [10])])
        #expect(mixed.annotation(start: 0, end: 1) == CaptionSpeakerAnnotation(speaker: "voice-1", overlapping: false))
    }

    @Test("every non-overlapping annotation has a label, for speaker indices 0...12 (I25)")
    func everyAnnotationHasALabel() {
        Property.check("CaptionSpeakerAnnotation agrees with label", maxSize: 30) { random, size in
            var timeline = CaptionSpeakerTimeline()
            var cursor = 0.0
            for _ in 0..<(size + 3) {
                let length = Double(random.int(in: 1...5)) / 10
                let speakers = (0..<random.int(in: 0...3)).map { _ in random.int(in: 0...12) }
                timeline.append([Frame(start: cursor, end: cursor + length, speakers: Array(Set(speakers)).sorted())])
                cursor += length
            }
            for _ in 0..<12 {
                let start = random.double(in: 0...cursor), end = min(cursor, start + random.double(in: 0.1...3))
                guard let a = timeline.annotation(start: start, end: end) else { continue }
                let label = CaptionSpeakerAnnotation.label(speaker: a.speaker, overlapping: a.overlapping, localized: false)
                try require(label != nil, "annotation \(a) for \(start)...\(end) has no label")
            }
        }
    }
}
