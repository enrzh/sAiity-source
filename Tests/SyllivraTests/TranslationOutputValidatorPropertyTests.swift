import Foundation
import Testing

@testable import Syllivra

/// Property tests for `TranslationOutputValidator`: what `sanitize` strips,
/// that it is a fixed point, and what `preservesNumericFacts` accepts and rejects.
struct TranslationOutputValidatorPropertyTests {

    static let fragments = [
        "<think>", "</think>", "<th", "ink>", "<text>", "</text>", "<USER-INPUT>", "</USER-INPUT>",
        "Translation:", "Übersetzung:", "output: ", "Output:", "Hello:", "10:30", "Note: ",
        "\"", "\"", "„", "“", "”", "«", " ", "  ", "\t", "\n", "\n\n", "word", "Yes,", "he said", "日本語", "x", "5 units", "。",
    ]

    static func noise(_ r: inout SeededRandom, size: Int) -> String {
        (0..<r.int(in: 0...(size + 3))).map { _ in r.element(of: fragments) }.joined(separator: r.bool(0.5) ? "" : " ")
    }

    static let plainWords = ["The", "meeting", "starts", "tomorrow", "morning", "and", "we", "agree", "日本語", "ありがとう", "Hallo", "Welt", "units"]

    static func plain(_ r: inout SeededRandom, count: ClosedRange<Int> = 1...6) -> String {
        r.words(from: plainWords, count: count)
    }

    // MARK: - I40: wrappers

    @Test("I40 stripping wrappers is a fixed point for any reply and any source")
    func stripIsIdempotent() {
        Property.check("validator-strip-idempotent", maxSize: 30) { r, size in
            let raw = Self.noise(&r, size: size), input = Self.noise(&r, size: size / 3)
            let once = TranslationOutputValidator.stripWrappers(raw, input: input)
            let twice = TranslationOutputValidator.stripWrappers(once, input: input)
            try require(once == twice, "\(raw.debugDescription) -> \(once.debugDescription) -> \(twice.debugDescription)")
        }
    }

    @Test("I40 balanced quotes inside a reply are text; one pair around the whole reply is a wrapper")
    func quotes() {
        Property.check("validator-quotes", maxSize: 20) { r, _ in
            let a = Self.plain(&r), b = Self.plain(&r), who = r.element(of: ["he said", "she asked", "sie sagte"])
            let inner = "\"\(a),\" \(who), \"\(b).\""
            try require(TranslationOutputValidator.stripWrappers(inner, input: "Ja, sagte er, geh.") == inner, "inner quotes were stripped from \(inner)")
            try require(TranslationOutputValidator.stripWrappers("  " + inner + "\n", input: "x") == inner, "surrounding whitespace")
            let wrapped = r.element(of: [("\"", "\""), ("„", "“")])
            let pair = wrapped.0 + a + wrapped.1
            try require(TranslationOutputValidator.stripWrappers(pair, input: "Hallo Welt") == a, "pair not stripped: \(pair)")
            try require(TranslationOutputValidator.stripWrappers(pair, input: "\"Hallo Welt\"") == pair, "quoted source lost its quotes")
            try require(TranslationOutputValidator.stripWrappers(pair, input: "„Hallo Welt“") == pair, "quoted source lost its quotes (German)")
            let doubled = "\"" + pair
            let result = TranslationOutputValidator.stripWrappers(doubled + "\"", input: "x")
            try require(result == TranslationOutputValidator.stripWrappers(result, input: "x"), "double wrap not stable")
        }
    }

    @Test("I40 only a label the model added is stripped, never one the source itself starts with")
    func labels() {
        Property.check("validator-labels", maxSize: 20) { r, _ in
            let body = Self.plain(&r)
            let label = r.element(of: ["Translation:", "translation :", "Übersetzung:", "OUTPUT:", "Output：", "output:"])
            let space = r.element(of: [" ", "  ", "\n", ""])
            let stripped = TranslationOutputValidator.stripWrappers(label + space + body, input: "Hallo Welt")
            try require(stripped == body.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression), "label kept: \(stripped.debugDescription)")
            // the source has a label of its own at the same position: the reply's label is its translation
            let sourceLabel = r.element(of: ["Leistung:", "Ergebnis: ", "Output:", "Résultat :"])
            let kept = label + " " + body
            try require(TranslationOutputValidator.stripWrappers(kept, input: sourceLabel + " 5 Einheiten") == kept.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression),
                        "label of a labelled source was stripped: \(kept)")
            // the model's own label in front of a translated label goes, the translated one stays
            let both = "Translation: " + label + " " + body
            try require(TranslationOutputValidator.stripWrappers(both, input: sourceLabel + " 5 Einheiten").hasPrefix(label.prefix(3)) == true, "chatter before a label")
        }
    }

    @Test("I40 the reported examples: inner quotes and a translated label survive sanitize")
    func reportedExamples() {
        guard case .ok(let quoted) = TranslationOutputValidator.sanitize("\"Yes,\" he said, \"go.\"", input: "Ja, sagte er, geh.", target: "en", source: "de") else {
            Issue.record("quoted dialogue rejected"); return
        }
        #expect(quoted == "\"Yes,\" he said, \"go.\"")
        guard case .ok(let labelled) = TranslationOutputValidator.sanitize("Output: 5 units", input: "Leistung: 5 Einheiten", target: "en", source: "de") else {
            Issue.record("labelled translation rejected"); return
        }
        #expect(labelled == "Output: 5 units")
        guard case .ok(let chatter) = TranslationOutputValidator.sanitize("Translation: \"Good morning\"", input: "Guten Morgen", target: "en", source: "de") else {
            Issue.record("chatter rejected"); return
        }
        #expect(chatter == "Good morning")
    }

    @Test("I40/B34 an accepted reply is a fixed point of sanitize, and accepted output is never empty or out of ratio")
    func sanitizeIsIdempotent() {
        var accepted = 0, total = 0
        Property.check("validator-sanitize-idempotent", maxSize: 30) { r, size in
            let pair = r.element(of: TranslationPropertyTests.pending)
            let wrappers = ["", "\"", "„", "<think>reasoning</think>", "Translation: ", "Output: ", "<text>", "\n", "  ", "<th<text>ink>", "<think>unfinished"]
            var raw = pair.output
            for _ in 0..<r.int(in: 0...3) {
                let w = r.element(of: wrappers)
                raw = r.bool(0.5) ? w + raw : raw + (w == "\"" ? "\"" : w == "„" ? "“" : w == "<text>" ? "</text>" : "")
                if w == "\"" || w == "„" { raw = (w == "\"" ? "\"" : "„") + raw + (w == "\"" ? "\"" : "“") }
            }
            if r.bool(0.2) { raw = Self.noise(&r, size: size) }
            let target = r.bool(0.9) ? "en" : r.element(of: ["de", "zh-Hans", "zh-Hant", "ja"])
            total += 1
            let verdict = TranslationOutputValidator.sanitize(raw, input: pair.source, target: target, source: pair.language)
            guard case .ok(let text) = verdict else { return }
            accepted += 1
            try require(!text.isEmpty && text != "...", "empty accepted")
            let ratio = Double(text.count) / Double(max(pair.source.count, 1))
            try require(ratio >= 0.05 && ratio < 5, "ratio \(ratio)")
            guard case .ok(let again) = TranslationOutputValidator.sanitize(text, input: pair.source, target: target, source: pair.language), again == text else {
                throw PropertyFailure("sanitize(\(text.debugDescription)) is not .ok(same) after \(raw.debugDescription)")
            }
        }
        #expect(accepted * 5 >= total, "too few accepted replies (\(accepted) of \(total)) to say anything")
    }

    @Test("I40 Chinese script targets convert to a fixed point as well")
    func chineseTargetsAreStable() {
        let accepted = Counter()
        defer { #expect(accepted.value > 0, "no Chinese reply was ever accepted, the test checked nothing") }
        Property.check("validator-chinese", maxSize: 20) { r, _ in
            let sentence = r.element(of: ["我们明天上午九点在办公室开会。", "我們明天上午九點在辦公室開會。", "请在星期五之前发送报告。", "會議將於明天早上開始。"])
            let raw = r.element(of: ["", "\"", "「"]) + sentence + r.element(of: ["", "\"", "」"])
            let target = r.element(of: ["zh-Hans", "zh-Hant", "zh"])
            if case .ok(let text) = TranslationOutputValidator.sanitize(raw, input: "We are meeting tomorrow at nine o'clock.", target: target, source: "en") {
                accepted.value += 1
                guard case .ok(let again) = TranslationOutputValidator.sanitize(text, input: "We are meeting tomorrow at nine o'clock.", target: target, source: "en"), again == text else {
                    throw PropertyFailure("not stable: \(text)")
                }
            }
        }
    }

    final class Counter: @unchecked Sendable { var value = 0 }

    // MARK: - I41

    static func facts(_ input: String, _ output: String) -> Bool {
        TranslationOutputValidator.preservesNumericFacts(input, in: output, sourceLanguage: "en", outputLanguage: "de")
    }

    @Test("I41 ranges written with any dash, and clock times written with : or ., keep their numbers")
    func correctTranslationsPass() {
        Property.check("validator-numbers-accept", maxSize: 20) { r, _ in
            let a = r.int(in: 1...999), b = a + r.int(in: 1...999)
            let rangeIn = r.element(of: ["between \(a) - \(b) people", "between \(a) -\(b) people", "\(a)-\(b) people", "\(a) – \(b) people", "\(a)–\(b) people", "\(a) — \(b) people"])
            let rangeOut = r.element(of: ["zwischen \(a) und \(b) Personen", "\(a) bis \(b) Personen", "\(a) - \(b) Personen", "\(a)–\(b) Personen", "\(a) -\(b) Personen"])
            try require(Self.facts(rangeIn, rangeOut), "range: \(rangeIn) -> \(rangeOut)")
            let h = r.int(in: 0...23), m = r.int(in: 0...59)
            let hh = r.bool() ? String(h) : String(format: "%02d", h), mm = String(format: "%02d", m)
            let times = ["\(hh):\(mm)", "\(hh).\(mm)"]
            let timeIn = r.element(of: ["at \(times[0])", "at \(times[1])", "bis \(times[1]) Uhr", "\(times[0]) AM"])
            let timeOut = r.element(of: ["um \(times[0]) Uhr", "um \(times[1]) Uhr", "at \(times[0])", "\(times[1])"])
            try require(Self.facts(timeIn, timeOut), "time: \(timeIn) -> \(timeOut)")
            // a time next to other numbers
            try require(Self.facts("\(a) people at \(times[0]) on \(b) floors", "\(a) Personen um \(times[1]) Uhr auf \(b) Etagen"), "time among numbers: \(a) people at \(times[0]) on \(b) floors -> \(a) Personen um \(times[1]) Uhr auf \(b) Etagen")
            // a spoken "10 Uhr 30" for "10:30" keeps passing as before
            try require(Self.facts("at \(h):\(mm)", "um \(h) Uhr \(mm)"), "10 Uhr 30")
        }
    }

    @Test("I41 a changed digit, currency, sign, multiplicity or ISO date order is still rejected")
    func incorrectTranslationsFail() {
        func changed(_ n: String, _ r: inout SeededRandom) -> String {
            var chars = Array(n)
            let positions = chars.indices.filter { chars[$0].isNumber }
            let p = r.element(of: positions)
            let old = chars[p].wholeNumberValue!
            let new = (old + r.int(in: 1...9)) % 10
            chars[p] = Character(String(new))
            return String(chars)
        }
        Property.check("validator-numbers-reject", maxSize: 20) { r, _ in
            let a = r.int(in: 10...999), b = a + r.int(in: 1...999)
            let h = r.int(in: 0...23), m = r.int(in: 0...59)
            let time = String(format: "%d:%02d", h, m)
            let number = r.element(of: ["\(a)", "\(a).\(r.int(in: 10...99))", time, "\(a) -\(b)", "\(a) - \(b)"])
            let wrong = changed(number, &r)
            let sourceTemplate = r.element(of: ["pay \(number) EUR now", "\(number) people came", "at \(number)", "between \(number) apples"])
            let outTemplate = sourceTemplate.replacingOccurrences(of: number, with: wrong)
            try require(!Self.facts(sourceTemplate, outTemplate), "digit changed but accepted: \(sourceTemplate) -> \(outTemplate)")
            try require(!Self.facts("pay \(a) EUR", "zahle \(a) USD"), "currency changed")
            try require(!Self.facts("pay €\(a)", "zahle $\(a)"), "currency symbol changed")
            try require(Self.facts("pay \(a) EUR", "zahle \(a) EUR") && Self.facts("pay €\(a)", "zahle \(a) €"), "currency kept")
            try require(!Self.facts("it was -\(a) degrees", "es waren \(a) Grad"), "sign dropped")
            try require(!Self.facts("\(a) and \(a) apples", "\(a) Äpfel"), "multiplicity changed")
            try require(!Self.facts("\(a) apples", "\(a) und \(a) Äpfel"), "multiplicity invented")
            let day = r.int(in: 13...28), month = r.int(in: 1...12)
            let iso = String(format: "2026-%02d-%02d", month, day), reordered = String(format: "2026-%02d-%02d", day, month)
            if day != month, day <= 12 || month <= 12 {
                try require(!Self.facts("on \(iso)", "am \(reordered)") || iso == reordered, "ISO date reordered")
            }
            try require(Self.facts("on \(iso)", "am \(iso)"), "same ISO date rejected")
            // two clock-shaped numbers may not trade digits
            let hh = r.int(in: 1...12), mm = r.int(in: 10...59), whole = r.int(in: 1...9), cents = r.int(in: 10...59)
            let clock = String(format: "%d:%02d", hh, mm), price = String(format: "%d.%02d", whole, cents)
            try require(Self.facts("at \(clock) for \(price) EUR", "um \(clock) Uhr für \(price) EUR"), "same clock and price rejected")
            try require(Self.facts("at \(clock) for \(price) EUR", "um \(String(format: "%d.%02d", hh, mm)) Uhr für \(price) EUR"), "dotted clock rejected")
            if whole != hh || cents != mm {
                let crossedTime = String(format: "%d.%02d", whole, mm), crossedPrice = String(format: "%d.%02d", hh, cents)
                if (crossedTime, crossedPrice) != (String(format: "%d.%02d", hh, mm), price) {
                    try require(!Self.facts("at \(clock) for \(price) EUR", "um \(crossedTime) Uhr für \(crossedPrice) EUR"),
                                "hours and minutes traded between a clock and a price: \(clock), \(price) -> \(crossedTime), \(crossedPrice)")
                }
            }
        }
    }

    @Test("B34 a text always preserves its own numeric facts")
    func numbersAreReflexive() {
        let pieces = ["5", "-5", "10 -20", "3.50", "1,234.56", "1.234,56", "10:30", "10.30", "2026-12-09", "EUR 5", "€7", "٣٤", "+12", "−4", "words", "3 - 4", "0.5", "1'000"]
        Property.check("validator-numbers-reflexive", maxSize: 20) { r, size in
            let text = (0..<r.int(in: 0...(size / 2 + 2))).map { _ in r.element(of: pieces) }.joined(separator: r.element(of: [" ", " and ", ", "]))
            try require(TranslationOutputValidator.preservesNumericFacts(text, in: text), "\(text.debugDescription) rejected itself")
            try require(Self.facts(text, text), "\(text.debugDescription) rejected itself (en/de)")
        }
    }
}
