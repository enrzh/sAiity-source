import Foundation
import NaturalLanguage

// MARK: - Caption cleanup
//
// What the recogniser hears is not always what a reader wants: hesitations
// ("uh", "ähm", "嗯") take up a line of a four-line bubble and reach the
// translator as words, and names and terms come out in the recogniser's own
// spelling. Both are fixed here, on the text alone, after clauses are joined
// and before the bubble, the translator, VoiceOver and the transcript see it.
//
// Pure and cheap: it runs on every partial revision. The compiled rules are
// cached against the stored setting, so the hot path does no parsing.

enum CaptionCleanup {
    /// One "heard → shown" rule.
    struct Correction: Equatable, Sendable {
        let heard: String
        let shown: String
    }

    /// The settings it reads, resolved.
    struct Rules: Sendable {
        var removeFillers: Bool
        var corrections: [Correction]
    }

    // MARK: Parsing

    static let arrows = ["→", "=>", "->"]

    /// One rule per line, "heard → shown" (also `->` or `=>`). Blank lines,
    /// lines starting with `#` and lines without an arrow are skipped; so is a
    /// rule whose sides are equal. A later rule for the same heard text wins.
    static func parse(_ text: String) -> [Correction] {
        var byHeard: [String: Int] = [:]
        var result: [Correction] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let arrow = arrows.compactMap({ line.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound })
            else { continue }
            let heard = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
            let shown = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !heard.isEmpty, heard != shown else { continue }
            let key = heard.lowercased()
            let rule = Correction(heard: heard, shown: shown)
            if let index = byHeard[key] { result[index] = rule } else {
                byHeard[key] = result.count
                result.append(rule)
            }
        }
        return result
    }

    // MARK: Applying

    /// `text` with the current preferences applied.
    static func apply(_ text: String, preferences: Preferences = .shared) -> String {
        guard !text.isEmpty else { return text }
        let removeFillers = preferences.captionRemoveFillers
        let source = preferences.captionCorrections
        guard removeFillers || !source.isEmpty else { return text }
        return compiled(for: source).apply(text, removeFillers: removeFillers)
    }

    /// `text` with `rules` applied.
    static func apply(_ text: String, rules: Rules) -> String {
        guard !text.isEmpty else { return text }
        return Compiled(rules.corrections).apply(text, removeFillers: rules.removeFillers)
    }

    // MARK: Fillers

    /// Hesitations that are not words in any language the app captions, so
    /// they go wherever they stand. Each may be stretched ("uhhh", "ähmm").
    private static let fillerPattern =
        #"(?i)(?<![\p{L}\p{N}'’\-])(?:u+h+m*|u+m{2,}|e+r+m+|ä+h+m*|ö+h+m*|e+u+h+|e+h+m+|h+m{2,}|m+h+m+)(?![\p{L}\p{N}'’\-])"#
    /// "um" is a German preposition ("um neun Uhr"): only a filler before a
    /// pause mark, at the very end, or in English.
    private static let umPattern = #"(?i)(?<![\p{L}\p{N}'’\-])um(?![\p{L}\p{N}'’\-])"#
    /// Chinese and Japanese hesitations. "那个" and "あの" are also words
    /// ("that"), so only the stretched or stand-alone forms count.
    private static let cjkFillerPattern = #"(?:嗯+|呃+|えーと|えっと|えーっと|あのー+|えー+)"#
    /// What a removed filler leaves behind.
    private static let trailingPause = #"^[\s,，、…]*(?:\.{2,3})?[\s,，、]*"#

    private static let filler = try? NSRegularExpression(pattern: fillerPattern)
    private static let um = try? NSRegularExpression(pattern: umPattern)
    private static let cjkFiller = try? NSRegularExpression(pattern: cjkFillerPattern)
    private static let pauseAfter = try? NSRegularExpression(pattern: trailingPause)

    static func removingFillers(_ text: String) -> String {
        var ranges: [NSRange] = []
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        for regex in [filler, cjkFiller].compactMap({ $0 }) {
            ranges += regex.matches(in: text, range: whole).map(\.range)
        }
        if let um {
            let matches = um.matches(in: text, range: whole)
            if !matches.isEmpty {
                let english = isEnglish(text)
                for match in matches where english || pausesAfter(ns, match.range) {
                    ranges.append(match.range)
                }
            }
        }
        guard !ranges.isEmpty else { return text }
        let startsUpper = text.first?.isUppercase ?? false
        var result = ""
        var cursor = 0
        var removedAtStart = false
        for range in ranges.sorted(by: { $0.location < $1.location }) where range.location >= cursor {
            result += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
            if result.trimmingCharacters(in: .whitespaces).isEmpty { removedAtStart = true }
            var end = range.location + range.length
            // ...as does the pause mark after it.
            if let pauseAfter,
               let tail = pauseAfter.firstMatch(in: text, options: .anchored,
                                                range: NSRange(location: end, length: ns.length - end)) {
                end += tail.range.length
                if end < ns.length, !result.isEmpty, !(result.last?.isWhitespace ?? true),
                   !isSpaceless(ns, at: end) {
                    result += " "
                }
            }
            cursor = end
        }
        result += ns.substring(from: cursor)
        result = tidy(result)
        if removedAtStart, startsUpper, let first = result.first, first.isLowercase {
            result = first.uppercased() + result.dropFirst()
        }
        return result
    }

    private static func pausesAfter(_ ns: NSString, _ range: NSRange) -> Bool {
        let end = range.location + range.length
        guard end < ns.length else { return true }
        let next = ns.substring(from: end).first(where: { !$0.isWhitespace })
        guard let next else { return true }
        return [",", "…", "."].contains(next)
    }

    private static func isSpaceless(_ ns: NSString, at index: Int) -> Bool {
        guard index < ns.length, let character = ns.substring(from: index).first else { return false }
        return CaptionTextMerger.isSpaceless(character)
    }

    private static func isEnglish(_ text: String) -> Bool {
        guard let reading = LanguageRecognizerPool.shared.classify(text) else { return false }
        return reading.language == .english && reading.probability >= 0.6
    }

    private static let commas: Set<Character> = [",", "，", "、"]
    private static let stops: Set<Character> = [".", "!", "?", ";", ":", "。", "！", "？"]

    /// Collapses the gaps a removal leaves: runs of spaces, a space before
    /// punctuation, doubled commas, a comma before a full stop, and
    /// punctuation or space at the start.
    private static func tidy(_ text: String) -> String {
        var out = ""
        for character in text {
            if character.isWhitespace {
                if out.isEmpty || out.last?.isWhitespace == true { continue }
                out.append(" ")
                continue
            }
            let isComma = commas.contains(character)
            if isComma || stops.contains(character) {
                if out.last == " " { out.removeLast() }
                if out.isEmpty, isComma { continue }
                if let last = out.last, commas.contains(last) {
                    if isComma { continue }
                    out.removeLast()
                }
            }
            out.append(character)
        }
        while out.last == " " { out.removeLast() }
        return out
    }

    // MARK: Compiled rules

    final class Compiled: @unchecked Sendable {
        private let rules: [(regex: NSRegularExpression, template: String)]

        init(_ corrections: [Correction]) {
            // Longest first, so "Claude Code" is replaced before "Claude".
            rules = corrections.sorted { $0.heard.count > $1.heard.count }.compactMap { rule in
                let escaped = NSRegularExpression.escapedPattern(for: rule.heard)
                // Whole words where the script has words; anywhere in
                // Chinese, Japanese or Thai, which run on without spaces.
                let spaced = !rule.heard.contains(where: CaptionTextMerger.isSpaceless)
                let pattern = spaced ? #"(?<![\p{L}\p{N}])"# + escaped + #"(?![\p{L}\p{N}])"# : escaped
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                    return nil
                }
                return (regex, NSRegularExpression.escapedTemplate(for: rule.shown))
            }
        }

        func apply(_ text: String, removeFillers: Bool) -> String {
            var value = text
            for rule in rules {
                let range = NSRange(location: 0, length: (value as NSString).length)
                value = rule.regex.stringByReplacingMatches(in: value, range: range, withTemplate: rule.template)
            }
            if removeFillers { value = CaptionCleanup.removingFillers(value) }
            return value
        }
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: (source: String, compiled: Compiled)?

    private static func compiled(for source: String) -> Compiled {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cache, cache.source == source { return cache.compiled }
        let compiled = Compiled(parse(source))
        cache = (source, compiled)
        return compiled
    }
}
