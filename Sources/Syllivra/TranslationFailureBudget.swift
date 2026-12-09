import Foundation

/// How many failures it takes before a translator is written off.
///
/// Retiring an engine is close to terminal: there is no other translator to
/// switch to, so writing off MADLAD ends translation for the app's lifetime. A
/// short caption the model declines to translate is ordinary behaviour and must
/// not reach that state on its own; only sustained failure should.
struct TranslationFailureBudget: Sendable, Equatable {
    /// Consecutive failures required before retiring.
    let threshold: Int
    private(set) var streak = 0

    init(threshold: Int = 3) {
        self.threshold = max(1, threshold)
    }

    /// Record a failure. True means the engine should now be retired; the
    /// streak resets on retirement so a later failure starts a fresh budget.
    mutating func recordFailure() -> Bool {
        streak += 1
        guard streak >= threshold else { return false }
        streak = 0
        return true
    }

    /// One success is enough to clear the budget. The question is whether the
    /// engine is broken *now*, not how many failures it has ever had.
    mutating func recordSuccess() {
        streak = 0
    }
}
