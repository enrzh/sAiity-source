import Foundation

/// When a pause in speech ends a sentence.
///
/// The caption pipeline treats a gap as the end of a thought, because most of
/// what the multilingual recogniser emits carries no punctuation to end it
/// with. That makes this threshold the thing that decides where sentences
/// break, and therefore what the translator is handed: a fragment translates
/// into confident nonsense, and a sentence split in three is translated three
/// times without its own context.
///
/// A fixed value: too short splits sentences at commas, too long delays every
/// translation and eventually lets the length cap cut a sentence mid-word.
enum SpeechGap {
    /// Milliseconds of quiet that count as the end of a sentence.
    ///
    /// 750 is the measured default and the one to come back to. Clause pauses
    /// in ordinary speech run 200–500 ms and the pause at the end of a sentence
    /// is longer, so at 450 ms this fired on the pause a speaker leaves at a
    /// comma — "Untertitel für alles, was der Mac abspielt, direkt auf dem
    /// Gerät." became three captions, each translated without the other two.
    /// It must stay at or above the detector's 400 ms post-roll, below which
    /// every hold behaves the same.
    static let holdMs = 750

    /// Frames of quiet at `rate` that make up the threshold.
    static func holdFrames(at rate: Double) -> Int { frames(holdMs: holdMs, at: rate) }

    static func frames(holdMs: Int, at rate: Double) -> Int {
        Int(Double(holdMs) * rate / 1000)   // multiply first: x / 1000 * rate loses a frame at 1150 ms
    }
}

