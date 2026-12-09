import Foundation
import Testing

@testable import Syllivra

/// B26: single flight; display only if current at completion; nothing for a
/// request submitted before invalidate/stop; identical request not resubmitted;
/// the newest pending request replaces older ones; Pacing.delay >= base.
@MainActor
@Suite("CaptionLiveTranslation properties", .serialized, .timeLimit(.minutes(2)))
struct CaptionLiveTranslationPropertyTests {
    typealias Request = CaptionLiveTranslation.Request

    static func request(_ text: String, sentence: Int, engine: TranslationEngine = .madlad) -> Request {
        Request(text: text, sentenceID: sentence, sessionGeneration: 1, translatorGeneration: 1,
                source: "en", target: "de", engine: engine)
    }

    /// Deterministic form of the race the random schedules hit: the preview
    /// task's sleep has already elapsed (its resumption is queued behind a busy
    /// main actor) when `invalidate()` and a new `submit` run. The new request
    /// must still be translated and displayed.
    @Test("B26 a request submitted right after invalidate() is not swallowed by the cancelled task")
    func submitAfterInvalidateIsDisplayed() async {
        await PSAsyncProperty.checkOnMain("B26.afterInvalidate", iterations: PSAsyncProperty.scaled(20), maxSize: 5) { random, size in
            var displayed: [String] = []
            var translated: [String] = []
            let live = CaptionLiveTranslation(
                delay: .milliseconds(random.int(in: 3...8)),
                resourceLimited: { false },
                isCurrent: { _ in true },
                translate: { request in translated.append(request.text); return "T:" + request.text },
                display: { _, request in displayed.append(request.text) })
            for index in 0..<random.int(in: 1...size) { live.submit(Self.request("old\(index)", sentence: 0)) }
            // Let the preview task start its sleep, then hold the main actor past
            // the delay so the sleep completes without observing the
            // cancellation that follows.
            let started = await psEventuallyOnMain(within: .seconds(2)) { live.isBusy }
            await Task.yield()
            try require(started && translated.isEmpty, "preview task did not start sleeping")
            let blockUntil = ContinuousClock.now + .milliseconds(random.int(in: 20...30))
            while ContinuousClock.now < blockUntil {}
            live.invalidate()
            live.submit(Self.request("new", sentence: 1))
            let shown = await psEventuallyOnMain(within: .seconds(5)) { displayed.contains("new") }
            await live.stop()
            try require(shown, "request submitted after invalidate() never displayed; translated \(translated), displayed \(displayed)")
            try require(!displayed.contains { $0.hasPrefix("old") }, "invalidated request displayed: \(displayed)")
        }
    }

    enum Op { case submitNew, submitSame, submitOld, invalidate, stale, fresh, wait, stop }

    @Test("B26 single flight, current-only display, nothing after invalidate/stop, newest wins")
    func schedules() async {
        await PSAsyncProperty.checkOnMain("B26.schedules", iterations: PSAsyncProperty.scaled(100), maxSize: 25) { random, size in
            var stale = Set<Int>()
            var active = 0
            var peak = 0
            var violations: [String] = []
            // Model of the documented behaviour, updated synchronously with each call.
            var epoch = 0
            var modelLast: Request?
            var latest: Request?
            var latestEpoch: [String: Int] = [:]
            var effective: [String: Int] = [:]
            var translated: [String: Int] = [:]
            var displays: [(String, Request)] = []
            var stopped = false
            var translateSeed = SeededRandom(seed: random.next())

            let live = CaptionLiveTranslation(
                delay: .microseconds(random.int(in: 100...2_000)),
                resourceLimited: { false },
                isCurrent: { !stale.contains($0.sentenceID) },
                translate: { request in
                    active += 1; peak = max(peak, active)
                    defer { active -= 1 }
                    if stopped { violations.append("translate after stop: \(request.text)") }
                    if stale.contains(request.sentenceID) { violations.append("translated a non-current request") }
                    if request != latest || latestEpoch[request.text] != epoch {
                        violations.append("translated \(request.text) but newest pending was \(latest?.text ?? "nil") (epoch \(epoch))")
                    }
                    translated[request.text, default: 0] += 1
                    let pause = translateSeed.int(in: 0...3)
                    if pause > 0 { try? await Task.sleep(for: .microseconds(pause * 700)) }
                    for _ in 0..<translateSeed.int(in: 0...3) { await Task.yield() }
                    return "T:" + request.text
                },
                display: { output, request in
                    displays.append((output, request))
                    if stopped { violations.append("display after stop: \(request.text)") }
                    if output != "T:" + request.text { violations.append("display \(output) for \(request.text)") }
                    if stale.contains(request.sentenceID) { violations.append("displayed non-current \(request.text)") }
                    if latestEpoch[request.text] != epoch {
                        violations.append("displayed \(request.text) from before invalidate (epoch \(latestEpoch[request.text] ?? -1) vs \(epoch))")
                    }
                })

            var serial = 0
            var history: [Request] = []
            @MainActor func submit(_ request: Request) {
                if request != modelLast {
                    modelLast = request
                    latest = request
                    latestEpoch[request.text] = epoch
                    effective[request.text, default: 0] += 1
                }
                history.append(request)
                live.submit(request)
            }
            @MainActor func fresh() -> Request {
                serial += 1
                return Self.request("r\(serial)", sentence: random.int(in: 0...3))
            }
            var trace: [String] = []
            for _ in 0..<size {
                let op = random.element(of: [Op.submitNew, .submitNew, .submitNew, .submitSame, .submitOld,
                                             .invalidate, .stale, .fresh, .wait, .wait, .stop])
                trace.append("\(op)")
                switch op {
                case .submitNew: submit(fresh())
                case .submitSame: if let last = history.last { submit(last) }
                case .submitOld: if !history.isEmpty { submit(random.element(of: history)) }
                case .invalidate:
                    epoch += 1; modelLast = nil; latest = nil
                    live.invalidate()
                case .stale: stale.insert(random.int(in: 0...3))
                case .fresh: stale.removeAll()
                case .wait: try await Task.sleep(for: .microseconds(random.int(in: 0...4_000)))
                case .stop:
                    epoch += 1; modelLast = nil; latest = nil
                    await live.stop()
                    try require(!live.isBusy, "busy after stop(); trace \(trace)")
                }
            }
            // Liveness: a current request submitted last is displayed.
            stale.removeAll()
            let final = fresh()
            submit(final)
            let shown = await psEventuallyOnMain(within: .seconds(5)) { displays.contains { $0.1 == final } }
            try require(shown, "newest current request \(final.text) never displayed; trace \(trace)")
            epoch += 1
            await live.stop()
            stopped = true
            try await Task.sleep(for: .milliseconds(5))
            try require(!live.isBusy, "busy after final stop")
            try require(peak <= 1, "\(peak) overlapping translations; trace \(trace)")
            try require(violations.isEmpty, "\(violations.prefix(3)); trace \(trace)")
            for (text, count) in translated {
                try require(count <= effective[text, default: 0],
                            "\(text) translated \(count)× for \(effective[text, default: 0]) effective submissions; trace \(trace)")
            }
        }
    }
}

/// Pure; kept off the main actor so a long run cannot starve main-actor timers
/// in the other suites.
@Suite("CaptionLiveTranslation.Pacing properties")
struct CaptionLiveTranslationPacingPropertyTests {
    @Test("B26 Pacing.delay is never below base, honours the resource floor, and is bounded")
    func pacingBounds() {
        Property.check("B26.pacing", iterations: 2_000) { random, size in
            var pacing = CaptionLiveTranslation.Pacing()
            for _ in 0..<random.int(in: 0...size) {
                let seconds = random.bool(0.1)
                    ? random.element(of: [Double.nan, .infinity, -.infinity, -1, 0])
                    : random.double(in: 0...6)
                pacing.record(seconds: seconds)
                try require(pacing.decodeSeconds.isFinite && pacing.decodeSeconds >= 0,
                            "decodeSeconds became \(pacing.decodeSeconds)")
            }
            let base = Duration.milliseconds(random.int(in: 0...4_000))
            let limited = random.bool()
            let delay = pacing.delay(base: base, resourceLimited: limited)
            try require(delay >= base, "delay \(delay) < base \(base)")
            if limited { try require(delay >= .milliseconds(1500), "resource-limited delay \(delay) < 1.5 s") }
            try require(delay <= max(base, .seconds(2)), "delay \(delay) above max(base, 2 s)")
        }
    }
}
