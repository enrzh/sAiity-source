import Foundation
import Testing

@testable import Syllivra

/// One regression per catalogued defect in CaptionProcessing / sentence
/// assembly (invariants.md ids). Each asserts the corrected behaviour; the
/// defective output observed on the snapshot is quoted in the test name's
/// comment and pinned against the legacy copy in
/// CaptionReconcilerDifferentialPropertyTests.
@Suite("Caption text defect regressions")
struct CaptionDefectRegressionPropertyTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func replay(_ callbacks: [String],
                        step: TimeInterval = 1.12) -> (outputs: [CaptionTranscriptReconciler.Output], flush: String?) {
        var reconciler = CaptionTranscriptReconciler(now: t0)
        var outputs: [CaptionTranscriptReconciler.Output] = []
        for (index, text) in callbacks.enumerated() {
            outputs.append(reconciler.update(cumulativeText: text,
                                             now: t0.addingTimeInterval(Double(index + 1) * step)))
        }
        return (outputs, reconciler.flush(cumulativeText: callbacks.last).finalText)
    }

    // Snapshot: "we need to go od news.", "the year 2020 people came", "是不是", "Ich habe ein en Plan".
    @Test("I09 disjoint clauses are joined without losing text")
    func i09JoinIsLossless() {
        #expect(CaptionTextMerger.join(["we need to go", "good news."]) == "we need to go good news.")
        #expect(CaptionTextMerger.join(["the year 2020", "20 people came"]) == "the year 2020 20 people came")
        #expect(CaptionTextMerger.join(["是不是", "不是"]) == "是不是不是")
        #expect(CaptionTextMerger.join(["Ich habe ein", "einen Plan"]) == "Ich habe ein einen Plan")
    }

    @MainActor
    @Test("I09 sentence assembly keeps repeated words across clause boundaries")
    func i09JoinClauses() {
        #expect(SentenceAssembler.joinClauses(["we need to go", "good news."]) == "we need to go good news.")
        #expect(SentenceAssembler.joinClauses(["hello world", "world again"]) == "hello world world again")
    }

    // Snapshot: final "A one.", volatile "B two. C".
    @Test("I18 one callback finalizes through the last sentence terminator")
    func i18LastTerminator() {
        let run = replay(["A one. B two. C"])
        #expect(run.outputs == [.init(finalText: "A one. B two.", volatileText: "C")])
        let cjk = replay(["第一句。第二句！第三"])
        #expect(cjk.outputs == [.init(finalText: "第一句。第二句！", volatileText: "第三")])
    }

    // Snapshot: finals "Version 2." then "5 is out".
    @Test("I16 a dot after a digit at the end of a partial waits for the next token")
    func i16VersionNumber() {
        let run = replay(["Version 2.", "Version 2.5 is out"])
        #expect(run.outputs.map(\.finalText) == [nil, nil])
        #expect(run.outputs.last?.volatileText == "Version 2.5 is out")
        #expect(run.flush == "Version 2.5 is out")
        let time = replay(["It is 10.", "It is 10.30 now"])
        #expect(time.outputs.map(\.finalText) == [nil, nil])
        #expect(time.flush == "It is 10.30 now")
    }

    // Snapshot: finals "U." then "S.", "Dr.", "am 3.".
    @Test("I16 initials, abbreviations and German ordinals do not end a sentence")
    func i16Abbreviations() {
        #expect(replay(["U.", "U.S. army"]).outputs.map(\.finalText) == [nil, nil])
        #expect(replay(["Dr. Miller"]).outputs.map(\.finalText) == [nil])
        #expect(replay(["am 3. Mai"]).outputs.map(\.finalText) == [nil])
        #expect(replay(["Wir kommen am 3. M", "Wir kommen am 3. Mai wieder"]).outputs.map(\.finalText) == [nil, nil])
        #expect(replay(["Das ist z. B. gut"]).outputs.map(\.finalText) == [nil])
        #expect(replay(["Wir treffen uns am 3. Mai."]).outputs.map(\.finalText) == ["Wir treffen uns am 3. Mai."])
        #expect(replay(["Mr. Smith met Mme. Dupont and Sr. García. Then"]).outputs.map(\.finalText)
                == ["Mr. Smith met Mme. Dupont and Sr. García."])
        #expect(replay(["The U.S. army left. Then"]).outputs.map(\.finalText) == ["The U.S. army left."])
    }

    @Test("I16 ordinary sentence ends still finalize on the same callback")
    func i16NoLatencyRegression() {
        #expect(replay(["We ship today."]).outputs == [.init(finalText: "We ship today.", volatileText: nil)])
        #expect(replay(["Hello there. Next"]).outputs == [.init(finalText: "Hello there.", volatileText: "Next")])
        #expect(replay(["Is it ready?"]).outputs.map(\.finalText) == ["Is it ready?"])
        #expect(replay(["Er kam 1990. Dann ging er"]).outputs.map(\.finalText) == ["Er kam 1990."])
        #expect(replay(["I am 30. My brother"]).outputs.map(\.finalText) == ["I am 30."])
        #expect(replay(["Wir sind die 3. Dann gehen"]).outputs.map(\.finalText) == ["Wir sind die 3."])
        #expect(replay(["No. That is wrong"]).outputs.map(\.finalText) == ["No."])
        #expect(replay(["これはテストです。次"]).outputs.map(\.finalText) == ["これはテストです。"])
    }

    @Test("I16 a rolling cut never leaves a non-terminal dot at the end of a final")
    func i16RollingCutAvoidsAbbreviation() {
        let text = "we were waiting for the doctor and then Dr. Millerson"
        let config = CaptionTranscriptReconciler.Configuration()
        guard let cut = CaptionTranscriptReconciler.rollingCommitPoint(text, since: t0, now: t0,
                                                                       configuration: config, force: true) else {
            Issue.record("expected a rolling cut"); return
        }
        let head = String(text[..<cut]).trimmingCharacters(in: .whitespaces)
        #expect(!head.hasSuffix("."), "cut after \(head)")
    }

    // Snapshot: 120 × Lao / Khmer / Burmese / one Latin token stays volatile until flush.
    @Test("I19 a run over the volatile maximum is always cut on a grapheme boundary",
          arguments: ["ສ", "ក", "က", "a", "e\u{301}", "👩🏽‍💻"])
    func i19ForcedCut(_ unit: String) {
        let text = String(repeating: unit, count: 120)
        let run = replay([text])
        let output = run.outputs[0]
        #expect(output.finalText != nil)
        #expect((output.finalText ?? "") + (output.volatileText ?? "") == text)
        if let final = output.finalText { #expect(final.count + (output.volatileText ?? "").count == 120) }
    }

    @Test("B01 one spaceless table: the merger and the reconciler agree")
    func b01SpacelessTableUnified() {
        for unit in ["ສ", "ក", "က", "𠮷", "中", "か", "ก"] {
            #expect(CaptionTextMerger.concatenate(unit, unit) == unit + unit)
            let run = String(repeating: unit, count: 40)
            #expect(CaptionTranscriptReconciler.rollingCommitPoint(run, since: .distantPast) != nil, "\(unit)")
        }
    }

    // Snapshot: (5,5) after 30, NaN start, start -0.657.
    @Test("I12 caption timing is total and finite")
    func i12TimingTotal() {
        for (audioEnd, previousEnd) in [(5.0, 30.0), (5.0, .nan), (0.1, -5.0), (.infinity, .nan),
                                        (-3.0, -5.0), (.nan, .infinity), (-.infinity, 2.0)] {
            let range = CaptionTiming.range(for: "hello", audioEnd: audioEnd, previousEnd: previousEnd)
            #expect(range.start.isFinite && range.end.isFinite)
            #expect(0 <= range.start && range.start <= range.end, "\(audioEnd) \(previousEnd) -> \(range)")
        }
    }

    // I17 UNDECIDED in invariants.md: refuted on this Foundation (the match ends
    // after the combining mark), kept as a regression.
    @Test("I17 a combining mark after a sentence end keeps the stream alive")
    func i17CombiningMark() {
        let run = replay(["Hi. \u{301}abc", "Hi. \u{301}abc def"])
        #expect(run.outputs.last?.volatileText != nil)
        let all = run.outputs.compactMap(\.finalText).joined() + (run.flush ?? "")
        #expect(all.unicodeScalars.filter { $0 != " " }.map(\.value)
                == "Hi. \u{301}abc def".unicodeScalars.filter { $0 != " " }.map(\.value))
    }
}
