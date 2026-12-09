import Foundation
import SaiityLLM
import Testing

@testable import sAiity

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
    @MainActor @Test("A load that returns after its deadline is recorded exactly once")
    func lateLoadRecordsOnce() async {
        // The deadline has to pass *during* the load. On a busy full-suite run
        // the main actor can be held long enough that a short deadline expires
        // before the load even starts, which tests the entry check instead. So
        // retry with a longer deadline until the load really ran, and assert
        // on that run only.
        var events: [DiagnosticsRuntimeTiming] = []
        var loaderRan = false
        for margin in [50, 250, 1_000, 4_000] {
            events.removeAll()
            loaderRan = false
            do {
                _ = try await LocalGeneration.$deadline.withValue(.now + .milliseconds(margin)) {
                    try await LocalGeneration.loadModel({
                        loaderRan = true
                        try await Task.sleep(for: .milliseconds(margin * 3))
                        return 1
                    }, onTiming: { events.append($0) })
                }
                Issue.record("late load was accepted")
            } catch { #expect(error is CancellationError) }
            if loaderRan { break }
        }
        #expect(loaderRan, "the load never started before its deadline")
        #expect(events.count == 1)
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
    @MainActor @Test("native model load attempts are timed even when the loader throws", arguments: [true, false])
    func dupLoadAttemptIncludesFailure(fails: Bool) async throws {
        enum Expected: Error { case failed }
        var timings: [DiagnosticsRuntimeTiming] = []
        var attempts = 0
        do {
            let value = try await LocalGeneration.loadModel({
                attempts += 1
                if fails { throw Expected.failed }
                return "synthetic model"
            }, onTiming: { timings.append($0) })
            #expect(!fails && value == "synthetic model")
        } catch Expected.failed { #expect(fails) }
        #expect(attempts == 1)
        #expect(timings.count == 1)
        let timing = timings.first
        #expect(timing?.operation == "model.load")
        #expect(timing?.runID == nil && timing?.cold == true && timing?.modelLoadCount == 1)
        #expect(timing?.modelCallCount == nil)
        #expect(timing.map { $0.seconds.isFinite && $0.seconds >= 0 } == true)
    }

    @Test("installed native model enforces budgets and acknowledges cancellation",
          .enabled(if: ProcessInfo.processInfo.environment["SAIITY_NATIVE_GENERATION_BENCHMARK"] == "1"))
    func nativeLimits() async throws {
        guard FileManager.default.fileExists(atPath: HyMT2Translator.localURL.path) else {
            Issue.record("Installed Hy-MT2 weights required; downloads are disabled")
            return
        }
        let loadedAt = ContinuousClock.now
        let model = try #require(LLM(from: HyMT2Translator.localURL,
            template: HyMT2Translator.template, temp: 0.1, maxTokenCount: 2048))
        model.update = { _ in }
        model.postprocess = { _ in }
        print("SAIITY_NATIVE_BENCHMARK prepareSeconds=\(seconds(loadedAt)) memoryBytes=\(MemoryPolicy.physicalFootprint())")
        let prompt = "Translate into German: " + String(repeating: "The project will ship tomorrow. ", count: 15)
        await model.core.setGenerationBudget(maximumGeneratedTokens: 4, maximumDuration: 15)
        await model.respond(to: prompt)
        #expect(await model.core.generationWasLimited)
        #expect(await model.core.generatedTokenCount == 4)
        model.history = []
        await model.core.setGenerationBudget(maximumGeneratedTokens: 512, maximumDuration: 0)
        await model.respond(to: prompt)
        #expect(await model.core.generationWasLimited)
        #expect(await model.core.generatedTokenCount == 0)
        model.history = []
        await model.core.setGenerationBudget(maximumGeneratedTokens: 512, maximumDuration: 15)
        let task = Task { await model.respond(to: prompt) }
        let waiting = ContinuousClock.now
        while await model.core.generatedTokenCount == 0, waiting.duration(to: .now) < .seconds(10) {
            await Task.yield()
        }
        let cancelledAt = ContinuousClock.now
        task.cancel()
        await task.value
        await model.core.waitForGeneration()
        #expect(seconds(cancelledAt) < 5)
        print("SAIITY_NATIVE_BENCHMARK cancelSeconds=\(seconds(cancelledAt))")
        // The cancelled request must not stop a subsequent generation.
        model.history = []
        let result = try await LocalGeneration.run(model,
            user: "Translate into German: Please send the invoice today.",
            payload: "Please send the invoice today.")
        #expect(result != nil)
        #expect(await model.core.generatedTokenCount > 0)
        #expect(!(await model.core.generationWasLimited))
    }

    private func seconds(_ start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }
    @Test("output budget reserves context and never silently truncates an oversized request")
    func outputBudget() {
        #expect(LocalGeneration.outputLimit(inputTokens: 5, promptTokens: 100) == 96)
        #expect(LocalGeneration.outputLimit(inputTokens: 300, promptTokens: 700) == 932)
        #expect(LocalGeneration.outputLimit(inputTokens: 700, promptTokens: 1_600) == nil)
        #expect(LocalGeneration.fixedOutputLimit(promptTokens: 400, outputTokens: 320) == 320)
        #expect(LocalGeneration.fixedOutputLimit(promptTokens: 1_800, outputTokens: 320) == nil)
    }

    @Test("benchmark scoring distinguishes missing words and CJK character errors")
    func accuracyMetrics() {
        #expect(CaptionBenchmarkScorer.wordErrors(reference: "please send the invoice", hypothesis: "send invoice").deletions == 2)
        #expect(CaptionBenchmarkScorer.wordErrors(reference: "send invoice", hypothesis: "send the invoice").insertions == 1)
        #expect(CaptionBenchmarkScorer.characterErrorRate(reference: "你好世界", hypothesis: "你好") == 0.5)
    }
}
