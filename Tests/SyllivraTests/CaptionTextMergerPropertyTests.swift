import Foundation
import Testing

@testable import Syllivra

@Suite("Caption text merger properties")
struct CaptionTextMergerPropertyTests {
    private static let vocabularies = CaptionGen.latinVocabularies + CaptionGen.spacelessVocabularies
        + CaptionGen.newlySpacelessVocabularies + [CaptionGen.numeric]

    /// A clause as the reconciler emits it, plus stray whitespace and punctuation.
    private static func part(_ r: inout SeededRandom) -> String {
        var text = r.words(from: r.element(of: vocabularies), count: 0...5)
        if r.bool(0.3) { text = r.element(of: ["(", "「", "[", ""]) + text }
        if r.bool(0.3) { text += r.element(of: [".", ",", "。", "、", ")", "」", "%", "!", "…"]) }
        if r.bool(0.3) { text = r.element(of: [" ", "\n", "\t ", "  "]) + text }
        if r.bool(0.3) { text += r.element(of: [" ", "\n", "  "]) }
        if r.bool(0.1) { text = r.element(of: ["", " ", "\n\t"]) }
        return text
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    @Test("B05 concatenate keeps every character and inserts only the script's separator")
    func b05Concatenate() {
        Property.check("B05 concatenate") { r, _ in
            let a = Self.part(&r), b = Self.part(&r)
            let result = CaptionTextMerger.concatenate(a, b)
            try require(CaptionGen.stripped(result) == CaptionGen.stripped(a) + CaptionGen.stripped(b),
                        "lost text: \(a.debugDescription) + \(b.debugDescription) = \(result.debugDescription)")
            try require(!result.contains("  "), "double space in \(result.debugDescription)")
            try require(result == result.trimmingCharacters(in: .whitespacesAndNewlines),
                        "untrimmed \(result.debugDescription)")
            let na = Self.normalized(a), nb = Self.normalized(b)
            guard let l = na.last, let f = nb.first else {
                try require(result == na + nb, "empty side")
                return
            }
            let tight = ".,!?;:%)]}，。！？、；：…".contains(f) || "([{「『".contains(l)
                || (CaptionGen.isSpaceless(l) && CaptionGen.isSpaceless(f))
            try require(result == na + (tight ? "" : " ") + nb,
                        "separator: \(na.debugDescription) | \(nb.debugDescription) -> \(result.debugDescription)")
        }
    }

    @Test("B05 separator table: spaceless pairs tight, Latin and Han/Latin one space")
    func b05SeparatorTable() {
        #expect(CaptionTextMerger.separator(after: "你", before: "好") == "")
        #expect(CaptionTextMerger.separator(after: "ສ", before: "ະ") == "")
        #expect(CaptionTextMerger.separator(after: "a", before: "b") == " ")
        #expect(CaptionTextMerger.separator(after: "你", before: "a") == " ")
        #expect(CaptionTextMerger.separator(after: "a", before: "。") == "")
        #expect(CaptionTextMerger.separator(after: "(", before: "a") == "")
        #expect(CaptionTextMerger.separator(after: "안", before: "녕") == " ")
    }

    /// I09: the parts are disjoint reconciler slices, so join must be the
    /// lossless left fold of `concatenate` — no overlap is ever removed.
    @Test("B06 join is the lossless fold of concatenate (I09)")
    func b06JoinIsLossless() {
        Property.check("B06 join lossless") { r, _ in
            let parts = r.array(count: 0...6) { Self.part(&$0) }
            let joined = CaptionTextMerger.join(parts)
            try require(CaptionGen.stripped(joined) == parts.flatMap(CaptionGen.stripped),
                        "join lost text: \(parts) -> \(joined.debugDescription)")
            try require(joined == parts.reduce("") { CaptionTextMerger.concatenate($0, $1) },
                        "join differs from the concatenate fold for \(parts)")
            if let x = parts.first, !Self.normalized(x).isEmpty {
                try require(CaptionGen.stripped(CaptionTextMerger.join([x, x])) == CaptionGen.stripped(x + x),
                            "repetition removed in \(x.debugDescription)")
            }
        }
    }

    /// Exhaustive over all pairs from a 23-word alphabet that contains words
    /// sharing ≥ 2-character prefixes and suffixes (the I09 triggers).
    @Test("B06 join keeps every overlap-shaped pair (exhaustive, 23 × 23 words)")
    func b06ExhaustivePairs() {
        let words = ["go", "good", "ego", "2020", "20", "20 people", "the year 2020", "是不是", "不是",
                     "是", "ein", "einen", "hello world", "world again", "abab", "ab", "ba", "aa", "a",
                     "ສະບາຍ", "ບາຍດີ", "e\u{301}e\u{301}", "e\u{301}"]
        var failures: [String] = []
        for a in words { for b in words {
            let joined = CaptionTextMerger.join([a, b])
            if CaptionGen.stripped(joined) != CaptionGen.stripped(a) + CaptionGen.stripped(b) {
                failures.append("\(a)+\(b)=\(joined)")
            }
        } }
        #expect(failures.isEmpty, "\(failures.count) lossy pairs, e.g. \(failures.prefix(5))")
    }
}
