import Foundation

// MARK: - Language plausibility
//
// The multilingual recognizer identifies the language from the audio, and
// over noise, music or mumbling it sometimes guesses a language nobody
// speaks: a Japanese talk gets a burst of Russian, or the start of a noisy
// clip comes out as Finnish-looking nonsense (measured on FLEURS Japanese
// with brown noise at 10, 5 and 0 dB SNR: "Kai kaiken takia puijaa kos…"
// before the Japanese). NaturalLanguage can't tell that nonsense from real
// Finnish (both read fi at p ≈ 1.0), so the text alone doesn't decide it.
// Context does: a short run in a *different script* from the language the
// session has settled on, that the session hasn't heard before, is far more
// often a misrecognition than a real switch. A real switch keeps going.
//
// So such a run is left out — unless it is long, or another run in the same
// script came recently, which is what a real change of speaker or language
// looks like. Same-script confusions (Finnish nonsense in German) are not
// judged: that needs the audio. Cheap and NaturalLanguage-free, because it
// runs on every partial revision.

struct LanguagePlausibility: Sendable {
    enum Script: Hashable, Sendable {
        case latin, cyrillic, greek, arabic, hebrew, devanagari, thai, hangul, cjk
    }

    /// The session's language, once the transcript detector settled on it.
    var sessionLanguage: String?

    /// A run at least this long (in Latin-letter terms) is believed at once.
    static let longRun = 40
    /// A second run in the same script within this many seconds of audio
    /// confirms a real switch.
    static let confirmWindow = 30.0

    /// Seconds (audio clock) when a doubtful run of each script last came.
    private var lastDoubtful: [Script: Double] = [:]
    /// Scripts the session has really heard besides its own.
    private var confirmed: Set<Script> = []

    var sessionScript: Script? { sessionLanguage.flatMap(Self.script(forLanguage:)) }

    // MARK: Screening

    /// `text` without runs that are implausible right now. Doesn't learn:
    /// call `record` with the closed sentence for that.
    func screen(_ text: String, at time: Double) -> String {
        guard let session = sessionScript else { return text }
        let runs = Self.runs(in: text)
        guard runs.contains(where: { $0.script != nil && $0.script != session }) else { return text }
        // A whole line in another script is someone speaking another
        // language, and shows from its first sentence. The nonsense comes
        // glued to the session's own language, at the start of a line.
        guard runs.contains(where: { $0.script == session }) else { return text }
        var kept = ""
        for run in runs {
            if let script = run.script, script != session, !believes(run, script: script, at: time) { continue }
            kept += run.text
        }
        return Self.tidy(kept)
    }

    /// Learns from a closed sentence (the recognizer's text, before
    /// screening): a long run confirms its script, a short one is remembered
    /// so that the next one within `confirmWindow` confirms it.
    mutating func record(_ text: String, at time: Double) {
        guard let session = sessionScript else { return }
        let runs = Self.runs(in: text)
        let wholeLine = !runs.contains(where: { $0.script == session })
        for run in runs {
            guard let script = run.script, script != session, !confirmed.contains(script) else { continue }
            if run.weight >= Self.longRun || (wholeLine && run.weight >= Self.minimumJudged) {
                confirmed.insert(script)
            } else if let last = lastDoubtful[script], time - last <= Self.confirmWindow {
                confirmed.insert(script)
            } else {
                lastDoubtful[script] = time
            }
        }
    }

    mutating func reset() {
        sessionLanguage = nil
        lastDoubtful.removeAll()
        confirmed.removeAll()
    }

    private func believes(_ run: Run, script: Script, at time: Double) -> Bool {
        if confirmed.contains(script) || run.weight >= Self.longRun { return true }
        // A word or two ("iPhone", "OK", "Zoom") is how other scripts quote
        // names; only a run of real length is judged.
        if run.weight < Self.minimumJudged { return true }
        if let last = lastDoubtful[script], time - last <= Self.confirmWindow { return true }
        // English runs through every language's speech, and NaturalLanguage
        // knows it when it sees it; the nonsense reads as something else.
        if script == .latin, let reading = LanguageRecognizerPool.shared.classify(run.text),
           reading.language == .english, reading.probability >= 0.8 { return true }
        return false
    }

    /// Shorter runs are names and loanwords, never judged.
    static let minimumJudged = 8

    // MARK: Scripts

    struct Run: Equatable {
        var text: String
        /// Nil for a run of digits, spaces and punctuation only.
        var script: Script?
        /// Letters in Latin terms: a Han or kana character counts three.
        var weight: Int
    }

    static func script(forLanguage language: String) -> Script? {
        switch TranslationLanguage.baseCode(language) {
        case "ja", "zh", "yue": .cjk
        case "ko": .hangul
        case "ru", "uk", "bg", "sr", "mk", "be", "kk", "ky", "mn", "tg": .cyrillic
        case "el": .greek
        case "ar", "fa", "ur", "ps": .arabic
        case "he", "yi": .hebrew
        case "hi", "mr", "ne", "sa": .devanagari
        case "th": .thai
        case "auto", "und": nil
        default: .latin
        }
    }

    static func script(of scalar: Unicode.Scalar) -> Script? {
        guard scalar.properties.isAlphabetic else { return nil }
        switch scalar.value {
        case 0x0041...0x024F, 0x1E00...0x1EFF: return .latin
        case 0x0370...0x03FF, 0x1F00...0x1FFF: return .greek
        case 0x0400...0x052F: return .cyrillic
        case 0x0590...0x05FF: return .hebrew
        case 0x0600...0x06FF, 0x0750...0x077F, 0xFB50...0xFDFF, 0xFE70...0xFEFF: return .arabic
        case 0x0900...0x097F: return .devanagari
        case 0x0E00...0x0E7F: return .thai
        case 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF: return .hangul
        case 0x3040...0x30FF, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0xFF66...0xFF9F, 0x20000...0x323AF: return .cjk
        default: return nil
        }
    }

    /// Maximal runs of one script. Spaces, digits and punctuation join the
    /// run before them, so removing a run takes its trailing gap with it.
    static func runs(in text: String) -> [Run] {
        var runs: [Run] = []
        for character in text {
            let scalar = character.unicodeScalars.first!
            let script = Self.script(of: scalar)
            let weight = script == nil ? 0 : (script == .cjk ? 3 : 1)
            if let script, let last = runs.last, last.script != nil, last.script != script {
                runs.append(Run(text: String(character), script: script, weight: weight))
            } else if runs.isEmpty {
                runs.append(Run(text: String(character), script: script, weight: weight))
            } else {
                runs[runs.count - 1].text.append(character)
                runs[runs.count - 1].weight += weight
                if runs[runs.count - 1].script == nil { runs[runs.count - 1].script = script }
            }
        }
        return runs
    }

    private static func tidy(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespaces)
        while let first = value.first, ",，、.。;:".contains(first) {
            value.removeFirst()
            value = value.trimmingCharacters(in: .whitespaces)
        }
        return value
    }
}
