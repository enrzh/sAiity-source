import Foundation
import Testing

@testable import Syllivra

/// The rolling cut never splits a number: "10:30" used to come out as
/// "10: 30" because ":" between two digits counted as a clause boundary.
@Suite("Caption numbers stay whole")
struct CaptionNumberTokenTests {
    private let t0 = Date(timeIntervalSince1970: 80_000)

    @Test("regression: \"we meet at 10:30 and then go home\" keeps 10:30 together")
    func tenThirtyIsNotSplit() throws {
        let text = "we meet at 10:30 and then go home"
        let cut = try #require(CaptionTranscriptReconciler.rollingCommitPoint(text, since: t0, now: t0, force: true))
        let head = String(text[..<cut]).trimmingCharacters(in: .whitespaces)
        let tail = String(text[cut...]).trimmingCharacters(in: .whitespaces)
        #expect(!head.hasSuffix("10:"), "cut inside the time: \(head) | \(tail)")
        #expect(CaptionTextMerger.join([head, tail]).contains("10:30"))
        #expect(!CaptionTextMerger.join([head, tail]).contains("10: 30"))
    }

    @Test("decimal, thousands and time separators are never a cut",
          arguments: ["3,5", "1,000", "2.5", "10:30", "12：45", "1，5"])
    func separatorsBetweenDigits(token: String) throws {
        for text in ["we meet at \(token) and then go home again",
                     "the total came to \(token) and then nothing else",
                     "我们今天在\(token)开始讨论这个问题然后继续工作到晚上"] {
            guard let cut = CaptionTranscriptReconciler.rollingCommitPoint(text, since: t0, now: t0, force: true) else {
                continue
            }
            let range = try #require(text.range(of: token))
            #expect(!(cut > range.lowerBound && cut < range.upperBound),
                    "\(token) split in \(text): \(text[..<cut]) | \(text[cut...])")
        }
    }

    /// "10:30", "3,5", "1,000,000", "12：45", digits only.
    private static func numberToken(_ r: inout SeededRandom) -> String {
        let digits = Array("0123456789")
        var token = r.string(from: digits, length: 1...4)
        for _ in 0..<r.int(in: 0...2) {
            token += String(r.element(of: [":", ",", ".", "：", "，"] as [Character]))
            token += r.string(from: digits, length: 1...3)
        }
        return token
    }

    @Test("forced rolling cut never lands strictly inside a number token")
    func rollingCutKeepsTokens() {
        Property.check("rolling cut keeps number tokens", maxSize: 30) { r, size in
            let spaceless = r.bool(0.3)
            let vocabulary = spaceless ? CaptionGen.chinese : CaptionGen.english
            let joiner = spaceless ? "" : " "
            var text = r.words(from: vocabulary, count: 1...max(1, size)).replacingOccurrences(of: " ", with: joiner)
            var tokens: [(Int, Int)] = []
            for _ in 0..<r.int(in: 1...3) {
                text += joiner
                let token = Self.numberToken(&r)
                tokens.append((text.count, text.count + token.count))
                text += token + joiner
                text += r.words(from: vocabulary, count: 1...max(1, size / 2)).replacingOccurrences(of: " ", with: joiner)
            }
            let since = t0.addingTimeInterval(-r.double(in: 0...8))
            guard let cut = CaptionTranscriptReconciler.rollingCommitPoint(text, since: since, now: t0,
                                                                          force: r.bool()) else { return }
            let offset = text.distance(from: text.startIndex, to: cut)
            for (start, end) in tokens {
                try require(!(offset > start && offset < end),
                            "cut at \(offset) inside \(Array(text)[start..<end]) in \(text)")
            }
        }
    }

    @Test("a reconciled stream commits finals that never end inside a number token")
    func reconcilerStreamKeepsTokens() {
        Property.check("reconciler stream keeps number tokens", maxSize: 30) { r, size in
            let spaceless = r.bool(0.3)
            let vocabulary = spaceless ? CaptionGen.chinese : CaptionGen.english
            let joiner = spaceless ? "" : " "
            var words: [String] = []
            for _ in 0..<max(6, size * 2) {
                words.append(r.bool(0.2) ? Self.numberToken(&r) : r.element(of: vocabulary))
            }
            var reconciler = CaptionTranscriptReconciler(now: t0)
            var now = t0
            for k in 1...words.count {
                let text = words.prefix(k).joined(separator: joiner)
                now = now.addingTimeInterval(r.double(in: 0.2...2.5))
                _ = reconciler.update(cumulativeText: text, now: now)
                let committed = reconciler.committedText.count
                var start = 0
                for (index, word) in words.prefix(k).enumerated() {
                    let end = start + word.count
                    if word.first.map(CaptionTranscriptReconciler.isDigit) == true {
                        try require(!(committed > start && committed < end),
                                    "committed \(reconciler.committedText) | inside \(word) of \(text)")
                    }
                    start = end + (index < k - 1 ? joiner.count : 0)
                }
            }
        }
    }
}
