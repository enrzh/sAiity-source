import Foundation

/// One subtitle row retained by the overlay. The sentence id lets a late
/// translation update its original row instead of whichever row is newest.
struct CaptionHistoryEntry: Equatable, Sendable {
    let sentenceID: Int
    var original: String
    var translation: String?
    var translationIsStale = false
    /// Who said this line, once it has settled. Nil while the line is still
    /// partial or waiting for the diarizer, and for lines nobody could be
    /// named on. Set at most once and never changed: render a nil speaker as
    /// continuing the turn above, and lead a turn with a label only where
    /// `CaptionHistory.startsTurn(at:)` says so.
    var speaker: SpeakerID? = nil
    /// Two or more voices at once (then `speaker` is nil). Set at most once.
    var overlapping = false
    /// This row names a different speaker than the last named row before it,
    /// so a renderer leads it with the label. Settled with `speaker`.
    var startsTurn = false
    /// The speaker decision for this row has arrived (it may name nobody).
    /// Nothing about the row's speaker changes after this.
    var speakerSettled = false

    init(sentenceID: Int, original: String, translation: String? = nil,
         translationIsStale: Bool = false, speaker: SpeakerID? = nil, overlapping: Bool = false,
         startsTurn: Bool = false, speakerSettled: Bool = false) {
        self.sentenceID = sentenceID
        self.original = original
        self.translation = translation
        self.translationIsStale = translationIsStale
        self.speaker = speaker
        self.overlapping = overlapping
        self.startsTurn = startsTurn
        self.speakerSettled = speakerSettled
    }
}

/// Bounded in-memory history for the live bubble. The transcript remains the
/// durable record; this cap only prevents a long session from growing the
/// overlay's view tree without limit.
struct CaptionHistory: Equatable, Sendable {
    static let defaultCapacity = 50

    let capacity: Int
    private(set) var entries: [CaptionHistoryEntry] = []
    /// Distinct speakers named so far this session, including ones whose
    /// lines have scrolled out of `entries`. Only `resetSpeakers()` lowers it.
    private(set) var speakerCount = 0
    /// The speaker of the last row named, even if it has scrolled out.
    private var lastSpeaker: SpeakerID?

    init(capacity: Int = Self.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    mutating func upsertOriginal(_ text: String, sentenceID: Int) {
        guard !text.isEmpty else { return }
        if let index = entries.firstIndex(where: { $0.sentenceID == sentenceID }) {
            entries[index].original = text
            entries[index].translationIsStale = false
        } else {
            entries.append(CaptionHistoryEntry(sentenceID: sentenceID,
                                                original: text))
            trim()
        }
    }

    mutating func upsertTranslation(_ text: String, forSentenceID sentenceID: Int,
                                    stale: Bool) {
        guard let index = entries.firstIndex(where: { $0.sentenceID == sentenceID }) else {
            return
        }
        entries[index].translation = text.isEmpty ? nil : text
        entries[index].translationIsStale = stale && !text.isEmpty
    }

    mutating func markTranslationStale(forSentenceID sentenceID: Int) {
        guard let index = entries.firstIndex(where: { $0.sentenceID == sentenceID }),
              entries[index].translation != nil else { return }
        entries[index].translationIsStale = true
    }

    /// Attach a settled speaker. Rows settle in spoken order, once each: a
    /// row that already has one keeps it, so a label once shown never changes.
    mutating func setSpeaker(_ speaker: SpeakerID?, overlapping: Bool, forSentenceID sentenceID: Int) {
        let index = entries.firstIndex(where: { $0.sentenceID == sentenceID })
        if let index, entries[index].speakerSettled { return }
        let startsTurn = speaker != nil && speaker != lastSpeaker
        if let speaker {
            speakerCount = max(speakerCount, speaker.number)
            lastSpeaker = speaker
        }
        guard let index else { return }
        entries[index].speaker = speaker
        entries[index].overlapping = overlapping
        entries[index].startsTurn = startsTurn
        entries[index].speakerSettled = true
    }

    /// A new session numbers its speakers from 1 again.
    mutating func resetSpeakers() {
        speakerCount = 0
        lastSpeaker = nil
    }

    mutating func replace(with newEntries: [CaptionHistoryEntry]) {
        entries = Array(newEntries.suffix(capacity))
    }

    mutating func clear() {
        entries.removeAll(keepingCapacity: true)
    }

    private mutating func trim() {
        guard entries.count > capacity else { return }
        entries.removeFirst(entries.count - capacity)
    }
}
