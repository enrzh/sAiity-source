import Foundation
import Testing

@testable import Syllivra

/// Property tests for `Export`: cue splitting, the readability floor, SRT and
/// WebVTT files, clocks and bulk-export file names.
///
/// The files are checked by `StrictSubtitleParser`, which is stricter than a
/// player: it rejects any line terminator other than LF, a blank line inside a
/// cue, an arrow inside a body, and any cue that is empty, backwards or
/// overlapping its successor.
struct ExportPropertyTests {

    // MARK: - Strict parser (bytes/scalars, LF only)

    struct ParsedCue {
        let number: Int?
        let start: Int
        let end: Int
        let body: [String]
    }

    enum Dialect { case srt, vtt }

    static let forbiddenTerminators: Set<UInt32> = [0x0D, 0x0B, 0x0C, 0x85, 0x2028, 0x2029]
    static let maximum = Export.maximumMilliseconds

    static func timestamp(_ line: Substring, separator: Character) throws -> Int {
        let parts = line.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count >= 2, parts[1].count == 2 else {
            throw PropertyFailure("bad timestamp \(line)")
        }
        let tail = parts[2].split(separator: separator, omittingEmptySubsequences: false)
        guard tail.count == 2, tail[0].count == 2, tail[1].count == 3 else {
            throw PropertyFailure("bad timestamp \(line)")
        }
        for p in [parts[0], parts[1], tail[0], tail[1]] {
            guard p.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) else {
                throw PropertyFailure("non-ASCII digits in \(line)")
            }
        }
        guard let h = Int(parts[0]), let m = Int(parts[1]), let s = Int(tail[0]), let ms = Int(tail[1]),
              m < 60, s < 60 else { throw PropertyFailure("bad timestamp \(line)") }
        return ((h * 60 + m) * 60 + s) * 1000 + ms
    }

    static func parse(_ file: String, _ dialect: Dialect) throws -> [ParsedCue] {
        for scalar in file.unicodeScalars where forbiddenTerminators.contains(scalar.value) {
            throw PropertyFailure("forbidden terminator U+\(String(scalar.value, radix: 16))")
        }
        var text = Substring(file)
        if dialect == .vtt {
            guard text.hasPrefix("WEBVTT\n\n") else { throw PropertyFailure("missing WEBVTT header") }
            text = text.dropFirst("WEBVTT\n\n".count)
        }
        if text.isEmpty { return [] }
        guard text.hasSuffix("\n\n"), !text.hasSuffix("\n\n\n") else {
            throw PropertyFailure("file must end with exactly one blank line")
        }
        let blocks = text.dropLast(2).components(separatedBy: "\n\n")
        let separator: Character = dialect == .srt ? "," : "."
        var cues: [ParsedCue] = []
        for block in blocks {
            var lines = block.split(separator: "\n", omittingEmptySubsequences: false)
            for line in lines where line.unicodeScalars.allSatisfy(isSpace) {
                throw PropertyFailure("blank line inside a cue: \(block.debugDescription)")
            }
            var number: Int?
            if dialect == .srt {
                guard let first = lines.first, let n = Int(first),
                      first.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) else {
                    throw PropertyFailure("missing cue number in \(block.debugDescription)")
                }
                number = n
                lines.removeFirst()
            }
            guard lines.count >= 2 else { throw PropertyFailure("cue without a body: \(block.debugDescription)") }
            let timing = lines[0].components(separatedBy: " --> ")
            guard timing.count == 2 else { throw PropertyFailure("bad timing line \(lines[0].debugDescription)") }
            let start = try timestamp(Substring(timing[0]), separator: separator)
            let end = try timestamp(Substring(timing[1]), separator: separator)
            let body = lines.dropFirst().map(String.init)
            for line in body where line.contains("-->") {
                throw PropertyFailure("arrow inside a body: \(line.debugDescription)")
            }
            cues.append(ParsedCue(number: number, start: start, end: end, body: body))
        }
        return cues
    }

    /// The invariants every exported file must hold, for any input.
    static func validate(_ file: String, _ dialect: Dialect) throws -> [ParsedCue] {
        let cues = try parse(file, dialect)
        for (index, cue) in cues.enumerated() {
            if dialect == .srt { try require(cue.number == index + 1, "cue \(index) numbered \(String(describing: cue.number))") }
            try require(cue.start < cue.end, "cue \(index + 1) is not positive: \(cue.start)..\(cue.end)")
            try require(cue.end <= maximum, "cue \(index + 1) ends after 99:59:59,999")
            if index + 1 < cues.count {
                let next = cues[index + 1]
                try require(cue.start <= next.start, "starts go backwards at cue \(index + 2)")
                try require(cue.end <= next.start, "cue \(index + 1) ends at \(cue.end), after the next starts at \(next.start)")
            }
        }
        return cues
    }

    /// `CharacterSet.whitespacesAndNewlines` also counts U+200B, which the
    /// exporter trims at cue edges, so it is not part of "the text" either.
    static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    static func squash(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !isSpace($0) }))
    }

    // MARK: - Generators

    static let hostileTimes: [Double] = [
        0, 0.0005, 0.9987, 0.999, 1, 1.9996, 5, 59.9995, 3599.9996, 999.9995, 86_399.9999, 359_999.9994,
        359_999.999, 360_000, 1e9, 1e19, 1e300, .greatestFiniteMagnitude, .infinity,
        -0.0, -1, -1e19, -.infinity, .nan, 1e-300, .leastNormalMagnitude, .leastNonzeroMagnitude,
    ]

    static let texts: [String] = [
        "", " ", "\n", "\n\n", "\r\n\r\n", "\r", "\u{2028}", "\u{85}", "\t", "\u{00A0}", "\u{200B}",
        "Hello", "Hello world.", "Well, this is a longer sentence, with clauses; and more!", "x",
        "-->", "a --> b", "00:00:01,000 --> 00:00:02,000", "WEBVTT", "NOTE x", "42", "1\n2\n3",
        "日本語の字幕です。次の文です！", "你好，世界。再见？", "한국어 자막입니다.", "😀 emoji 👩🏽‍💻 text 🇩🇪",
        "e\u{301}clair", "العربية؟ نعم.", "\"Quoted.\" Next one.", "(Aside.) Then more text.",
        String(repeating: "a", count: 150), String(repeating: "word ", count: 60),
        "Hallo.\n\nWelt.", "line one\nline two", "  padded  ",
    ]

    static func anyText(_ r: inout SeededRandom) -> String {
        switch r.int(in: 0...3) {
        case 0: return r.element(of: texts)
        case 1: return r.element(of: texts) + r.element(of: ["", " ", "\n", "\n\n", " --> "]) + r.element(of: texts)
        case 2:
            let alphabet: [Character] = ["a", "b", " ", " ", "\n", ".", ",", "。", "!", "\"", "”", "日", "😀", "é", "-", ">", "\t", "\r"]
            return r.string(from: alphabet, length: 0...120)
        default:
            return r.words(from: ["the", "meeting", "starts", "now,", "okay.", "Dr.", "ja", "nein?", "Bitte", "gut!"], count: 0...40)
        }
    }

    static func anyTime(_ r: inout SeededRandom) -> Double {
        r.bool(0.5) ? r.element(of: hostileTimes) : r.double(in: -10...400)
    }

    static func hostileSegments(_ r: inout SeededRandom, size: Int) -> [Segment] {
        r.array(count: 0...max(1, size / 3)) { r in
            var words: [TimedWord]? = nil
            if r.bool(0.3) {
                words = r.array(count: 0...6) { r in
                    TimedWord(start: anyTime(&r), end: anyTime(&r), text: r.element(of: [" Hello", " world.", " ja,", "x", " ", "\n", " -->"]))
                }
            }
            let translated = r.bool(0.35)
            return Segment(i: r.int(in: 0...5), t0: anyTime(&r), t1: anyTime(&r), text: anyText(&r), loc: "en",
                           tr: translated ? anyText(&r) : (r.bool(0.1) ? "" : nil), trLoc: "de", words: words,
                           turn: r.bool(0.2) ? true : nil, speaker: r.bool(0.2) ? "voice-1" : nil)
        }
    }

    /// Times that survive to the file (below 99:59:59), so no cue is dropped for
    /// having no representable start.
    static func ordinarySegments(_ r: inout SeededRandom, size: Int, withWords: Bool = true) -> [Segment] {
        r.array(count: 0...max(1, size / 3)) { r in
            let t0 = r.bool(0.2) ? r.element(of: [0.0, 1, 1, 5, 5.0005, 0.9987]) : r.double(in: 0...300)
            let t1 = r.bool(0.2) ? t0 : (r.bool(0.1) ? t0 - r.double(in: 0...3) : t0 + r.double(in: 0...20))
            var words: [TimedWord]? = nil
            if withWords, r.bool(0.3) {
                var cursor = t0
                words = r.array(count: 1...8) { r in
                    cursor += r.double(in: 0...1.5)
                    defer { cursor += r.double(in: 0...0.8) }
                    return TimedWord(start: cursor, end: cursor + r.double(in: 0...0.8),
                                     text: " " + r.element(of: ["Hello", "world.", "ja,", "x", "日本", "😀", "a-->b"]))
                }
            }
            let translated = r.bool(0.35)
            return Segment(i: 0, t0: t0, t1: t1, text: anyText(&r), loc: "en",
                           tr: translated ? anyText(&r) : (r.bool(0.1) ? " " : nil), trLoc: "de", words: words)
        }
    }

    static func expectedText(_ seg: Segment) -> String {
        if let tr = seg.tr, !tr.isEmpty { return seg.text + tr }
        if let words = seg.words, !words.isEmpty { return words.map(\.text).joined() }
        return seg.text
    }

    // MARK: - B44, I46, I47, I50, I51: files

    @Test("B44/I46/I47/I50/I51 SRT and WebVTT parse strictly for any times and texts")
    func filesAreValidForAnyInput() {
        Property.check("export-files-valid", maxSize: 60) { r, size in
            let segments = Self.hostileSegments(&r, size: size)
            let srt = Export.srt(segments), vtt = Export.vtt(segments)
            let a = try Self.validate(srt, .srt)
            let b = try Self.validate(vtt, .vtt)
            try require(a.map(\.start) == b.map(\.start) && a.map(\.end) == b.map(\.end) && a.map(\.body) == b.map(\.body),
                        "SRT and VTT disagree")
        }
    }

    @Test("B42/B44/I49 file text equals segment text modulo whitespace, and times stay in the file")
    func fileTextRoundTrips() {
        Property.check("export-roundtrip", maxSize: 60) { r, size in
            let segments = Self.ordinarySegments(&r, size: size)
            let cues = try Self.validate(Export.srt(segments), .srt)
            let expected = segments.map(Self.expectedText).joined()
            let actual = cues.flatMap(\.body).joined()
            try require(Self.squash(expected) == Self.squash(actual),
                        "text changed: \(Self.squash(expected).debugDescription) != \(Self.squash(actual).debugDescription)")
            let vtt = try Self.validate(Export.vtt(segments), .vtt)
            try require(vtt.map(\.body) == cues.map(\.body), "VTT bodies differ from SRT bodies")
        }
    }

    @Test("I51 a translation or text with blank lines, CR, U+2028 or an arrow never breaks a cue")
    func bodiesNeverBreak() throws {
        for tr in ["Hallo.\n\nWelt.", "\n\nx", "x\n\n", "a\r\n\r\nb", "a\u{2028}\u{2028}b", "\n", " ", "-->", "a-->b-->c"] {
            for text in ["Hello", "", "   ", "\n\n", "x --> y"] {
                let seg = Segment(i: 0, t0: 0, t1: 5, text: text, loc: "en", tr: tr, trLoc: "de")
                _ = try Self.validate(Export.srt([seg]), .srt)
                _ = try Self.validate(Export.vtt([seg]), .vtt)
            }
        }
        let seg = Segment(i: 0, t0: 0, t1: 5, text: "Hello", loc: "en", tr: "Hallo.\n\nWelt.", trLoc: "de")
        #expect(Export.srt([seg]) == "1\n00:00:00,000 --> 00:00:05,000\nHello\nHallo.\nWelt.\n\n")
        // a segment with nothing to show yields no cue and no number
        let empty = Segment(i: 0, t0: 0, t1: 5, text: "", loc: "en", tr: "\n", trLoc: "de")
        #expect(Export.srt([empty]).isEmpty)
        #expect(Export.vtt([empty]) == "WEBVTT\n\n")
    }

    @Test("I46 no cue is empty or backwards after rounding to milliseconds")
    func roundingNeverCollapsesACue() {
        Property.check("export-rounding", maxSize: 30) { r, size in
            let segments: [Segment] = r.array(count: 1...max(1, size / 2)) { r in
                let base = r.double(in: 0...50)
                let t0 = r.bool(0.5) ? (base * 1000).rounded() / 1000 + r.element(of: [0, 0.0001, 0.0004, 0.00049, 0.0005, -0.0001]) : base
                return Segment(i: 0, t0: t0, t1: t0 + r.element(of: [0, 0.0001, 0.0009, 0.001, 0.0011]), text: "hi", loc: "en")
            }
            _ = try Self.validate(Export.srt(segments), .srt)
        }
        let cues = try? Self.validate(Export.srt([
            Segment(i: 0, t0: 0.9987, t1: 0.999, text: "hi", loc: "en"),
            Segment(i: 1, t0: 0.999, t1: 3, text: "next", loc: "en")]), .srt)
        #expect(cues?.map(\.start) == [999, 1000] && cues?.map(\.end) == [1000, 3000])
        let carry = try? Self.validate(Export.srt([Segment(i: 0, t0: 1.9996, t1: 4, text: "a", loc: "en")]), .srt)
        #expect(carry?.first?.start == 2000, "1.9996 s carries to 00:00:02,000")
    }

    @Test("I47 a cue never overlaps the next segment even when segments repeat or reverse starts")
    func noOverlapForRepeatedStarts() throws {
        let same = [Segment(i: 0, t0: 5, t1: 5, text: "hello", loc: "en"), Segment(i: 1, t0: 5, t1: 7, text: "world", loc: "en")]
        let cues = try Self.validate(Export.srt(same), .srt)
        #expect(cues.map(\.start) == [5000, 5001] && cues.map(\.end) == [5001, 7000])
        let reversed = [Segment(i: 0, t0: 9, t1: 10, text: "late", loc: "en"), Segment(i: 1, t0: 2, t1: 3, text: "early", loc: "en")]
        _ = try Self.validate(Export.srt(reversed), .srt)
    }

    @Test("EXHAUSTIVE every millisecond up to 00:02:00,000 round-trips through SRT and WebVTT stamps")
    func everyMillisecondStamp() throws {
        for ms in 0...120_000 {
            let t0 = Double(ms) / 1000
            let seg = Segment(i: 0, t0: t0, t1: t0 + 2, text: "a", loc: "en")
            let srt = try Self.parse(Export.srt([seg]), .srt)
            try require(srt.count == 1 && srt[0].start == ms && srt[0].end == ms + 2000, "ms \(ms) became \(srt.map { ($0.start, $0.end) })")
        }
        for ms in stride(from: 3_599_000, through: 3_602_000, by: 1) + [86_399_999, 359_998_999] {
            let t0 = Double(ms) / 1000
            let seg = Segment(i: 0, t0: t0, t1: t0 + 1.5, text: "a", loc: "en")
            let vtt = try Self.parse(Export.vtt([seg]), .vtt)
            try require(vtt.count == 1 && vtt[0].start == ms, "ms \(ms) became \(vtt.map(\.start))")
        }
    }

    @Test("I50 hostile numbers: huge, infinite, NaN and denormal times and spans never trap")
    func hostileNumbersAreTotal() throws {
        let hostile = Self.hostileTimes
        for a in hostile {
            #expect(Export.clock(a).range(of: #"^\d{1,2}:[0-5]\d:[0-5]\d$"#, options: .regularExpression) != nil, "clock(\(a)) = \(Export.clock(a))")
            for b in hostile {
                for text in ["ab", "a long enough sentence to be split. And another one follows here, with clauses; it goes on and on."] {
                    let seg = Segment(i: 0, t0: a, t1: b, text: text, loc: "en", tr: nil, trLoc: nil,
                                      words: nil)
                    _ = try Self.validate(Export.srt([seg]), .srt)
                    _ = try Self.validate(Export.vtt([seg, seg]), .vtt)
                    let timed = Segment(i: 0, t0: a, t1: b, text: text, loc: "en", words: [TimedWord(start: a, end: b, text: text)])
                    _ = try Self.validate(Export.srt([timed]), .srt)
                    _ = Export.cues(from: seg)
                    _ = Export.txt([seg]); _ = Export.markdown([seg], meta: SessionMeta(id: "x", startedAt: Date(timeIntervalSince1970: 0), endedAt: nil, locale: "en", translateTo: nil), localized: false)
                }
            }
        }
        #expect(Export.clock(-1) == "0:00:00" && Export.clock(.nan) == "0:00:00")
        #expect(Export.clock(1e19) == "99:59:59" && Export.clock(.infinity) == "99:59:59")
        // a cue that would start at or after 99:59:59,999 has no timestamp: dropped, and the rest survive
        let big = [Segment(i: 0, t0: 1e19, t1: 1e19, text: "x", loc: "en"), Segment(i: 1, t0: 5, t1: 6, text: "y", loc: "en")]
        let kept = try Self.validate(Export.srt(big), .srt)
        #expect(kept.count == 1 && kept[0].start == 5000 && kept[0].body == ["y"])
        let last = try Self.validate(Export.srt([Segment(i: 0, t0: 359_999.5, t1: 1e19, text: "x", loc: "en")]), .srt)
        #expect(last.count == 1 && last[0].start == 359_999_500 && last[0].end == Export.maximumMilliseconds)
        #expect(try Self.validate(Export.srt(Array(repeating: big[0], count: 5)), .srt).isEmpty)
    }

    @Test("I45 clock is monotone and shaped H:MM:SS for any Double")
    func clockIsMonotone() {
        Property.check("export-clock", maxSize: 20) { r, _ in
            let a = Self.anyTime(&r), b = Self.anyTime(&r)
            let low = min(a.isNaN ? 0 : a, b.isNaN ? 0 : b), high = max(a.isNaN ? 0 : a, b.isNaN ? 0 : b)
            func seconds(_ s: String) -> Int {
                let p = s.split(separator: ":").compactMap { Int($0) }
                return p.count == 3 ? p[0] * 3600 + p[1] * 60 + p[2] : -1
            }
            try require(seconds(Export.clock(a)) >= 0 && seconds(Export.clock(b)) >= 0, "malformed clock for \(a) / \(b)")
            try require(seconds(Export.clock(low)) <= seconds(Export.clock(high)), "clock not monotone: \(low) \(high)")
        }
    }

    // MARK: - B42, I48: cue splitting

    @Test("B42/I48 cues cover the text, never run backwards, and respect the budget unless one token is longer")
    func cueSplitting() {
        let vocabulary = ["a", "ab", "the", "meeting", "starts", "tomorrow", "internationalization", "x", "Well,", "okay.", "yes!", "no?", "later;", "abcdefgh", "abcde"]
        Property.check("export-cues", maxSize: 80) { r, size in
            let text = r.words(from: vocabulary, count: 1...max(2, size * 2))
            let t0 = r.double(in: 0...100)
            let span = r.element(of: [0.5, 1, 3, 7, 15, 60])
            let seg = Segment(i: 0, t0: t0, t1: t0 + span, text: text, loc: "en")
            let budgetSetting = r.int(in: 12...84)
            let cues = Export.cues(from: seg, maxChars: budgetSetting, maxDur: 1e9)
            try require(Self.squash(cues.map(\.text).joined()) == Self.squash(text), "text changed")
            var previous = (t0: -1.0, t1: -1.0)
            for cue in cues {
                try require(cue.t1 > cue.t0, "empty cue \(cue)")
                try require(cue.t0 >= previous.t0 && cue.t1 >= previous.t1, "cues run backwards")
                try require(cue.t0 >= t0, "cue starts before the segment")
                try require(!cue.text.isEmpty && cue.text == cue.text.trimmingCharacters(in: .whitespacesAndNewlines), "untrimmed cue")
                // the budget is max(12, maxChars) here because maxDur is unbounded
                let budget = max(12, budgetSetting)
                try require(cue.text.count <= budget || !cue.text.contains(" "),
                            "cue of \(cue.text.count) > \(budget): \(cue.text)")
                previous = (cue.t0, cue.t1)
            }
            if let last = cues.last { try require(last.t1 <= t0 + span + Double(cues.count) * 0.001 + 1e-9, "last cue ends too late") }
        }
    }

    @Test("I48 a cue never exceeds the 84-character budget because a word followed a clause cut")
    func budgetAfterClauseCut() {
        let w = (0..<13).map { _ in "abcde" }.joined(separator: " ")
        let seg = Segment(i: 0, t0: 0, t1: 3, text: "Well, \(w) abcdefgh ijklm", loc: "en")
        let cues = Export.cues(from: seg)
        #expect(cues.allSatisfy { $0.text.count <= Export.cueCharacterBudget }, "\(cues.map(\.text.count))")
        #expect(Self.squash(cues.map(\.text).joined()) == Self.squash(seg.text))
    }

    @Test("B42 no cue opens with a closing mark that belongs to the sentence before it")
    func noCueStartsWithClosingMark() {
        let vocabulary = ["He", "said", "stop.\"", "Then", "left!)", "We", "stayed?»", "Why", "ok.」", "fine,", "and"]
        Property.check("export-closing-marks", maxSize: 60) { r, size in
            let text = r.words(from: vocabulary, count: 1...max(2, size * 2))
            let seg = Segment(i: 0, t0: 0, t1: Double(r.int(in: 2...30)), text: text, loc: "en")
            for cue in Export.cues(from: seg) {
                try require(!"\")]'»›」』”’".contains(cue.text.first!), "cue opens with a closing mark: \(cue.text)")
            }
        }
    }

    @Test("B42 word-timed cues keep every word, in order, inside the budget")
    func wordTimedCues() {
        Property.check("export-timed-cues", maxSize: 60) { r, size in
            var cursor = 0.0
            let words: [TimedWord] = r.array(count: 1...max(2, size)) { r in
                cursor += r.element(of: [0.0, 0.1, 0.1, 0.7, 2.0])
                defer { cursor += 0.3 }
                return TimedWord(start: cursor, end: cursor + 0.3, text: " " + r.element(of: ["Hello", "world.", "yes,", "ok", "longer-token-here", "x?", "日本語"]))
            }
            let seg = Segment(i: 0, t0: 0, t1: cursor, text: "", loc: "en", words: words)
            let maxChars = r.int(in: 12...84)
            let cues = Export.cues(from: seg, maxChars: maxChars)
            try require(cues.map(\.text).joined().filter { !$0.isWhitespace } == words.map(\.text).joined().filter { !$0.isWhitespace }, "words changed")
            for cue in cues {
                try require(cue.text.count <= maxChars || !cue.text.contains(" "), "cue over budget: \(cue.text)")
            }
            for (a, b) in zip(cues, cues.dropFirst()) { try require(b.t0 >= a.t0, "timed cues run backwards") }
        }
    }

    // MARK: - B43: readability floor

    @Test("B43 the readability floor is monotone, never overlaps, and is a no-op on readable cues")
    func readabilityFloor() {
        Property.check("export-floor", maxSize: 30) { r, size in
            var cursor = r.double(in: 0...5)
            let cues: [(t0: Double, t1: Double, text: String)] = r.array(count: 1...max(1, size / 3)) { r in
                cursor += r.double(in: 0...3)
                let t0 = cursor
                cursor += r.double(in: 0...4)
                return (t0, cursor, r.words(from: ["hi", "hello", "everyone", "today"], count: 1...12))
            }
            let limit: Double? = r.bool(0.5) ? cues[0].t0 + r.double(in: 0...80) : nil
            let out = Export.applyReadabilityFloor(cues, limit: limit)
            try require(out.count == cues.count && zip(out, cues).allSatisfy { $0.text == $1.text }, "texts changed")
            var previousEnd = -Double.infinity
            for (o, c) in zip(out, cues) {
                try require(o.t0 >= c.t0, "cue moved earlier")
                try require(o.t1 > o.t0, "empty cue")
                try require(o.t0 >= previousEnd, "overlap: \(o.t0) < \(previousEnd)")
                previousEnd = o.t1
            }
            // already readable and spaced: untouched
            let spaced = cues.enumerated().map { (index, cue) in (t0: Double(index) * 100, t1: Double(index) * 100 + 50, text: cue.text) }
            let kept = Export.applyReadabilityFloor(spaced, limit: nil)
            try require(zip(kept, spaced).allSatisfy { $0.t0 == $1.t0 && $0.t1 == $1.t1 }, "readable cues were changed")
        }
    }

    @Test("B43 the floor is idempotent")
    func floorIsIdempotent() {
        Property.check("export-floor-idempotent", maxSize: 30) { r, size in
            var cursor = r.double(in: 0...5)
            let cues: [(t0: Double, t1: Double, text: String)] = r.array(count: 1...max(1, size / 3)) { r in
                let t0 = cursor + r.double(in: 0...2)
                cursor = t0 + r.double(in: 0...3)
                return (t0, cursor, r.words(from: ["hi", "hello", "everyone", "today"], count: 1...20))
            }
            let limit: Double? = r.bool(0.5) ? cues[0].t0 + r.double(in: 0...80) : nil
            let once = Export.applyReadabilityFloor(cues, limit: limit)
            let twice = Export.applyReadabilityFloor(once, limit: limit)
            try require(zip(once, twice).allSatisfy { $0.t0 == $1.t0 && $0.t1 == $1.t1 },
                        "floor changed its own output: \(once.map { ($0.t0, $0.t1) }) -> \(twice.map { ($0.t0, $0.t1) })")
        }
    }

    // MARK: - B45: bulk export

    @Test("B45 bulk export writes one uniquely named, locale-independent file per session")
    func bulkExportFileNames() async throws {
        try await TranscriptTestLibrary.withTemporaryDirectory { library in
            let out = library.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            var sessions: [SessionRef] = []
            var r = SeededRandom(seed: 45)
            for index in 0..<24 {
                // several sessions share one second, others straddle midnight and DST changes
                let started = Date(timeIntervalSince1970: 1_761_000_000 + Double(r.element(of: [0, 0, 0, 3600, 86_400, 7 * 86_400, 190 * 86_400])))
                let segment = Segment(i: 0, t0: 0, t1: 2, text: "line \(index)", loc: "en")
                sessions.append(try TranscriptStore.saveSession([segment], locale: "en", translateTo: nil, startedAt: started, in: library))
            }
            for format in ["srt", "vtt", "md", "txt"] {
                let result = Export.writeLibrary(sessions, format: format, to: out)
                #expect(result.written == sessions.count && result.failed == 0)
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: out.path)
            #expect(Set(names).count == names.count && names.count == sessions.count * 4)
            for name in names {
                #expect(name.range(of: #"^Syllivra-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4}-[0-9T-]+\.(srt|vtt|md|txt)$"#, options: .regularExpression) != nil, "\(name)")
            }
        }
    }
}
