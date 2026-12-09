import Foundation
import Testing

@testable import Syllivra

/// Property tests for the translation plumbing that needs no model:
/// `TranslationBatchMarkers`, `TranslationLanguage`, `TranslationProcedure`
/// (with a scripted `Translating`) and `TranslationFailureBudget`.
struct TranslationPropertyTests {

    // MARK: - Async variant of the harness

    /// `Property.check` for bodies that await. Same seeds, same replay variables.
    static func checkAsync(_ name: String, iterations: Int = Property.iterations, maxSize: Int = 40,
                           sourceLocation: SourceLocation = #_sourceLocation,
                           _ body: (inout SeededRandom, Int) async throws -> Void) async {
        let nameSeed = name.utf8.reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
        for iteration in 0..<max(1, iterations) {
            let seed = Property.replaySeed ?? (nameSeed &+ UInt64(iteration))
            let size = Property.replaySeed != nil
                ? (ProcessInfo.processInfo.environment["SYLLIVRA_PROPERTY_SIZE"].flatMap(Int.init) ?? maxSize)
                : 1 + (iteration * max(1, maxSize - 1)) / max(1, iterations - 1)
            var random = SeededRandom(seed: seed)
            do { try await body(&random, size) } catch {
                Issue.record("property '\(name)' failed (seed \(seed), size \(size), case \(iteration + 1)/\(iterations)): \(error)",
                             sourceLocation: sourceLocation)
                return
            }
            if Property.replaySeed != nil { return }
        }
    }

    // MARK: - Scripted engine

    final class ScriptedEngine: Translating, @unchecked Sendable {
        let name = "scripted"
        private let lock = NSLock()
        private var recorded: [(text: String, source: String, target: String)] = []
        private var batches: [[TranslationRegion]] = []
        var script: @Sendable (_ call: Int, _ text: String) async throws -> String? = { _, _ in nil }
        var batch: (@Sendable ([TranslationRegion]) async throws -> [String]?)?

        var calls: [(text: String, source: String, target: String)] { lock.withLock { recorded } }
        var batchCalls: [[TranslationRegion]] { lock.withLock { batches } }

        func prepare(from source: String, to target: String, progress: @escaping @Sendable (String) -> Void) async throws {}
        func translate(_ text: String, from source: String, to target: String) async throws -> String? {
            let call = lock.withLock { () -> Int in recorded.append((text, source, target)); return recorded.count - 1 }
            return try await script(call, text)
        }
        func translateRegions(_ regions: [TranslationRegion], to target: String) async throws -> [String]? {
            lock.withLock { batches.append(regions) }
            return try await batch?(regions)
        }
        func stop() async {}
    }

    struct Pair { let source: String; let language: String; let output: String }

    /// Foreign sentences with an English rendering that passes the validator on its own.
    static let pending: [Pair] = [
        Pair(source: "Wir treffen uns morgen um neun Uhr im Büro.", language: "de", output: "We are meeting tomorrow at nine o'clock in the office."),
        Pair(source: "Das Wetter ist heute sehr schön und warm.", language: "de", output: "The weather is very nice and warm today."),
        Pair(source: "Nous allons commencer la réunion dans quelques minutes.", language: "fr", output: "We are going to start the meeting in a few minutes."),
        Pair(source: "Por favor envíe el informe antes del viernes.", language: "es", output: "Please send the report before Friday."),
        Pair(source: "続ける前に確認してください。", language: "ja", output: "Please check before continuing."),
        Pair(source: "会議は明日の朝に始まります。", language: "ja", output: "The meeting begins tomorrow morning."),
    ]
    static let alreadyEnglish: [String] = [
        "The quarterly report is ready for review by everyone on the team.",
        "Please send me the final version of the document later today.",
        "We will discuss the budget during the next meeting this week.",
    ]
    static let outputFor = Dictionary(uniqueKeysWithValues: pending.map { ($0.source, $0.output) })

    struct Plan {
        let regions: [TranslationRegion]
        let pendingIndexes: [Int]
        var pendingRegions: [TranslationRegion] { pendingIndexes.map { regions[$0] } }
    }

    static func plan(_ r: inout SeededRandom, size: Int, minimumPending: Int = 1) -> Plan {
        var regions: [TranslationRegion] = []
        var pendingIndexes: [Int] = []
        let count = r.int(in: max(1, minimumPending)...max(2, min(6, 1 + size / 6)))
        for i in 0..<count {
            if r.bool(0.25) && i >= minimumPending {
                regions.append(TranslationRegion(text: r.element(of: alreadyEnglish), source: "en"))
            } else {
                let pair = r.element(of: pending)
                regions.append(TranslationRegion(text: pair.source, source: pair.language))
                pendingIndexes.append(i)
            }
        }
        if pendingIndexes.isEmpty { regions.append(TranslationRegion(text: pending[0].source, source: "de")); pendingIndexes.append(regions.count - 1) }
        return Plan(regions: regions, pendingIndexes: pendingIndexes)
    }

    static func reference(_ plan: Plan) -> String {
        plan.regions.map { outputFor[$0.text] ?? $0.text }.reduce("") { CaptionTextMerger.concatenate($0, $1) }
    }

    @Test("B30 the scripted pool is sane: foreign sentences pass the validator, English ones are already in target")
    func poolIsSane() {
        for pair in Self.pending {
            #expect(!TranslationProcedure.isAlreadyInTarget(pair.source, target: "en"), "\(pair.source)")
            guard case .ok = TranslationOutputValidator.sanitize(pair.output, input: pair.source, target: "en", source: pair.language) else {
                Issue.record("output rejected: \(pair.output)"); continue
            }
        }
        for text in Self.alreadyEnglish { #expect(TranslationProcedure.isAlreadyInTarget(text, target: "en"), "\(text)") }
    }

    // MARK: - B30, I38

    @Test("B30/I38 a clean run translates only the regions outside the target, in order, all or nothing")
    func sequentialRunPreservesOrder() async {
        await Self.checkAsync("procedure-sequential", maxSize: 36) { r, size in
            let plan = Self.plan(&r, size: size)
            let engine = ScriptedEngine()
            engine.script = { _, text in Self.outputFor[text] }
            let result = try await TranslationProcedure.translate(plan.regions, to: "en", engine: engine)
            try require(result == Self.reference(plan), "result \(String(describing: result)) != \(Self.reference(plan))")
            try require(engine.calls.map(\.text) == plan.pendingRegions.map(\.text), "engine saw \(engine.calls.map(\.text))")
            try require(engine.calls.map(\.source) == plan.pendingRegions.map(\.source) && engine.calls.allSatisfy { $0.target == "en" }, "wrong source or target")
            try require(engine.batchCalls.count == (plan.pendingIndexes.count > 1 ? 1 : 0), "batch attempts")
        }
    }

    @Test("B30 a throwing engine propagates its error and is not called again")
    func throwPropagates() async {
        struct Failure: Error, Equatable { let call: Int }
        await Self.checkAsync("procedure-throw", maxSize: 36) { r, size in
            let plan = Self.plan(&r, size: size)
            let failing = r.int(in: 0...(plan.pendingIndexes.count - 1))
            let engine = ScriptedEngine()
            engine.script = { call, text in if call == failing { throw Failure(call: call) } else { return Self.outputFor[text] } }
            do {
                _ = try await TranslationProcedure.translate(plan.regions, to: "en", engine: engine)
                throw PropertyFailure("no error")
            } catch let error as Failure {
                try require(error == Failure(call: failing), "wrong error")
            }
            try require(engine.calls.count == failing + 1, "\(engine.calls.count) calls after failing call \(failing)")
        }
    }

    @Test("B30 a declining or invalid answer gives nil at once, never a partial translation")
    func declineGivesNil() async {
        await Self.checkAsync("procedure-decline", maxSize: 36) { r, size in
            let plan = Self.plan(&r, size: size)
            let declining = r.int(in: 0...(plan.pendingIndexes.count - 1))
            let mode = r.int(in: 0...2)
            let engine = ScriptedEngine()
            engine.script = { call, text in
                guard call == declining else { return Self.outputFor[text] }
                switch mode {
                case 0: return nil
                case 1: return ""
                default: return text      // an echo of a foreign sentence
                }
            }
            let result = try await TranslationProcedure.translate(plan.regions, to: "en", engine: engine)
            try require(result == nil, "partial result \(String(describing: result))")
            try require(engine.calls.count == declining + 1, "\(engine.calls.count) calls after declining call \(declining)")
        }
    }

    @Test("B30 cancellation surfaces as CancellationError before, during and after the engine calls")
    func cancellationThrows() async {
        await Self.checkAsync("procedure-cancel", maxSize: 36) { r, size in
            let plan = Self.plan(&r, size: size)
            let during = r.bool(0.7) ? r.int(in: 0...(plan.pendingIndexes.count - 1)) : nil
            let engine = ScriptedEngine()
            engine.script = { call, text in
                if call == during { withUnsafeCurrentTask { $0?.cancel() } }
                return Self.outputFor[text]
            }
            let task = Task { () throws -> String? in
                if during == nil { withUnsafeCurrentTask { $0?.cancel() } }
                return try await TranslationProcedure.translate(plan.regions, to: "en", engine: engine)
            }
            do {
                let value = try await task.value
                throw PropertyFailure("completed with \(String(describing: value)) despite cancellation")
            } catch is CancellationError {}
            try require(engine.calls.count == (during.map { $0 + 1 } ?? 0), "calls after cancellation: \(engine.calls.count)")
        }
    }

    @Test("B30 a batch of the wrong length falls back to sequential calls; a right one makes none")
    func batchFallback() async {
        await Self.checkAsync("procedure-batch", maxSize: 36) { r, size in
            let plan = Self.plan(&r, size: size, minimumPending: 2)
            let engine = ScriptedEngine()
            engine.script = { _, text in Self.outputFor[text] }
            let outputs = plan.pendingRegions.map { Self.outputFor[$0.text]! }
            let mode = r.int(in: 0...3)
            engine.batch = { regions in
                switch mode {
                case 0: return outputs                              // right length
                case 1: return Array(outputs.dropLast())            // too short
                case 2: return outputs + ["extra output sentence."] // too long
                default: return nil                                 // no batch support
                }
            }
            let result = try await TranslationProcedure.translate(plan.regions, to: "en", engine: engine)
            try require(result == Self.reference(plan), "result \(String(describing: result))")
            try require(engine.batchCalls.count == 1 && engine.batchCalls[0] == plan.pendingRegions, "batch request")
            try require(mode == 0 ? engine.calls.isEmpty : engine.calls.map(\.text) == plan.pendingRegions.map(\.text), "sequential fallback calls \(engine.calls.count)")
        }
    }

    @Test("B30 a batch that throws propagates; a batch with one bad slice retries only that region")
    func batchFailures() async throws {
        struct Failure: Error {}
        let plan = Plan(regions: Self.pending.prefix(3).map { TranslationRegion(text: $0.source, source: $0.language) }, pendingIndexes: [0, 1, 2])
        let throwing = ScriptedEngine()
        throwing.batch = { _ in throw Failure() }
        await #expect(throws: Failure.self) { try await TranslationProcedure.translate(plan.regions, to: "en", engine: throwing) }

        for bad in 0..<3 {
            let engine = ScriptedEngine()
            engine.script = { _, text in Self.outputFor[text] }
            engine.batch = { regions in regions.enumerated().map { $0.offset == bad ? "" : Self.outputFor[$0.element.text]! } }
            let result = try await TranslationProcedure.translate(plan.regions, to: "en", engine: engine)
            #expect(result == Self.reference(plan))
            #expect(engine.calls.map(\.text) == [plan.regions[bad].text], "only region \(bad) is retried")
        }
        #expect(try await TranslationProcedure.translate([], to: "en", engine: ScriptedEngine()) == nil)
    }

    // MARK: - B32, I37

    static let markerPrefix = "<sAiity-translation-region-"

    static func randomRegionText(_ r: inout SeededRandom) -> String {
        let pieces = ["a", "b c", "日本語", "😀", "  ", "\n", "x\ny", "<", ">", "<sAiity", "region-0", "sAiity-translation", "-1>", "e\u{301}", "\t", "0>"]
        return (0..<r.int(in: 0...6)).map { _ in r.element(of: pieces) }.joined()
    }

    static func isBlank(_ s: String) -> Bool { s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    @Test("B32/I37 decode(encode(regions)) is the trimmed texts; blank or spoofing batches are refused")
    func markersRoundTrip() {
        Property.check("markers-roundtrip", maxSize: 30) { r, size in
            let regions = r.array(count: 0...max(2, size / 4)) { r in TranslationRegion(text: Self.randomRegionText(&r), source: "de") }
            let encoded = TranslationBatchMarkers.encode(regions)
            let refused = regions.count < 2 || regions.contains { $0.text.contains(Self.markerPrefix) || Self.isBlank($0.text) }
            if refused { try require(encoded == nil, "encoded an unsafe batch: \(regions.map(\.text))"); return }
            guard let framed = encoded else { throw PropertyFailure("refused a safe batch: \(regions.map(\.text))") }
            let decoded = TranslationBatchMarkers.decode(framed, count: regions.count)
            try require(decoded == regions.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }, "round trip \(String(describing: decoded))")
        }
    }

    @Test("I37 EXHAUSTIVE over 2 and 3 regions drawn from 6 texts: round trip, or an explicit refusal")
    func markersExhaustive() {
        let texts = ["x", "日本", " ", "", "\n\t", Self.markerPrefix + "0>"]
        var cases = 0
        func check(_ regions: [TranslationRegion]) {
            cases += 1
            let encoded = TranslationBatchMarkers.encode(regions)
            let safe = !regions.contains { $0.text.contains(Self.markerPrefix) || Self.isBlank($0.text) }
            #expect((encoded != nil) == safe, "\(regions.map(\.text))")
            if let encoded { #expect(TranslationBatchMarkers.decode(encoded, count: regions.count) == regions.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }) }
        }
        for a in texts { for b in texts {
            check([.init(text: a, source: "de"), .init(text: b, source: "de")])
            for c in texts { check([.init(text: a, source: "de"), .init(text: b, source: "de"), .init(text: c, source: "de")]) }
        } }
        #expect(cases == 36 + 216)
    }

    @Test("B32 any damage to the marker framing makes decode return nil")
    func damagedMarkersAreRejected() {
        Property.check("markers-damage", maxSize: 30) { r, size in
            let count = r.int(in: 2...max(2, min(8, size / 3 + 2)))
            let values = (0..<count).map { _ in r.element(of: ["eins", "zwei drei", "日本語", "😀 ok"]) }
            func marker(_ i: Int) -> String { "\(Self.markerPrefix)\(i)>" }
            let raw = values.enumerated().map { "\(marker($0.offset))\n\($0.element)\n" }.joined()
            try require(TranslationBatchMarkers.decode(raw, count: count) == values, "intact framing rejected")
            let i = r.int(in: 0...(count - 1))
            var damaged: [String] = []
            switch r.int(in: 0...5) {
            case 0: damaged = [raw.replacingOccurrences(of: marker(i), with: "")]                          // marker removed
            case 1: damaged = [raw.replacingOccurrences(of: marker(i), with: String(marker(i).dropLast()))]  // closing bracket lost
            case 2: damaged = [raw + marker(count)]                                                          // foreign marker
            case 3: damaged = [raw + marker(i)]                                                              // duplicated marker
            case 4: damaged = [String(raw.dropFirst())]                                                      // framing starts mid-marker
            default:
                var swapped = values
                swapped.swapAt(0, count - 1)
                // markers out of order: 1, 0 ...
                damaged = [(0..<count).reversed().map { "\(marker($0))\n\(values[$0])\n" }.joined()]
                _ = swapped
            }
            for text in damaged {
                let decoded = TranslationBatchMarkers.decode(text, count: count)
                try require(decoded == nil, "damaged framing accepted as \(String(describing: decoded))")
            }
        }
    }

    @Test("B32 whatever decode accepts has the right count and no marker text or blank value")
    func decodeOutputIsClean() {
        Property.check("markers-decode-clean", maxSize: 40) { r, size in
            let fragments = ["<sAiity-translation-region-0>", "<sAiity-translation-region-1>", "<sAiity-translation-region-2>", "<sAiity-translation-region-", "text", " ", "\n", "日本", ">"]
            let raw = (0..<r.int(in: 0...(size + 4))).map { _ in r.element(of: fragments) }.joined()
            let count = r.int(in: 0...4)
            if let values = TranslationBatchMarkers.decode(raw, count: count) {
                try require(values.count == count && count > 1, "wrong count")
                try require(values.allSatisfy { !$0.isEmpty && !$0.contains(Self.markerPrefix) && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }, "dirty value in \(values)")
            }
        }
    }

    // MARK: - B33, I39

    static let codes = ["en", "EN", "en-US", "en_GB", "en_us", "de", "de-DE", "DE_at", "zh", "zh-Hans", "zh_Hant", "zh-HANS-CN", "ja", "ja-JP", "auto", "AUTO", "Auto-x", "und", "", "-", "_", "x-", "pt-BR", "pt_PT", "nb", "no", "fr-CA", "fr", "yue", "yue-Hant"]

    @Test("B33 EXHAUSTIVE over 30 codes: baseCode is lowercase, idempotent and indifferent to _ versus -")
    func baseCodeProperties() {
        for code in Self.codes {
            let base = TranslationLanguage.baseCode(code)
            #expect(base == base.lowercased())
            #expect(TranslationLanguage.baseCode(base) == base)
            #expect(TranslationLanguage.baseCode(code.replacingOccurrences(of: "_", with: "-")) == base)
            #expect(!base.contains("-") && !base.contains("_"))
        }
    }

    @Test("B33/I39 EXHAUSTIVE over 30 x 30 codes: isSame is symmetric, reflexive except auto/empty/nil, and ignores case and region")
    func isSameProperties() {
        for a in Self.codes {
            let excluded = TranslationLanguage.baseCode(a).isEmpty || TranslationLanguage.baseCode(a) == "auto"
            #expect(TranslationLanguage.isSame(a, as: a) == !excluded, "reflexive: \(a)")
            #expect(TranslationLanguage.isSame(nil, as: a) == false)
            for b in Self.codes {
                #expect(TranslationLanguage.isSame(a, as: b) == TranslationLanguage.isSame(b, as: a), "\(a) / \(b)")
                #expect(TranslationLanguage.isSame(a, as: b) == (!excluded && TranslationLanguage.baseCode(a) == TranslationLanguage.baseCode(b)), "\(a) / \(b)")
            }
        }
    }

    // MARK: - B28, I43

    @Test("B28/I43 the failure budget retires exactly at the threshold-th failure in a row")
    func failureBudgetModel() {
        Property.check("failure-budget", maxSize: 60) { r, size in
            let threshold = r.int(in: -2...6)
            var budget = TranslationFailureBudget(threshold: threshold)
            let effective = max(1, threshold)
            try require(budget.threshold == effective, "threshold \(budget.threshold)")
            var streak = 0
            for _ in 0..<(size * 2) {
                if r.bool(0.7) {
                    streak += 1
                    let expected = streak >= effective
                    try require(budget.recordFailure() == expected, "retire at streak \(streak) of \(effective)")
                    if expected { streak = 0 }
                } else {
                    budget.recordSuccess()
                    streak = 0
                }
                try require(budget.streak == streak && budget.streak < effective, "streak \(budget.streak) vs model \(streak)")
            }
        }
    }
}
