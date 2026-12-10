import Foundation
import Testing

@testable import Syllivra

extension LocalGenerationTests {
    @Test("only actual model-file load faults are classified as damaged bytes")
    func modelLoadHealthErrorClassification() {
        let ignored: [any Error] = [
            CancellationError(), URLError(.cancelled),
            TranslationEngineError.runtimeUnavailable("synthetic resource shortage")
        ]
        for error in ignored { #expect(!LoadHealth.shouldRecordLoadFailure(error)) }
        #expect(LoadHealth.shouldRecordLoadFailure(CocoaError(.fileReadCorruptFile)))
    }
}

@Suite struct LocalGenerationTests {
    @MainActor @Test("A load that returns after its deadline is rejected")
    func lateLoadRecordsOnce() async {
        // The deadline has to pass *during* the load. On a busy full-suite run
        // the main actor can be held long enough that a short deadline expires
        // before the load even starts, which tests the entry check instead. So
        // retry with a longer deadline until the load really ran, and assert
        // on that run only.
        var loaderRan = false
        for margin in [50, 250, 1_000, 4_000] {
            loaderRan = false
            do {
                _ = try await LocalGeneration.$deadline.withValue(.now + .milliseconds(margin)) {
                    try await LocalGeneration.loadModel({
                        loaderRan = true
                        try await Task.sleep(for: .milliseconds(margin * 3))
                        return 1
                    })
                }
                Issue.record("late load was accepted")
            } catch { #expect(error is CancellationError) }
            if loaderRan { break }
        }
        #expect(loaderRan, "the load never started before its deadline")
    }
    @MainActor @Test("an exhausted shared deadline does not enter the native gate")
    func expiredDeadlineSkipsGate() async {
        let gate = TranslationInferenceGate()
        var calls = 0
        let value = try? await LocalGeneration.$deadline.withValue(.now - .seconds(1)) {
            try await gate.run { @MainActor in calls += 1; return 42 }
        }
        #expect(value == nil)
        #expect(calls == 0)
    }

    @MainActor @Test("an exhausted shared deadline prevents cold model loading")
    func expiredDeadlineSkipsLoad() async {
        var calls = 0
        let value = try? await LocalGeneration.$deadline.withValue(.now - .seconds(1)) {
            try await LocalGeneration.loadModel({ calls += 1; return 42 })
        }
        #expect(value == nil)
        #expect(calls == 0)
    }
    @MainActor @Test("a native model load is attempted once and its failure is rethrown", arguments: [true, false])
    func dupLoadAttemptIncludesFailure(fails: Bool) async throws {
        enum Expected: Error { case failed }
        var attempts = 0
        do {
            let value = try await LocalGeneration.loadModel({
                attempts += 1
                if fails { throw Expected.failed }
                return "synthetic model"
            })
            #expect(!fails && value == "synthetic model")
        } catch Expected.failed { #expect(fails) }
        #expect(attempts == 1)
    }

    @Test("benchmark scoring distinguishes missing words and CJK character errors")
    func accuracyMetrics() {
        #expect(CaptionBenchmarkScorer.wordErrors(reference: "please send the invoice", hypothesis: "send invoice").deletions == 2)
        #expect(CaptionBenchmarkScorer.wordErrors(reference: "send invoice", hypothesis: "send the invoice").insertions == 1)
        #expect(CaptionBenchmarkScorer.characterErrorRate(reference: "你好世界", hypothesis: "你好") == 0.5)
    }
}
