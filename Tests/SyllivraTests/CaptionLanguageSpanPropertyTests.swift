import Foundation
import Testing

@testable import Syllivra

/// Structural properties only: `NLLanguageRecognizer` is deterministic, but
/// its labels are the system's business, not this module's.
@Suite("Caption language span properties")
struct CaptionLanguageSpanPropertyTests {
    private static let vocabularies = CaptionGen.latinVocabularies + CaptionGen.spacelessVocabularies
        + [CaptionGen.lao, CaptionGen.hanExtension, ["Привет", "мир"], ["नमस्ते", "दुनिया"]]

    private static func mixedText(_ r: inout SeededRandom, size: Int) -> String {
        var text = ""
        for _ in 0..<r.int(in: 1...max(1, size)) {
            text += r.words(from: r.element(of: vocabularies), count: 1...6)
            text += r.element(of: [" ", "  ", ". ", "。", "\n", "! ", ", ", "", "\t"])
        }
        if r.bool(0.2) { text = r.element(of: [" ", "\n"]) + text }
        return text
    }

    private static func isEastAsian(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            switch $0.value {
            case 0x1100...0x11FF, 0xAC00...0xD7AF, 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F,
                 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: return true
            default: return false
            }
        }
    }

    @Test("B07/B12 spans partition the text: lossless, none empty, no adjacent same language, whitespace never alone")
    func b07Partition() {
        Property.check("B07 partition", maxSize: 10) { r, size in
            let text = Self.mixedText(&r, size: size)
            let spans = CaptionLanguageSpanDetector.analyze(text, fallbackLanguage: r.element(of: [nil, "en", "de", "ja", "zh"]))
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try require(spans.isEmpty, "whitespace produced spans")
                return
            }
            try require(spans.map(\.text).joined().utf8.elementsEqual(text.utf8), "not lossless: \(spans)")
            try require(spans.allSatisfy { !$0.text.isEmpty }, "empty span")
            try require(spans.count == 1 || spans.allSatisfy { !$0.text.allSatisfy(\.isWhitespace) },
                        "whitespace-only span in \(spans)")
            for (a, b) in zip(spans, spans.dropFirst()) {
                try require(!TranslationLanguage.isSame(a.language, as: b.language ?? ""),
                            "adjacent same language \(a) \(b)")
            }
        }
    }

    @Test("B08 no span boundary inside an East Asian run")
    func b08EastAsianRuns() {
        Property.check("B08 east asian runs", maxSize: 10) { r, size in
            let text = Self.mixedText(&r, size: size)
            let spans = CaptionLanguageSpanDetector.analyze(text)
            var offset = text.startIndex
            for span in spans.dropLast() {
                offset = text.index(offset, offsetBy: span.text.count)
                guard offset > text.startIndex, offset < text.endIndex else { continue }
                let before = text[text.index(before: offset)], after = text[offset]
                if Self.isEastAsian(before) && Self.isEastAsian(after) {
                    throw PropertyFailure("boundary inside \(before)|\(after) in \(spans)")
                }
            }
        }
    }

    @Test("B09 isMixed counts distinct real base languages")
    func b09IsMixed() {
        let codes: [String?] = [nil, "", "auto", "und", "en", "en-US", "EN_gb", "de", "de-CH", "ja", "zh-Hans", "zh-Hant", "ko"]
        Property.check("B09 isMixed") { r, _ in
            let spans = r.array(count: 0...6) { r in CaptionLanguageSpan(text: "x", language: r.element(of: codes)) }
            let bases = Set(spans.compactMap { $0.language.map(TranslationLanguage.baseCode) }
                .filter { !["", "auto", "und"].contains($0) })
            try require(CaptionLanguageSpanDetector.isMixed(spans) == (bases.count > 1), "\(spans)")
        }
    }

    @Test("B10 a word repeated four or more times is one span")
    func b10Repetition() {
        Property.check("B10 repetition", maxSize: 12) { r, size in
            let word = r.element(of: CaptionGen.english + CaptionGen.german + CaptionGen.french + CaptionGen.chinese)
            let text = Array(repeating: word, count: r.int(in: 4...(4 + size))).joined(separator: " ")
            let spans = CaptionLanguageSpanDetector.analyze(text)
            try require(spans.count == 1 && spans[0].text == text, "\(text) -> \(spans)")
        }
    }
}
