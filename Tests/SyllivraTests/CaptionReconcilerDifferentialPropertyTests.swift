import Foundation
import Testing

@testable import Syllivra

/// Differential and confirmation tests against an untouched copy of the
/// snapshot's merger, timing, endpoint policy and reconciler.
@Suite("Caption reconciler differential (legacy vs fixed)")
struct CaptionReconcilerDifferentialPropertyTests {
    private let t0 = Date(timeIntervalSince1970: 90_000)

    private typealias Old = LegacyCaptionTranscriptReconciler
    private typealias New = CaptionTranscriptReconciler

    private func legacyReplay(_ callbacks: [String]) -> [String] {
        var reconciler = Old(now: t0)
        var lines: [String] = []
        for (index, text) in callbacks.enumerated() {
            let output = reconciler.update(cumulativeText: text, now: t0.addingTimeInterval(Double(index + 1) * 1.12))
            lines.append("F=\(output.finalText ?? "-") V=\(output.volatileText ?? "-")")
        }
        lines.append("flush=\(reconciler.flush(cumulativeText: callbacks.last).finalText ?? "-")")
        return lines
    }

    // MARK: confirmations — the defect as observed on the snapshot code

    @Test("CONFIRMED I09 on the snapshot merger")
    func confirmedI09() {
        #expect(LegacyCaptionTextMerger.join(["we need to go", "good news."]) == "we need to go od news.")
        #expect(LegacyCaptionTextMerger.join(["the year 2020", "20 people came"]) == "the year 2020 people came")
        #expect(LegacyCaptionTextMerger.join(["是不是", "不是"]) == "是不是")
        #expect(LegacyCaptionTextMerger.join(["Ich habe ein", "einen Plan"]) == "Ich habe ein en Plan")
    }

    @Test("CONFIRMED I18 on the snapshot reconciler")
    func confirmedI18() {
        #expect(legacyReplay(["A one. B two. C"]) == ["F=A one. V=B two. C", "flush=B two. C"])
    }

    @Test("CONFIRMED I16 on the snapshot reconciler")
    func confirmedI16() {
        #expect(legacyReplay(["Version 2.", "Version 2.5 is out"]) == ["F=Version 2. V=-", "F=- V=5 is out", "flush=5 is out"])
        #expect(legacyReplay(["U.", "U.S. army"]) == ["F=U. V=-", "F=S. V=army", "flush=army"])
        #expect(legacyReplay(["Dr. Miller"]) == ["F=Dr. V=Miller", "flush=Miller"])
        #expect(legacyReplay(["am 3. Mai"]) == ["F=am 3. V=Mai", "flush=Mai"])
        #expect(legacyReplay(["It is 10.", "It is 10.30 now"]) == ["F=It is 10. V=-", "F=- V=30 now", "flush=30 now"])
    }

    @Test("CONFIRMED I19 on the snapshot reconciler", arguments: ["ສ", "ក", "က", "a"])
    func confirmedI19(_ unit: String) {
        let text = String(repeating: unit, count: 120)
        #expect(legacyReplay([text]) == ["F=- V=\(text)", "flush=\(text)"])
        #expect(Old.rollingCommitPoint(text, since: .distantPast, force: true) == nil)
    }

    @Test("CONFIRMED B01 the snapshot's two spaceless tables diverge (U+20BB7)")
    func confirmedB01() {
        #expect(LegacyCaptionTextMerger.concatenate("𠮷", "𠮷") == "𠮷𠮷")
        #expect(Old.rollingCommitPoint(String(repeating: "𠮷", count: 40), since: .distantPast, force: true) == nil)
    }

    @Test("CONFIRMED I12 on the snapshot timing")
    func confirmedI12() {
        #expect(LegacyCaptionTiming.range(for: "hello", audioEnd: 5, previousEnd: 30) == (5, 5))
        #expect(LegacyCaptionTiming.range(for: "hello", audioEnd: 5, previousEnd: .nan).start.isNaN)
        #expect(LegacyCaptionTiming.range(for: "hello", audioEnd: 0.1, previousEnd: -5).start < 0)
    }

    /// Non-Nemotron (a revision of committed text). Not fixed: the append-only
    /// engine cannot produce it, and both versions keep ignoring such text.
    @Test("CONFIRMED I15 a committed-prefix revision silences the stream until reset (both versions)")
    func confirmedI15() {
        let callbacks = ["Hello world. Foo", "Hello, world. Foo bar", "Hello, world. Foo bar baz. New"]
        #expect(legacyReplay(callbacks) == ["F=Hello world. V=Foo", "F=- V=-", "F=- V=-", "flush=Foo"])
        var reconciler = New(now: t0)
        let outputs = callbacks.map { reconciler.update(cumulativeText: $0, now: t0) }
        #expect(outputs.dropFirst().allSatisfy { $0 == .none })
        #expect(reconciler.flush(cumulativeText: callbacks.last).finalText == "Foo")
    }

    @Test("REFUTED I17 the snapshot's regex match ends on a grapheme boundary")
    func refutedI17() {
        #expect(legacyReplay(["Hi. \u{301}abc", "Hi. \u{301}abc def"]) == ["F=Hi. \u{301} V=abc", "F=- V=abc def", "flush=abc def"])
    }

    // MARK: differential properties

    /// Streams with none of the defect triggers: no digits, initials,
    /// abbreviations or single-letter words, no script whose spaceless
    /// classification changed, and callbacks that grow by at most 24
    /// Characters (so no run reaches the forced-cut path without a boundary).
    private static let triggerFree: [[String]] = [CaptionGen.english, CaptionGen.german, CaptionGen.french,
                                                  CaptionGen.spanish, CaptionGen.chinese, CaptionGen.kana,
                                                  CaptionGen.thai, CaptionGen.arabic, CaptionGen.hangul]

    private static func sentenceEnds(in pending: String) -> Int {
        var count = 0
        let characters = Array(pending)
        for (index, character) in characters.enumerated() {
            if "。！？…".contains(character) { count += 1 }
            else if ".!?".contains(character),
                    index + 1 == characters.count || characters[index + 1].isWhitespace { count += 1 }
        }
        return count
    }

    /// Relation 1: the two reconcilers emit identical outputs, callback for
    /// callback, until the first callback whose pending text holds two or more
    /// sentence ends (the I18 case); from then on the concatenation of all
    /// finals after `flush(full)` is still identical (whitespace aside).
    @Test("DIFF outputs identical up to the first multi-sentence callback; finals identical after flush")
    func differentialOutputs() {
        Property.check("DIFF outputs", maxSize: 60) { r, size in
            let full = CaptionGen.transcript(&r, size: size, vocabularies: Self.triggerFree, numeric: false)
            let steps = CaptionGen.stream(&r, of: full, start: t0)
            var old = Old(now: t0), new = New(now: t0)
            var oldFinals: [String] = [], newFinals: [String] = []
            var diverged = false
            for step in steps {
                let trimmed = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let pending = trimmed.hasPrefix(old.committedText)
                    ? String(trimmed.dropFirst(old.committedText.count)) : ""
                if Self.sentenceEnds(in: pending) >= 2 { diverged = true }
                let a = old.update(cumulativeText: step.text, now: step.now)
                let b = new.update(cumulativeText: step.text, now: step.now)
                if let text = a.finalText { oldFinals.append(text) }
                if let text = b.finalText { newFinals.append(text) }
                if !diverged {
                    try require(a.finalText == b.finalText && a.volatileText == b.volatileText,
                                "callback \(step.text.debugDescription): old \(a) new \(b)")
                    try require(old.committedText == new.committedText, "committed differs")
                }
            }
            if let text = old.flush(cumulativeText: full).finalText { oldFinals.append(text) }
            if let text = new.flush(cumulativeText: full).finalText { newFinals.append(text) }
            try require(CaptionGen.stripped(oldFinals.joined()) == CaptionGen.stripped(newFinals.joined()),
                        "finals differ: \(oldFinals) vs \(newFinals)")
            try require(old.committedText == new.committedText, "committed after flush differs")
        }
    }

    /// Relation 2, rolling commits disabled so only sentence ends commit: after
    /// every callback the old committed text is a prefix of the new one (whitespace aside), and
    /// every final the old code emitted before the flush lies inside exactly
    /// one new final (the new code only merges whole sentences).
    @Test("DIFF sentence-only commits: old committed ⊑ new committed; old finals covered")
    func differentialCoverage() {
        var config = New.Configuration()
        config.maximumVolatileAge = 1e12
        config.minimumRollingCharacters = .max / 2
        config.maximumVolatileCharacters = .max / 2
        var oldConfig = Old.Configuration()
        oldConfig.maximumVolatileAge = config.maximumVolatileAge
        oldConfig.minimumRollingCharacters = config.minimumRollingCharacters
        oldConfig.maximumVolatileCharacters = config.maximumVolatileCharacters
        Property.check("DIFF coverage", maxSize: 60) { r, size in
            let full = CaptionGen.transcript(&r, size: size, vocabularies: Self.triggerFree, numeric: false)
            let steps = CaptionGen.stream(&r, of: full, start: t0)
            var old = Old(configuration: oldConfig, now: t0), new = New(configuration: config, now: t0)
            var oldEnds: [Int] = [], newEnds: [Int] = []
            for step in steps {
                if old.update(cumulativeText: step.text, now: step.now).finalText != nil {
                    oldEnds.append(CaptionGen.stripped(old.committedText).count)
                }
                if new.update(cumulativeText: step.text, now: step.now).finalText != nil {
                    newEnds.append(CaptionGen.stripped(new.committedText).count)
                }
                try require(CaptionGen.stripped(new.committedText).starts(with: CaptionGen.stripped(old.committedText)),
                            "old committed \(old.committedText) not within new \(new.committedText)")
            }
            // Old final i spans (oldEnds[i-1], oldEnds[i]] in non-whitespace scalars;
            // no new boundary may fall strictly inside.
            var previous = 0
            for end in oldEnds {
                try require(!newEnds.contains { $0 > previous && $0 < end },
                            "new boundary inside old final (\(previous), \(end)) of \(full)")
                previous = end
            }
        }
    }

    /// Latency: whenever the uncommitted text of a callback ends in "!", "?",
    /// or "." after an ordinary word (letters only, two or more, not a listed
    /// abbreviation), that callback finalizes through it — as the snapshot did.
    /// Streams include the numeric/abbreviation triggers.
    @Test("LATENCY an ordinary sentence end finalizes on the callback that brings it")
    func differentialLatency() {
        let vocabularies = CaptionGen.latinVocabularies + CaptionGen.spacelessVocabularies
            + CaptionGen.newlySpacelessVocabularies
        Property.check("LATENCY ordinary end", maxSize: 60) { r, size in
            let full = CaptionGen.transcript(&r, size: size, vocabularies: vocabularies, numeric: true)
            let steps = CaptionGen.stream(&r, of: full, start: t0, staleProbability: 0.1)
            var new = New(now: t0), old = Old(now: t0)
            for step in steps {
                let trimmed = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let committed = new.committedText
                let oldCommitted = old.committedText
                let a = old.update(cumulativeText: step.text, now: step.now)
                guard trimmed.utf8.starts(with: committed.utf8), trimmed.utf8.count > committed.utf8.count else {
                    _ = new.update(cumulativeText: step.text, now: step.now)
                    continue
                }
                let pending = String(trimmed.utf8.dropFirst(committed.utf8.count))!
                let output = new.update(cumulativeText: step.text, now: step.now)
                guard let mark = pending.last, ".!?".contains(mark) else { continue }
                let word = String(pending.dropLast().split(whereSeparator: { $0.isWhitespace }).last ?? "")
                let ordinary = mark != "." || (word.count >= 2 && word.allSatisfy(\.isLetter)
                    && !New.nonTerminalAbbreviations.contains(word.lowercased()))
                guard ordinary else { continue }
                try require(output.finalText?.last == mark && output.volatileText == nil,
                            "\(pending.debugDescription) waited: \(output)")
                if oldCommitted == committed {
                    try require(a.finalText != nil, "the snapshot finalized \(pending.debugDescription) later")
                }
            }
        }
    }

    /// The snapshot already satisfied the end-to-end property on Character
    /// chunking; recorded here so a regression in the copy is visible.
    @Test("LEGACY end-to-end on Character and scalar chunking")
    func legacyEndToEnd() {
        Property.check("LEGACY e2e", maxSize: 60) { r, size in
            let vocabularies = CaptionGen.latinVocabularies + CaptionGen.spacelessVocabularies
                + CaptionGen.newlySpacelessVocabularies + [CaptionGen.numeric]
            let full = CaptionGen.transcript(&r, size: size, vocabularies: vocabularies, numeric: true)
            let steps = CaptionGen.stream(&r, of: full, start: t0, scalarBoundaries: r.bool(), staleProbability: 0.1)
            var old = Old(now: t0)
            var finals: [String] = []
            for step in steps { if let text = old.update(cumulativeText: step.text, now: step.now).finalText { finals.append(text) } }
            if let text = old.flush(cumulativeText: full).finalText { finals.append(text) }
            try require(CaptionGen.stripped(finals.joined()) == CaptionGen.stripped(full), "legacy lost text: \(finals) vs \(full)")
        }
    }
}

// MARK: - Untouched snapshot copy (CaptionProcessing.swift 8–79, 434–627), renamed.

fileprivate enum LegacyCaptionTextMerger {
    /// Adjacent, disjoint speech must keep intentional repetition.
    static func concatenate(_ left: String, _ right: String) -> String {
        let lhs = normalize(left)
        let rhs = normalize(right)
        guard let last = lhs.last else { return rhs }
        guard let first = rhs.first else { return lhs }
        return lhs + separator(after: last, before: first) + rhs
    }
    static func join(_ parts: [String]) -> String {
        var result = ""
        result.reserveCapacity(parts.reduce(0) { $0 + $1.utf8.count })
        for part in parts {
            result = join(result, part)
        }
        return result
    }

    static func join(_ left: String, _ right: String) -> String {
        let lhs = normalize(left)
        let rhs = normalize(right)
        guard !lhs.isEmpty else { return rhs }
        guard !rhs.isEmpty else { return lhs }

        // Substring comparison keeps the overlap scan on the native String
        // representation. The old Character-array version allocated two full
        // caption arrays and another pair for every candidate length, which is
        // wasteful in the hot partial-caption path.
        let maxOverlap = min(64, min(lhs.count, rhs.count))
        var overlap = 0
        if maxOverlap >= 2 {
            for length in stride(from: maxOverlap, through: 2, by: -1)
                where lhs.suffix(length) == rhs.prefix(length) {
                overlap = length
                break
            }
        }

        let suffix = rhs.dropFirst(overlap)
        guard !suffix.isEmpty else { return lhs }
        guard let last = lhs.last, let first = suffix.first else {
            return lhs + String(suffix)
        }
        return lhs + separator(after: last, before: first) + String(suffix)
    }

    private static func normalize(_ value: String) -> String {
        value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func separator(after left: Character, before right: Character) -> String {
        if left.isWhitespace || right.isWhitespace { return "" }
        if ".,!?;:%)]}，。！？、；：…".contains(right) { return "" }
        if "([{「『".contains(left) { return "" }
        // CJK/Thai text is written without spaces between words. A language
        // switch still needs a readable boundary: Chinese + Chinese stays
        // tight, while Chinese + Latin gets one space.
        if isSpaceless(left) && isSpaceless(right) { return "" }
        return " "
    }

    private static func isSpaceless(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0x20000...0x323AF, 0x0E00...0x0E7F, 0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }
}

fileprivate enum LegacyCaptionTiming {
    static func range(for text: String,
                      audioEnd: Double,
                      previousEnd: Double) -> (start: Double, end: Double) {
        let end = max(0, audioEnd.isFinite ? audioEnd : previousEnd)
        let spokenFor = min(Double(text.count) / 14.0 + 0.4, 12.0)
        let start = min(max(previousEnd, end - spokenFor), end)
        return (start, end)
    }
}

/// Pure endpoint evidence used by the cumulative recogniser reconciler.
fileprivate enum LegacyCaptionEndpointPolicy {
    enum Decision: Equatable {
        case wait
        case finalize
    }

    static func decide(text: String,
                       age: TimeInterval,
                       repeatedPartials: Int,
                       hasSentenceTerminator: Bool,
                       maximumAge: TimeInterval,
                       minimumCharacters: Int,
                       maximumCharacters: Int,
                       stableAge: TimeInterval = 0.8) -> Decision {
        let count = text.count
        guard count > 0 else { return .wait }
        if hasSentenceTerminator { return .finalize }
        guard count >= minimumCharacters else { return .wait }
        if count >= maximumCharacters || age >= maximumAge { return .finalize }
        if repeatedPartials >= 3, age >= stableAge { return .finalize }
        return .wait
    }
}

/// Reconciles a cumulative ASR callback into an immutable prefix plus a
/// revisable volatile tail. A shorter or incompatible callback is ignored as a
/// stale engine revision instead of resetting the complete committed prefix.
fileprivate struct LegacyCaptionTranscriptReconciler {
    struct Configuration: Sendable {
        var maximumVolatileAge: TimeInterval = 3.5
        var minimumRollingCharacters = 28
        var maximumVolatileCharacters = 110
        var volatileTailCharacters = 12
    }

    struct Output: Equatable, Sendable {
        let finalText: String?
        let volatileText: String?

        static let none = Output(finalText: nil, volatileText: nil)
    }

    var configuration: Configuration
    private(set) var committedText = ""
    private(set) var lastSeenText = ""

    private var lastCommitAt: Date
    private var repeatedPartials = 0

    init(configuration: Configuration = Configuration(), now: Date = Date()) {
        self.configuration = configuration
        self.lastCommitAt = now
    }

    mutating func reset(now: Date = Date()) {
        committedText = ""
        lastSeenText = ""
        lastCommitAt = now
        repeatedPartials = 0
    }

    mutating func update(cumulativeText: String, now: Date = Date()) -> Output {
        let text = cumulativeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .none }
        guard accepts(text) else { return .none }

        if text == lastSeenText {
            repeatedPartials += 1
        } else {
            repeatedPartials = 1
        }
        lastSeenText = text

        let pending = text.hasPrefix(committedText)
            ? String(text.dropFirst(committedText.count))
            : (committedText.isEmpty ? text : "")
        guard !pending.isEmpty else { return .none }

        let sentenceRange = pending.range(of: "(?:[.!?](?:\\s|$))|[。！？…]",
                                          options: [.regularExpression, .backwards])
        let age = now.timeIntervalSince(lastCommitAt)
        let decision = LegacyCaptionEndpointPolicy.decide(
            text: pending,
            age: age,
            repeatedPartials: repeatedPartials,
            hasSentenceTerminator: sentenceRange != nil,
            maximumAge: configuration.maximumVolatileAge,
            minimumCharacters: configuration.minimumRollingCharacters,
            maximumCharacters: configuration.maximumVolatileCharacters)

        let finalRaw: String
        if let sentenceRange {
            finalRaw = String(pending[..<sentenceRange.upperBound])
        } else if decision == .finalize,
                  let cut = Self.rollingCommitPoint(pending,
                                                    since: lastCommitAt,
                                                    now: now,
                                                    configuration: configuration,
                                                    force: true) {
            finalRaw = String(pending[..<cut])
        } else {
            return Output(finalText: nil,
                          volatileText: pending.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        committedText += finalRaw
        lastCommitAt = now
        repeatedPartials = 0
        let finalText = finalRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = String(pending.dropFirst(finalRaw.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Output(finalText: finalText.isEmpty ? nil : finalText,
                      volatileText: tail.isEmpty ? nil : tail)
    }

    mutating func flush(cumulativeText: String? = nil) -> Output {
        if let cumulativeText {
            let text = cumulativeText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, accepts(text) {
                lastSeenText = text
            }
        }
        guard !lastSeenText.isEmpty else { return .none }
        guard lastSeenText.hasPrefix(committedText) else { return .none }
        let rest = String(lastSeenText.dropFirst(committedText.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        committedText = lastSeenText
        repeatedPartials = 0
        lastCommitAt = Date()
        return rest.isEmpty ? .none : Output(finalText: rest, volatileText: nil)
    }

    static func rollingCommitPoint(_ text: String,
                                   since: Date,
                                   now: Date = Date(),
                                   configuration: Configuration = Configuration(),
                                   force: Bool = false) -> String.Index? {
        guard text.count >= configuration.minimumRollingCharacters else { return nil }
        let overdue = now.timeIntervalSince(since) >= configuration.maximumVolatileAge
        guard force || overdue || text.count >= configuration.maximumVolatileCharacters else { return nil }

        let keep = min(configuration.volatileTailCharacters,
                       max(1, text.count / 4))
        let keepBack = text.index(text.endIndex, offsetBy: -keep)
        let head = text[..<keepBack]
        guard !head.isEmpty else { return nil }
        if let boundary = head.lastIndex(where: { "、，,;；:：…".contains($0) }) {
            return text.index(after: boundary)
        }
        if let space = head.lastIndex(of: " ") {
            return text.index(after: space)
        }
        // CJK, Japanese and Thai do not require a Latin word boundary.
        if head.contains(where: { isSpaceless($0) }) {
            return keepBack
        }
        return nil
    }

    private func accepts(_ text: String) -> Bool {
        guard !committedText.isEmpty else { return true }
        if text.hasPrefix(committedText) { return true }
        // A shorter callback is a stale/reset revision. Refuse it rather than
        // replaying the already-emitted prefix and duplicating captions.
        if lastSeenText.hasPrefix(text) || committedText.hasPrefix(text) { return false }
        // The engine may revise the most recent volatile words, but it may not
        // rewrite a settled prefix. A non-prefix callback is therefore ignored
        // until the engine emits a compatible cumulative revision again.
        return false
    }

    private static func isSpaceless(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0x0E00...0x0E7F, 0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }
}
