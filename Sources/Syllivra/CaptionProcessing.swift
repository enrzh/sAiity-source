import Foundation
import NaturalLanguage

/// Joins disjoint recogniser slices and sentence clauses without inventing
/// spacing for scripts that do not use it. Nothing is ever deduplicated: the
/// parts are adjacent, disjoint pieces of speech.
enum CaptionTextMerger {
    /// Adjacent, disjoint speech must keep intentional repetition.
    static func concatenate(_ left: String, _ right: String) -> String {
        let lhs = normalize(left)
        let rhs = normalize(right)
        guard let last = lhs.last else { return rhs }
        guard let first = rhs.first else { return lhs }
        return lhs + separator(after: last, before: first) + rhs
    }

    /// The left fold of `concatenate`, normalizing each part once.
    static func join(_ parts: [String]) -> String {
        var result = ""
        result.reserveCapacity(parts.reduce(0) { $0 + $1.utf8.count + 1 })
        for part in parts {
            let rhs = normalize(part)
            guard let first = rhs.first else { continue }
            if let last = result.last { result += separator(after: last, before: first) }
            result += rhs
        }
        return result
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

    /// Scripts written without spaces between words: Thai, Lao, Myanmar,
    /// Khmer, CJK (with extension planes), kana and full-width forms. The one
    /// table for joining and for the reconciler's rolling cut.
    static func isSpaceless(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x0E00...0x0E7F, 0x0E80...0x0EFF, 0x1000...0x109F, 0xA9E0...0xA9FF, 0xAA60...0xAA7F,
             0x1780...0x17FF, 0x19E0...0x19FF,
             0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0x20000...0x323AF, 0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }
}

/// Audio engines do not expose reliable mid-sentence language timestamps for
/// captions. This conservative text pass only splits when two sufficiently
/// long spans have strong, different NaturalLanguage readings or clearly
/// different scripts. An uncertain span stays in the original text instead of
/// being translated with the session's dominant language.
struct CaptionLanguageSpan: Equatable, Sendable {
    let text: String
    let language: String?
}

enum CaptionLanguageSpanDetector {
    private enum Script: Hashable {
        case latin, cyrillic, arabic, devanagari, hangul, han, kana
    }

    private struct Reading {
        let language: String
        let probability: Double
    }

    /// Language detection is on the translation hot path: the target-language
    /// check and the translation call can ask about the same sentence in one
    /// turn. NSCache keeps that second NaturalLanguage pass free without
    /// retaining an unbounded meeting's worth of text.
    private final class ReadingCacheEntry: NSObject {
        let language: String?
        let probability: Double

        init(_ reading: Reading?) {
            language = reading?.language
            probability = reading?.probability ?? 0
        }

        var reading: Reading? {
            guard let language else { return nil }
            return Reading(language: language, probability: probability)
        }
    }

    private static let readingCache: NSCache<NSString, ReadingCacheEntry> = {
        let cache = NSCache<NSString, ReadingCacheEntry>()
        cache.countLimit = 256
        return cache
    }()

    private static let recognizers = LanguageRecognizerPool()

    static func analyze(_ text: String,
                        fallbackLanguage: String? = nil) -> [CaptionLanguageSpan] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        // Sentence boundaries give Han phrases local context. Do not label
        // Chinese elsewhere in the line Japanese merely because kana occurs.
        var clauses: [String] = []
        var clause = ""
        for character in text {
            clause.append(character)
            if "。！？.!?\n".contains(character) {
                clauses.append(clause)
                clause = ""
            }
        }
        if !clause.isEmpty { clauses.append(clause) }
        return coalesce(clauses.flatMap { analyzeClause($0, fallbackLanguage: fallbackLanguage) })
    }

    private static func analyzeClause(_ value: String,
                                      fallbackLanguage: String?) -> [CaptionLanguageSpan] {

        var spans: [CaptionLanguageSpan] = []
        spans.reserveCapacity(4)
        var current = ""
        current.reserveCapacity(value.count)
        var currentScript: Script?
        let eastAsian: Set<Script> = [.han, .kana, .hangul]

        func flush() {
            guard !current.isEmpty else { return }
            spans.append(contentsOf: splitScriptRun(current,
                                                    script: currentScript,
                                                    fallbackLanguage: fallbackLanguage))
            current.removeAll(keepingCapacity: true)
            currentScript = nil
        }

        for character in value {
            let next = script(for: character)
            if let next, let currentScript, next != currentScript,
               !(eastAsian.contains(next) && eastAsian.contains(currentScript)) {
                flush()
            }
            if currentScript == nil, let next { currentScript = next }
            current.append(character)
        }
        flush()

        // Short technical identifiers inside a Japanese/Korean phrase are not
        // a language switch. A real multiword Latin clause keeps its own span.
        let source = LanguageDetector.sourceLanguage(in: value, hint: fallbackLanguage)
        if ["ja", "ko"].contains(source.map(TranslationLanguage.baseCode) ?? ""),
           spans.filter({ script(for: $0.text) == .latin }).allSatisfy({
               $0.text.split(whereSeparator: { $0.isWhitespace }).count <= 2
           }) {
            return [.init(text: value, language: source)]
        }

        return coalesce(spans)
    }

    static func isMixed(_ spans: [CaptionLanguageSpan]) -> Bool {
        let languages = Set(spans.compactMap { language in
            language.language.map(TranslationLanguage.baseCode)
        }.filter { !$0.isEmpty && $0 != "auto" && $0 != "und" })
        return languages.count > 1
    }

    private static func splitScriptRun(_ text: String,
                                       script: Script?,
                                       fallbackLanguage: String?) -> [CaptionLanguageSpan] {
        guard script == .latin else {
            return [CaptionLanguageSpan(text: text,
                                        language: LanguageDetector.sourceLanguage(in: text, hint: fallbackLanguage))]
        }

        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard words.count >= 4 else {
            return [CaptionLanguageSpan(text: text,
                                        language: LanguageDetector.sourceLanguage(in: text, hint: fallbackLanguage)
                                            ?? lexicalReading(of: text)?.language)]
        }

        let pieces = splitLatin(words)
        if pieces.count > 1 {
            var start = text.startIndex
            var consumed = 0
            return pieces.map { part in
                consumed += part.text.split(whereSeparator: { $0.isWhitespace }).count
                let end = consumed < words.count ? words[consumed].startIndex : text.endIndex
                defer { start = end }
                return CaptionLanguageSpan(text: String(text[start..<end]), language: part.language)
            }
        }
        return [CaptionLanguageSpan(text: text,
                                    language: LanguageDetector.sourceLanguage(in: text, hint: fallbackLanguage)
                                        ?? lexicalReading(of: text)?.language)]
    }

    /// Candidates a run may have before the scan is allowed to subsample.
    /// Chosen so every realistic caption clause is still scanned exhaustively:
    /// a 27-word run has 24 candidates, and spoken sentences in this app's
    /// languages are well under that.
    private static let exhaustiveCandidateLimit = 24
    /// Positions between coarse samples on a longer run. Two, which is the
    /// widest stride measured to leave the boundary decision unchanged; see the
    /// note at the scan itself.
    private static let scanStride = 2

    private static func splitLatin(_ words: [Substring]) -> [(text: String, language: String?)] {
        // Repetition length can change a classifier's guess; it cannot create
        // a language boundary between identical lexical tokens.
        let firstWord = words.first?.lowercased()
        guard words.count >= 4, !words.dropFirst().allSatisfy({ $0.lowercased() == firstWord }) else {
            let text = words.map(String.init).joined(separator: " ")
            return [(text, reading(of: text)?.language)]
        }

        // Character offsets, so a candidate can be length-checked before either
        // side is built. The loop below runs once per word, and building both
        // halves for every one of them was most of this function's cost — the
        // strings it produced were thrown away by the very next line whenever
        // the 8-character minimum was not met, which is the common case.
        var offsets = [Int](repeating: 0, count: words.count + 1)
        for (index, word) in words.enumerated() {
            offsets[index + 1] = offsets[index] + word.count + 1  // +1 for the joining space
        }
        func characters(in range: Range<Int>) -> Int {
            offsets[range.upperBound] - offsets[range.lowerBound] - 1
        }

        var candidates: [(index: Int, score: Double, left: Reading, right: Reading)] = []
        /// A settled answer, so a coarse pass can stop without looking further.
        var settled = false
        func consider(_ index: Int) {
            guard !settled else { return }
            // Neither half may be shorter than 8 characters, so a split that
            // cannot satisfy that is never worth building — or recognising.
            guard characters(in: 0..<index) >= 8, characters(in: index..<words.count) >= 8 else { return }
            let leftText = words[..<index].map(String.init).joined(separator: " ")
            let rightText = words[index...].map(String.init).joined(separator: " ")
            guard let left = reading(of: leftText),
                  let right = reading(of: rightText),
                  TranslationLanguage.baseCode(left.language)
                    != TranslationLanguage.baseCode(right.language) else { return }
            // The product of confidence favours two coherent spans and avoids
            // splitting on a single ambiguous loanword.
            let score = left.probability * right.probability
            candidates.append((index, score, left, right))
            // A near-certain boundary cannot be improved on by scanning the rest
            // of a long sentence. Below this we keep looking, because that is
            // where the genuinely ambiguous cases live.
            if score >= 0.95 { settled = true }
        }

        // Coarse-to-fine. This is quadratic by construction: every candidate
        // classifies two fresh strings, so a run of n words costs about 2(n-3)
        // recognizer passes, and on a long run that is nearly all of the
        // caption pipeline's language work. The common case is a run with no
        // boundary in it at all, and there the exhaustive scan classifies every
        // position in order to conclude nothing.
        //
        // So a long run is scanned on a coarse grid first, and only if that
        // found something is the neighbourhood of the best coarse hit refined.
        // A run that is one language finds nothing coarsely and stops, which is
        // the case worth optimising.
        //
        // The stride is 2 because that is where the refinement stops being
        // needed to reproduce the exhaustive answer, and that was measured
        // rather than assumed: sweeping a code-switch through all 39 positions of
        // a 39-word run, stride 2 reproduces the exhaustive result on every one,
        // while stride 3 moves 3 of them and stride 4 moves 2 — a boundary one
        // word off, and in one case the English word "about" stranded at the
        // head of the German span. Stride 4 is roughly 4x faster on a long run
        // against stride 2's 1.55x, so it is a one-constant change if the
        // speed is ever worth more than the boundary being exact.
        let first = 2
        let end = words.count - 1
        // Runs this size or shorter are scanned exhaustively, unchanged. Spoken
        // sentences in this app's languages are comfortably under it, so typical
        // captions take the exhaustive path and are not affected at all.
        let stride = (end - first) > Self.exhaustiveCandidateLimit ? Self.scanStride : 1
        if stride == 1 {
            for index in first..<end { consider(index) }
        } else {
            var index = first
            while index < end {
                consider(index)
                if settled { break }
                index += stride
            }
            // The last position is not necessarily on the coarse grid, and a
            // boundary sitting at the very end of a run is exactly the kind of
            // thing a stride would step over.
            if !settled { consider(end - 1) }
            if !settled,
               let coarse = candidates.max(by: { $0.score < $1.score }) {
                let low = max(first, coarse.index - stride)
                let high = min(end, coarse.index + stride + 1)
                for refine in low..<high { consider(refine) }
            }
        }

        guard let best = candidates.max(by: { $0.score < $1.score }),
              best.score >= 0.58 else {
            let whole = words.map(String.init).joined(separator: " ")
            return [(whole, reading(of: whole)?.language)]
        }

        let leftWords = Array(words[..<best.index])
        let rightWords = Array(words[best.index...])
        var result: [(text: String, language: String?)] = []
        result.append(contentsOf: splitLatin(leftWords))
        result.append(contentsOf: splitLatin(rightWords))
        return result
    }

    private static func reading(of text: String) -> Reading? {
        let key = text as NSString
        if let cached = readingCache.object(forKey: key) {
            return cached.reading
        }

        let result: Reading?
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        if letters.count < 6 {
            result = lexicalReading(of: text)
        } else {
            // Pooled. This is the per-candidate-split cost on the caption path,
            // and the reading cache does not help it: `splitLatin` builds a
            // distinct string pair for every boundary it considers, so nothing
            // repeats within a clause.
            if let hypothesis = recognizers.classify(text) {
                result = hypothesis.probability >= 0.72
                    ? Reading(language: hypothesis.language.rawValue,
                              probability: hypothesis.probability)
                    : lexicalReading(of: text)
            } else {
                result = lexicalReading(of: text)
            }
        }
        readingCache.setObject(ReadingCacheEntry(result), forKey: key)
        return result
    }

    private static func lexicalReading(of text: String) -> Reading? {
        let words = text.lowercased()
            .split(whereSeparator: { !$0.isLetter })
            .map(String.init)
        guard !words.isEmpty else { return nil }
        let markers: [String: Set<String>] = [
            "de": ["ich", "und", "der", "die", "das", "den", "dem", "ein", "eine", "einen", "einem", "bitte", "noch", "nochmal", "öffnen", "rechnung", "denke", "ist", "arbeite", "am", "mir", "heute", "nicht", "mit", "für", "auf", "zu"],
            "en": ["i", "we", "the", "and", "you", "can", "should", "this", "that", "today", "please", "check", "send", "with", "is"]
        ]
        var scored: [(language: String, score: Int)] = []
        for (language, vocabulary) in markers {
            scored.append((language, words.reduce(0) { $0 + (vocabulary.contains($1) ? 1 : 0) }))
        }
        guard let best = scored.max(by: { $0.score < $1.score }),
              best.score >= 2,
              scored.filter({ $0.language != best.language }).allSatisfy({ best.score > $0.score }) else {
            return nil
        }
        return Reading(language: best.language, probability: 0.80)
    }

    private static func coalesce(_ spans: [CaptionLanguageSpan]) -> [CaptionLanguageSpan] {
        spans.reduce(into: []) { result, span in
            guard !span.text.isEmpty else { return }
            if let last = result.last,
               last.text.allSatisfy(\.isWhitespace) || span.text.allSatisfy(\.isWhitespace)
                || TranslationLanguage.isSame(last.language, as: span.language ?? "") {
                result[result.count - 1] = CaptionLanguageSpan(
                    text: last.text + span.text,
                    language: last.text.allSatisfy(\.isWhitespace) ? span.language : last.language)
            } else {
                result.append(span)
            }
        }
    }

    private static func script(for text: String) -> Script? {
        text.compactMap(script(for:)).first
    }

    private static func script(for character: Character) -> Script? {
        for scalar in character.unicodeScalars {
            switch scalar.value {
            case 0x0041...0x024F, 0x1E00...0x1EFF: return .latin
            case 0x0400...0x052F: return .cyrillic
            case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF: return .arabic
            case 0x0900...0x097F: return .devanagari
            case 0x1100...0x11FF, 0xAC00...0xD7AF: return .hangul
            case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: return .kana
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: return .han
            default: continue
            }
        }
        return nil
    }
}

/// Timing fallback for streaming engines that expose no word timestamps.
/// It uses the processed audio clock and only estimates the start of a cue;
/// it never claims sub-word precision the recogniser did not provide.
enum CaptionTiming {
    /// Total: any input, including NaN, infinities and negative clocks, gives
    /// finite `0 ≤ start ≤ end`.
    static func range(for text: String,
                      audioEnd: Double,
                      previousEnd: Double) -> (start: Double, end: Double) {
        let previous = previousEnd.isFinite ? max(0, previousEnd) : 0
        let end = audioEnd.isFinite ? max(0, audioEnd) : previous
        let spokenFor = min(Double(text.count) / 14.0 + 0.4, 12.0)
        let start = min(max(previous, end - spokenFor), end)
        return (start, end)
    }
}

/// Pure endpoint evidence used by the cumulative recogniser reconciler.
enum CaptionEndpointPolicy {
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
///
/// State is kept as UTF-8 offsets into the last accepted callback, so a
/// callback costs time in proportion to its uncommitted text; the only work
/// over the whole transcript is one byte comparison of the committed prefix.
struct CaptionTranscriptReconciler {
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

    /// Words after which "." does not end a sentence, lowercased and without
    /// their final dot (en, de, fr, es; Japanese needs none). Words that are a
    /// complete utterance on their own ("No.", "So.", "etc.") must not be here.
    static let nonTerminalAbbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "st", "vs", "approx",
        "z", "d", "u", "bzw", "ca", "nr", "hr", "evtl", "ggf", "inkl", "vgl", "sog",
        "mme", "mlle", "env", "p",
        "sr", "sra", "srta", "dra", "ud", "uds", "aprox",
    ]
    /// German dotted ordinals before a month: "am 3. Mai".
    private static let germanMonths: Set<String> = [
        "januar", "jänner", "februar", "märz", "april", "mai", "juni", "juli", "august",
        "september", "oktober", "november", "dezember",
    ]

    var configuration: Configuration
    /// The committed prefix of `lastSeenText`. Built on demand: O(transcript).
    var committedText: String { Self.slice(seen, from: seenStart, to: seenStart + committedCount) }
    /// The last accepted callback, trimmed. Built on demand: O(transcript).
    var lastSeenText: String { Self.slice(seen, from: seenStart, to: seenStart + seenCount) }

    /// The last accepted callback, untrimmed; its trimmed span and committed
    /// prefix as UTF-8 offsets and lengths.
    private var seen = ""
    private var seenStart = 0
    private var seenCount = 0
    private var committedCount = 0

    private var lastCommitAt: Date
    private var repeatedPartials = 0

    init(configuration: Configuration = Configuration(), now: Date = Date()) {
        self.configuration = configuration
        self.lastCommitAt = now
    }

    mutating func reset(now: Date = Date()) {
        seen = ""
        seenStart = 0
        seenCount = 0
        committedCount = 0
        lastCommitAt = now
        repeatedPartials = 0
    }

    mutating func update(cumulativeText: String, now: Date = Date()) -> Output {
        var text = cumulativeText
        text.makeContiguousUTF8()
        let span = Self.trimmedSpan(text)
        guard span.count > 0 else { return .none }
        guard accepts(text, span) else { return .none }

        let pendingStart = span.start + committedCount
        if span.count == seenCount,
           Self.bytesEqual(text, pendingStart, seen, seenStart + committedCount, count: span.count - committedCount) {
            repeatedPartials += 1
        } else {
            repeatedPartials = 1
        }
        seen = text
        seenStart = span.start
        seenCount = span.count

        let pending = Self.slice(text, from: pendingStart, to: span.start + span.count)
        guard !pending.isEmpty else { return .none }

        let sentenceEnd = Self.lastSentenceEnd(in: pending)
        let age = now.timeIntervalSince(lastCommitAt)
        let decision = CaptionEndpointPolicy.decide(
            text: pending,
            age: age,
            repeatedPartials: repeatedPartials,
            hasSentenceTerminator: sentenceEnd != nil,
            maximumAge: configuration.maximumVolatileAge,
            minimumCharacters: configuration.minimumRollingCharacters,
            maximumCharacters: configuration.maximumVolatileCharacters)

        let cut: String.Index
        if let sentenceEnd {
            cut = sentenceEnd
        } else if decision == .finalize,
                  let rolling = Self.rollingCommitPoint(pending,
                                                        since: lastCommitAt,
                                                        now: now,
                                                        configuration: configuration,
                                                        force: true) {
            cut = rolling
        } else {
            return Output(finalText: nil,
                          volatileText: pending.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        committedCount += pending.utf8.distance(from: pending.startIndex, to: cut)
        lastCommitAt = now
        repeatedPartials = 0
        let finalText = pending[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = pending[cut...].trimmingCharacters(in: .whitespacesAndNewlines)
        return Output(finalText: finalText.isEmpty ? nil : finalText,
                      volatileText: tail.isEmpty ? nil : tail)
    }

    /// The utterance ends with `text` as its whole transcript (nil: with
    /// nothing beyond what is committed), and the next one starts from
    /// empty. What `text` adds to the committed prefix is the final; a
    /// `text` that no longer starts with it adds nothing, since committed
    /// text is never taken back.
    mutating func endUtterance(keeping text: String?, now: Date = Date()) -> Output {
        let committed = committedText
        defer { reset(now: now) }
        guard let kept = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              kept.count > committed.count, kept.hasPrefix(committed) else { return .none }
        let rest = String(kept.dropFirst(committed.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? .none : Output(finalText: rest, volatileText: nil)
    }

    mutating func flush(cumulativeText: String? = nil) -> Output {
        if let cumulativeText {
            var text = cumulativeText
            text.makeContiguousUTF8()
            let span = Self.trimmedSpan(text)
            if span.count > 0, accepts(text, span) {
                seen = text
                seenStart = span.start
                seenCount = span.count
            }
        }
        guard seenCount > 0 else { return .none }
        let rest = Self.slice(seen, from: seenStart + committedCount, to: seenStart + seenCount)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        committedCount = seenCount
        repeatedPartials = 0
        lastCommitAt = Date()
        return rest.isEmpty ? .none : Output(finalText: rest, volatileText: nil)
    }

    static func rollingCommitPoint(_ text: String,
                                   since: Date,
                                   now: Date = Date(),
                                   configuration: Configuration = Configuration(),
                                   force: Bool = false) -> String.Index? {
        let count = text.count
        guard count >= configuration.minimumRollingCharacters else { return nil }
        let overdue = now.timeIntervalSince(since) >= configuration.maximumVolatileAge
        let overLong = count >= configuration.maximumVolatileCharacters
        guard force || overdue || overLong else { return nil }

        let keep = min(configuration.volatileTailCharacters,
                       max(1, count / 4))
        let keepBack = text.index(text.endIndex, offsetBy: -keep)
        let head = text[..<keepBack]
        guard !head.isEmpty else { return nil }
        // Over the maximum, a cut must also bring the tail back under it.
        let earliest = overLong
            ? text.index(text.startIndex, offsetBy: min(count - keep, max(1, count - configuration.maximumVolatileCharacters + 1)))
            : text.index(after: text.startIndex)
        // "10:30", "3,5", "1,000" and "2.5" are one token: a separator
        // between two digits is never a boundary.
        var boundarySearchEnd = head.endIndex
        while let boundary = head[..<boundarySearchEnd].lastIndex(where: { "、，,;；:：…".contains($0) }) {
            boundarySearchEnd = boundary
            if isNumberSeparator(text, at: boundary) { continue }
            if text.index(after: boundary) >= earliest { return text.index(after: boundary) }
            break
        }
        var searchEnd = head.endIndex
        while let space = head[..<searchEnd].lastIndex(of: " ") {
            let cut = text.index(after: space)
            guard cut >= earliest else { break }
            searchEnd = space
            // "Dr. ", "U.S. ", "am 3. ": a real sentence end was already
            // finalized, so a dot here is one a final must not end on.
            let word = head[..<space].last(where: { $0 != " " })
            if word != "." { return cut }
        }
        // CJK, Japanese, Thai, Lao, Khmer and Burmese do not require a Latin
        // word boundary, and an unbroken run over the maximum is cut anyway.
        if overLong || head.contains(where: { CaptionTextMerger.isSpaceless($0) }) {
            var cut = keepBack
            while text[text.index(before: cut)] == ".", text.index(before: cut) >= earliest {
                cut = text.index(before: cut)
            }
            return keepingNumbersWhole(text, cut: cut, earliest: earliest)
        }
        return nil
    }

    /// Separators that join digits into one token: "10:30", "3,5", "2.5".
    private static let numberSeparators: Set<Character> = [":", ",", ".", "：", "，"]

    /// A decimal digit in any script ("0"–"9", "０"–"９", "٣"). Not
    /// `isNumber`: that also holds for ideographs such as 一 and 三, which are
    /// words, not digits.
    static func isDigit(_ character: Character) -> Bool {
        character.unicodeScalars.count == 1
            && character.unicodeScalars.first!.properties.numericType == .decimal
    }

    /// True when `text[index]` is a separator with a digit on both sides.
    static func isNumberSeparator(_ text: String, at index: String.Index) -> Bool {
        guard numberSeparators.contains(text[index]), index > text.startIndex else { return false }
        let after = text.index(after: index)
        return after < text.endIndex && isDigit(text[text.index(before: index)]) && isDigit(text[after])
    }

    /// A forced cut that would land inside a number such as "10:30" moves to
    /// before it, or, when that is too early, to after it. Nil when neither
    /// leaves a cut that the caller may use. Digit runs without a separator
    /// count too: the "1" of "10" may be followed by ":30" one callback later.
    private static func keepingNumbersWhole(_ text: String, cut: String.Index,
                                            earliest: String.Index) -> String.Index? {
        guard cut > text.startIndex, cut < text.endIndex else { return cut }
        func joins(_ index: String.Index) -> Bool {
            isDigit(text[index]) || isNumberSeparator(text, at: index)
        }
        guard joins(text.index(before: cut)), joins(cut) else { return cut }
        var start = cut
        while start > text.startIndex, joins(text.index(before: start)) { start = text.index(before: start) }
        var end = cut
        while end < text.endIndex, joins(end) { end = text.index(after: end) }
        if start >= earliest { return start }
        return end < text.endIndex ? end : nil
    }

    /// The end of the last sentence in `text`: after 。！？…, or after .!? and
    /// one following whitespace. A "." is not a sentence end after a known
    /// abbreviation, initials or a German ordinal before a month; at the very
    /// end of a partial it waits when the engine may still extend the token
    /// ("2." → "2.5").
    static func lastSentenceEnd(in text: String) -> String.Index? {
        let indices = Array(text.indices)
        let characters = indices.map { text[$0] }
        var position = characters.count - 1
        while position >= 0 {
            let character = characters[position]
            if "。！？…".contains(character) {
                return position + 1 < indices.count ? indices[position + 1] : text.endIndex
            }
            if ".!?".contains(character) {
                if position == characters.count - 1 {
                    if character != "." || !isAmbiguousFinalDot(characters, at: position) { return text.endIndex }
                } else if isWhitespace(characters[position + 1]),
                          character != "." || !isNonTerminalDot(characters, at: position) {
                    return position + 2 < indices.count ? indices[position + 2] : text.endIndex
                }
            }
            position -= 1
        }
        return nil
    }

    private static func isWhitespace(_ character: Character) -> Bool {
        character.unicodeScalars.first.map(CharacterSet.whitespacesAndNewlines.contains) ?? false
    }

    /// The word ending at `end` (exclusive), without opening punctuation or
    /// trailing dots.
    private static func word(_ characters: [Character], endingAt end: Int) -> String {
        var start = end
        while start > 0, !isWhitespace(characters[start - 1]) { start -= 1 }
        var word = String(characters[start..<end])
        while let first = word.first, "(\"'«„“‘¿¡[".contains(first) { word.removeFirst() }
        while word.hasSuffix(".") { word.removeLast() }
        return word
    }

    private static func isInitials(_ word: String) -> Bool {
        let parts = word.split(separator: ".", omittingEmptySubsequences: false)
        return !word.isEmpty && parts.allSatisfy { $0.count == 1 && $0.first!.isLetter }
    }

    private static func isAmbiguousFinalDot(_ characters: [Character], at position: Int) -> Bool {
        guard position > 0 else { return false }
        if characters[position - 1].isNumber { return true }
        let word = word(characters, endingAt: position)
        return nonTerminalAbbreviations.contains(word.lowercased()) || isInitials(word)
    }

    private static func isNonTerminalDot(_ characters: [Character], at position: Int) -> Bool {
        let word = word(characters, endingAt: position)
        guard !word.isEmpty else { return false }
        if nonTerminalAbbreviations.contains(word.lowercased()) { return true }
        if isInitials(word), word.count > 1 || word.first!.isUppercase { return true }
        guard (1...3).contains(word.count), word.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        var next = position + 1
        while next < characters.count, isWhitespace(characters[next]) { next += 1 }
        var nextEnd = next
        while nextEnd < characters.count, characters[nextEnd].isLetter { nextEnd += 1 }
        // "am 3. M" may still become "am 3. Mai": wait for the whole word.
        if nextEnd == characters.count { return true }
        let following = String(characters[next..<nextEnd])
        return following.first?.isLowercase == true || germanMonths.contains(following.lowercased())
    }

    /// The engine may revise the most recent volatile words, but it may not
    /// rewrite a settled prefix: a callback is accepted only if it begins with
    /// exactly the committed bytes. A shorter callback is a stale/reset
    /// revision; refusing it avoids replaying and duplicating captions.
    private func accepts(_ text: String, _ span: (start: Int, count: Int)) -> Bool {
        guard committedCount > 0 else { return true }
        return span.count >= committedCount
            && Self.bytesEqual(text, span.start, seen, seenStart, count: committedCount)
    }

    /// UTF-8 offset and length of `text` without surrounding whitespace.
    private static func trimmedSpan(_ text: String) -> (start: Int, count: Int) {
        let scalars = text.unicodeScalars
        let space = CharacterSet.whitespacesAndNewlines
        var lower = scalars.startIndex
        while lower < scalars.endIndex, space.contains(scalars[lower]) { lower = scalars.index(after: lower) }
        var upper = scalars.endIndex
        while upper > lower, space.contains(scalars[scalars.index(before: upper)]) {
            upper = scalars.index(before: upper)
        }
        let utf8 = text.utf8
        return (utf8.distance(from: utf8.startIndex, to: lower), utf8.distance(from: lower, to: upper))
    }

    private static func bytesEqual(_ a: String, _ aStart: Int, _ b: String, _ bStart: Int, count: Int) -> Bool {
        guard count > 0 else { return true }
        let fast = a.utf8.withContiguousStorageIfAvailable { left in
            b.utf8.withContiguousStorageIfAvailable { right in
                memcmp(left.baseAddress! + aStart, right.baseAddress! + bStart, count) == 0
            }
        }
        if let fast, let equal = fast { return equal }
        return a.utf8.dropFirst(aStart).prefix(count).elementsEqual(b.utf8.dropFirst(bStart).prefix(count))
    }

    /// Offsets are always Unicode-scalar boundaries, so the decode is exact.
    private static func slice(_ text: String, from start: Int, to end: Int) -> String {
        let utf8 = text.utf8
        let lower = utf8.index(utf8.startIndex, offsetBy: start)
        let upper = utf8.index(lower, offsetBy: end - start)
        return String(decoding: utf8[lower..<upper], as: UTF8.self)
    }
}
