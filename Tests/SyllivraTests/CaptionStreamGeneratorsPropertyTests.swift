import Foundation
import Testing

@testable import Syllivra

/// Generators for cumulative recogniser streams. Nemotron's cumulative text is
/// append-only, so a stream is a sequence of growing prefixes of one transcript
/// cut at random Character boundaries, with repeated identical callbacks and,
/// as non-Nemotron robustness, occasional stale shorter callbacks.
enum CaptionGen {
    static let english = ["we", "need", "to", "go", "good", "news", "the", "year", "people", "came",
                          "ship", "this", "today", "and", "then", "review", "schedule", "meeting",
                          "Version", "is", "out", "army", "Miller", "said", "hello", "world", "again",
                          "Please", "check", "invoice", "There", "It", "It's", "we'll", "nothing"]
    static let german = ["Ich", "denke", "über", "Größe", "Straße", "Bücher", "müssen", "heute",
                         "nicht", "schön", "Zug", "fährt", "Rechnung", "nochmal", "wollten", "Budget"]
    static let french = ["déjà", "garçon", "très", "élève", "naïve", "e\u{301}cole", "ça", "Noël"]
    static let spanish = ["¿Qué", "mañana", "¡Hola", "niño", "señor", "año", "pequeño"]
    static let chinese = ["这是", "中文", "测试", "会议", "明天", "我们", "继续", "讨论", "是不是", "不是"]
    static let kana = ["これは", "テスト", "です", "ひらがな", "カタカナ", "ｶﾀｶﾅ", "確認"]
    static let thai = ["สวัสดี", "ครับ", "ภาษาไทย", "ขอบคุณ"]
    static let lao = ["ສະບາຍດີ", "ພາສາລາວ", "ຂອບໃຈ"]
    static let khmer = ["សួស្តី", "ភាសាខ្មែរ", "អរគុណ"]
    static let burmese = ["မင်္ဂလာပါ", "မြန်မာ", "ကျေးဇူး"]
    static let hanExtension = ["𠮷野家", "𠀀𠀁", "𡃁𡃁"]
    static let arabic = ["مرحبا", "العالم", "شكرا"]
    static let hangul = ["안녕하세요", "반갑습니다", "회의"]
    static let emoji = ["👩🏽‍💻", "🇩🇪", "👍🏻", "a\u{301}\u{302}x", "❤️"]
    /// The I16 triggers: numbers, decimals, times, initials, abbreviations, ordinals.
    static let numeric = ["2.5", "10.30", "3", "2020", "20", "U.S.", "Dr.", "Mr.", "z. B.",
                          "am 3. Mai", "Version 2.5", "1990.", "e.g.", "Mme.", "Sr.", "A.", "v2.0.1"]

    static let latinVocabularies = [english, german, french, spanish, emoji, arabic, hangul]
    static let spacelessVocabularies = [chinese, kana, thai]
    /// Scripts whose spaceless treatment changed with the unified table (I19/B01).
    static let newlySpacelessVocabularies = [lao, khmer, burmese, hanExtension]

    /// The generator's own notion of a script written without spaces (the
    /// union table), so streams do not depend on the code under test.
    static func isSpaceless(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3000...0x30FF, 0x3400...0x4DBF,
             0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x323AF:
            return true
        default:
            return false
        }
    }

    static func isSpaceless(_ word: String) -> Bool { word.first.map(isSpaceless) ?? false }

    /// One sentence from one or two vocabularies, with a script-appropriate end.
    static func sentence(_ r: inout SeededRandom, vocabularies: [[String]], numeric: Bool) -> String {
        let first = r.element(of: vocabularies)
        let second = r.bool(0.3) ? r.element(of: vocabularies) : first
        var words: [String] = []
        for _ in 0..<r.int(in: 1...12) {
            if numeric, r.bool(0.15) { words.append(r.element(of: Self.numeric)); continue }
            words.append(r.element(of: r.bool() ? first : second))
        }
        var text = ""
        for word in words {
            if let last = text.last, !(isSpaceless(last) && isSpaceless(word)) {
                text += " "
            }
            text += word
        }
        let spacelessEnd = text.last.map { isSpaceless($0) } ?? false
        let ends = spacelessEnd ? ["。", "！", "？", "…", "", "、"] : [".", "!", "?", "…", "", ","]
        return text + r.element(of: ends)
    }

    static func transcript(_ r: inout SeededRandom, size: Int,
                           vocabularies: [[String]], numeric: Bool) -> String {
        var text = ""
        for _ in 0..<r.int(in: 1...max(1, 1 + size / 3)) {
            let next = sentence(&r, vocabularies: vocabularies, numeric: numeric)
            if let last = text.last, let first = next.first {
                let tight = (isSpaceless(last) || "。！？…、".contains(last)) && isSpaceless(first)
                if !tight || r.bool(0.2) { text += r.bool(0.9) ? " " : "  " }
            }
            text += next
        }
        return text
    }

    struct Step {
        let text: String
        let now: Date
    }

    /// Growing prefixes of `transcript` (Character or Unicode-scalar boundaries),
    /// with repeats and, when `staleProbability > 0`, stale shorter callbacks.
    static func stream(_ r: inout SeededRandom, of transcript: String, start: Date,
                       scalarBoundaries: Bool = false,
                       repeatProbability: Double = 0.15,
                       staleProbability: Double = 0) -> [Step] {
        let units: [String] = scalarBoundaries
            ? transcript.unicodeScalars.map { String($0) }
            : transcript.map { String($0) }
        var steps: [Step] = []
        var now = start
        var cut = 0
        var emitted: [Int] = []
        func advance() {
            now = now.addingTimeInterval(r.bool(0.85) ? r.element(of: [1.12, 2.24]) : r.double(in: 0.02...5))
        }
        while cut < units.count {
            cut = min(units.count, cut + r.int(in: 1...24))
            advance()
            steps.append(Step(text: units[..<cut].joined(), now: now))
            emitted.append(cut)
            if r.bool(repeatProbability) {
                for _ in 0..<r.int(in: 1...4) {
                    advance()
                    steps.append(Step(text: units[..<cut].joined(), now: now))
                }
            }
            if staleProbability > 0, r.bool(staleProbability), emitted.count > 1 {
                advance()
                let stale = emitted[r.int(in: 0...(emitted.count - 2))]
                steps.append(Step(text: units[..<stale].joined(), now: now))
            }
        }
        return steps
    }

    static func stripped(_ text: String) -> [UInt32] {
        text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(\.value)
    }
}

/// Every final and volatile output of one replay, plus the final flush.
struct CaptionReplay {
    var outputs: [CaptionTranscriptReconciler.Output] = []
    var flushed: String?
    var finals: [String] { outputs.compactMap(\.finalText) + (flushed.map { [$0] } ?? []) }

    static func run(_ steps: [CaptionGen.Step], full: String, start: Date,
                    configuration: CaptionTranscriptReconciler.Configuration = .init(),
                    check: ((CaptionTranscriptReconciler, CaptionTranscriptReconciler.Output) throws -> Void)? = nil) rethrows -> CaptionReplay {
        var reconciler = CaptionTranscriptReconciler(configuration: configuration, now: start)
        var replay = CaptionReplay()
        for step in steps {
            let output = reconciler.update(cumulativeText: step.text, now: step.now)
            try check?(reconciler, output)
            replay.outputs.append(output)
        }
        replay.flushed = reconciler.flush(cumulativeText: full).finalText
        return replay
    }
}
