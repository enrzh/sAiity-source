import Foundation
import Testing

@testable import Syllivra

@Suite("Caption reconciler properties")
struct CaptionReconcilerPropertyTests {
    private let t0 = Date(timeIntervalSince1970: 50_000)

    private static let allVocabularies = CaptionGen.latinVocabularies + CaptionGen.spacelessVocabularies
        + CaptionGen.newlySpacelessVocabularies

    // MARK: B01

    @Test("B01 CJK terminators commit with no following space")
    func b01CJKTerminators() {
        Property.check("B01 CJK terminators") { r, size in
            let head = r.words(from: CaptionGen.chinese + CaptionGen.kana, count: 1...max(1, size / 2))
                .replacingOccurrences(of: " ", with: "")
            let mark = r.element(of: ["。", "！", "？", "…"])
            let tail = r.words(from: CaptionGen.chinese + CaptionGen.kana, count: 0...3)
                .replacingOccurrences(of: " ", with: "")
            var reconciler = CaptionTranscriptReconciler(now: t0)
            let output = reconciler.update(cumulativeText: head + mark + tail, now: t0)
            try require(output.finalText == head + mark, "\(head + mark + tail) -> \(output)")
            try require(output.volatileText == (tail.isEmpty ? nil : tail), "tail \(output)")
        }
    }

    /// Exhaustive over every Unicode letter in U+0000…U+323AF whose 40-fold
    /// repetition is 40 Characters: the merger's separator and the reconciler's
    /// rolling cut must classify it the same way (one shared table).
    @Test("B01 one spaceless table (exhaustive over letters up to U+323AF)")
    func b01SharedSpacelessTable() {
        var disagreements: [String] = []
        var checked = 0
        for value in UInt32(0)...0x323AF {
            guard let scalar = Unicode.Scalar(value),
                  [.uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter].contains(scalar.properties.generalCategory) else { continue }
            let unit = String(Character(scalar))
            let run = String(repeating: unit, count: 40)
            guard run.count == 40 else { continue }
            checked += 1
            let mergerTight = !CaptionTextMerger.concatenate(unit, unit).contains(" ")
            let cut = CaptionTranscriptReconciler.rollingCommitPoint(run, since: t0, now: t0, force: true)
            if mergerTight != (cut != nil) {
                disagreements.append(String(format: "U+%04X", value))
            }
        }
        #expect(checked > 100_000)
        #expect(disagreements.isEmpty,
                "\(disagreements.count) letters disagree, e.g. \(disagreements.prefix(8))")
    }

    // MARK: B02

    @Test("B02 rolling commit point is a valid, conservative cut")
    func b02RollingCommitPoint() {
        let config = CaptionTranscriptReconciler.Configuration()
        Property.check("B02 rolling commit point", maxSize: 60) { r, size in
            let text: String
            switch r.int(in: 0...3) {
            case 0: text = CaptionGen.transcript(&r, size: size, vocabularies: Self.allVocabularies, numeric: true)
            case 1: text = r.string(from: Array("abcdefghij"), length: 20...160)
            case 2: text = r.words(from: r.element(of: CaptionGen.newlySpacelessVocabularies), count: 4...40)
                .replacingOccurrences(of: " ", with: "")
            default: text = r.words(from: CaptionGen.english + CaptionGen.numeric, count: 4...30)
            }
            let since = t0.addingTimeInterval(-r.double(in: 0...8))
            let force = r.bool()
            let cut = CaptionTranscriptReconciler.rollingCommitPoint(text, since: since, now: t0,
                                                                    configuration: config, force: force)
            let n = text.count
            let overdue = t0.timeIntervalSince(since) >= config.maximumVolatileAge
            if n < config.minimumRollingCharacters || !(force || overdue || n >= config.maximumVolatileCharacters) {
                try require(cut == nil, "cut without a trigger in \(text)")
                return
            }
            if n >= config.maximumVolatileCharacters {
                try require(cut != nil, "no cut over the maximum: \(text)")
            }
            guard let cut else { return }
            let head = String(text[..<cut])
            let tail = String(text[cut...])
            try require(!head.isEmpty && head + tail == text, "invalid cut in \(text)")
            let keep = min(config.volatileTailCharacters, max(1, n / 4))
            try require(tail.count >= keep, "tail \(tail.count) < \(keep) in \(text)")
            let last = head.last!
            let atBoundary = "、，,;；:：…".contains(last) || last == " "
            let spaceless = head.contains { CaptionGen.isSpaceless($0) }
            try require(atBoundary || spaceless || n >= config.maximumVolatileCharacters,
                        "mid-word cut \(head)|\(tail)")
            if last == " " {
                let word = head.trimmingCharacters(in: .whitespaces)
                try require(!word.hasSuffix("."), "cut after a non-terminal dot: \(head)|\(tail)")
            }
        }
    }

    // MARK: B03

    @Test("B03 committed text is an immutable prefix; stale and non-prefix callbacks change nothing")
    func b03CommittedPrefix() {
        Property.check("B03 committed prefix") { r, size in
            let full = CaptionGen.transcript(&r, size: size, vocabularies: Self.allVocabularies, numeric: true)
            let steps = CaptionGen.stream(&r, of: full, start: t0, staleProbability: 0.25)
            var reconciler = CaptionTranscriptReconciler(now: t0)
            var finals = ""
            for step in steps {
                let committedBefore = reconciler.committedText
                let seenBefore = reconciler.lastSeenText
                let trimmed = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let output = reconciler.update(cumulativeText: step.text, now: step.now)
                finals += output.finalText ?? ""
                try require(reconciler.committedText.hasPrefix(committedBefore), "committed text rewritten")
                try require(reconciler.lastSeenText.hasPrefix(reconciler.committedText), "committed not a prefix of seen")
                try require(CaptionGen.stripped(finals) == CaptionGen.stripped(reconciler.committedText),
                            "finals \(finals) != committed \(reconciler.committedText)")
                if !committedBefore.isEmpty, trimmed.utf8.count < committedBefore.utf8.count {
                    try require(output == .none && reconciler.lastSeenText == seenBefore
                                && reconciler.committedText == committedBefore,
                                "stale callback \(trimmed) changed state")
                }
            }
            // A rewrite inside the committed prefix is ignored, however long the text.
            let committed = Array(reconciler.committedText)
            guard committed.count > 1 else { return }
            var mutated = committed
            let index = r.int(in: 0...(committed.count - 1))
            mutated[index] = mutated[index] == "Z" ? "Y" : "Z"
            let before = reconciler
            var after = reconciler
            let output = after.update(cumulativeText: String(mutated) + " more words here", now: t0.addingTimeInterval(1e5))
            try require(output == .none, "non-prefix accepted: \(output)")
            try require(after.committedText == before.committedText && after.lastSeenText == before.lastSeenText,
                        "non-prefix callback changed state")
        }
    }

    // MARK: B04

    @Test("B04 flush emits the uncommitted rest exactly once")
    func b04Flush() {
        Property.check("B04 flush") { r, size in
            let full = CaptionGen.transcript(&r, size: size, vocabularies: Self.allVocabularies, numeric: true)
            let steps = CaptionGen.stream(&r, of: full, start: t0, staleProbability: 0.2)
            var reconciler = CaptionTranscriptReconciler(now: t0)
            var finals: [String] = []
            for step in steps.dropLast(r.int(in: 0...min(2, steps.count))) {
                if let text = reconciler.update(cumulativeText: step.text, now: step.now).finalText { finals.append(text) }
            }
            // An incompatible flush text is ignored: same result as no text.
            var plain = reconciler
            var incompatible = reconciler
            let a = plain.flush()
            let b = incompatible.flush(cumulativeText: reconciler.committedText.isEmpty ? "" : "Zq " + full)
            if !reconciler.committedText.isEmpty {
                try require(a == b, "incompatible flush text changed the result: \(a) vs \(b)")
            }
            let flushed = reconciler.flush(cumulativeText: full)
            if let text = flushed.finalText { finals.append(text) }
            try require(CaptionGen.stripped(finals.joined()) == CaptionGen.stripped(full),
                        "finals \(finals) != \(full)")
            try require(reconciler.committedText == full.trimmingCharacters(in: .whitespacesAndNewlines),
                        "committed after flush")
            try require(reconciler.flush(cumulativeText: full) == .none, "second flush not empty")
        }
    }

    // MARK: (e) end to end

    /// The core property: any chunking of any transcript, flushed with the
    /// full text, loses and duplicates nothing — and neither does sentence
    /// assembly through `joinClauses` with the app's close rule.
    @MainActor
    @Test("E2E finals and assembled sentences reproduce the transcript (Character chunking)")
    func endToEndCharacterChunking() {
        Property.check("E2E character chunking", maxSize: 60) { r, size in
            try Self.checkEndToEnd(&r, size: size, scalarBoundaries: false, start: t0)
        }
    }

    @MainActor
    @Test("E2E finals and assembled sentences reproduce the transcript (Unicode-scalar chunking)")
    func endToEndScalarChunking() {
        Property.check("E2E scalar chunking", maxSize: 60) { r, size in
            try Self.checkEndToEnd(&r, size: size, scalarBoundaries: true, start: t0)
        }
    }

    @MainActor
    private static func checkEndToEnd(_ r: inout SeededRandom, size: Int, scalarBoundaries: Bool, start: Date) throws {
        let full = CaptionGen.transcript(&r, size: size, vocabularies: allVocabularies, numeric: true)
        let steps = CaptionGen.stream(&r, of: full, start: start, scalarBoundaries: scalarBoundaries,
                                      staleProbability: 0.1)
        let replay = CaptionReplay.run(steps, full: full, start: start)
        try require(CaptionGen.stripped(replay.finals.joined()) == CaptionGen.stripped(full),
                    "finals \(replay.finals) != \(full)")
        try require(replay.finals.allSatisfy { !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) },
                    "empty or untrimmed final in \(replay.finals)")

        // renderCaptionText / closeSentence: a final extends the open sentence,
        // which closes on a terminator or at the length cap.
        var sentences: [String] = []
        var parts: [String] = []
        for final in replay.finals {
            parts.append(final)
            let line = SentenceAssembler.joinClauses(parts)
            let ended = line.last.map(SentenceAssembler.sentenceTerminators.contains) ?? false
            if ended || line.count >= SentenceAssembler.maxSentenceChars {
                sentences.append(line)
                parts.removeAll()
            }
        }
        if !parts.isEmpty { sentences.append(SentenceAssembler.joinClauses(parts)) }
        try require(CaptionGen.stripped(sentences.joined()) == CaptionGen.stripped(full),
                    "assembled \(sentences) != \(full)")
    }

    // MARK: I16 over random streams

    /// No final other than the flush ends on a dot that the transcript then
    /// continues as a number ("2.5"), or after initials, a listed
    /// abbreviation or a German ordinal before a month.
    @Test("I16 no streamed final ends inside a number, abbreviation, initials or ordinal")
    func i16NoFalseSentenceEnd() {
        let months = ["Mai", "Januar", "Juni"]
        Property.check("I16 false sentence end", maxSize: 60) { r, size in
            let full = CaptionGen.transcript(&r, size: size, vocabularies: Self.allVocabularies, numeric: true)
                .replacingOccurrences(of: "Zug", with: r.element(of: months))
            let steps = CaptionGen.stream(&r, of: full, start: t0, staleProbability: 0.1)
            let trimmedFull = full.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try CaptionReplay.run(steps, full: full, start: t0) { reconciler, output in
                guard output.finalText?.hasSuffix(".") == true else { return }
                let committed = reconciler.committedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let rest = String(trimmedFull.utf8.dropFirst(committed.utf8.count))!
                let words = committed.split(whereSeparator: { $0.isWhitespace })
                let word = String(words.last ?? "").trimmingCharacters(in: CharacterSet(charactersIn: ".(\"¿¡"))
                let detail = "\(committed.suffix(30).debugDescription) | \(rest.prefix(20).debugDescription)"
                try require(rest.isEmpty || rest.first!.isWhitespace, "dot continues the token: \(detail)")
                try require(!CaptionTranscriptReconciler.nonTerminalAbbreviations.contains(word.lowercased()),
                            "ends after an abbreviation: \(detail)")
                let initials = word.split(separator: ".", omittingEmptySubsequences: false)
                    .allSatisfy { $0.count == 1 && $0.first!.isLetter }
                try require(!initials || (word.count == 1 && word.first!.isLowercase), "ends after initials: \(detail)")
                if word.last?.isNumber == true, word.count <= 3 {
                    let next = rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
                    try require(!months.contains(next), "ordinal split: \(detail)")
                }
            }
        }
    }

    // MARK: volatile bound (I19)

    @Test("I19 the volatile tail never stays over the maximum after a callback")
    func i19VolatileBound() {
        let config = CaptionTranscriptReconciler.Configuration()
        Property.check("I19 volatile bound", maxSize: 60) { r, size in
            let full = CaptionGen.transcript(&r, size: size, vocabularies: Self.allVocabularies, numeric: true)
                + " " + r.string(from: Array("ສກကabc"), length: 0...200)
            let steps = CaptionGen.stream(&r, of: full, start: t0)
            _ = try CaptionReplay.run(steps, full: full, start: t0) { _, output in
                if let volatile = output.volatileText {
                    try require(volatile.count < config.maximumVolatileCharacters,
                                "volatile \(volatile.count) characters")
                }
            }
        }
    }
}
