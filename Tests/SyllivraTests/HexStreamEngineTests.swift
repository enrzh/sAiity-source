import Foundation
import Testing
@testable import Syllivra

@Suite struct HexWindowTranscriptTests {
    @Test func stablePartialsGrowOneWindow() {
        var t = HexWindowTranscript()
        let changed1 = t.update(segment: 0, text: "so the plan")
        #expect(changed1)
        let changed2 = t.update(segment: 0, text: "so the plan for today")
        #expect(changed2)
        #expect(t.text == "so the plan for today")
    }

    @Test func finalSegmentKeepsShownWordsAndTakesItsTailAndMark() {
        var t = HexWindowTranscript()
        t.update(segment: 0, text: "so the plan for today")
        t.update(segment: 0, text: "So the plan for today is the release.")
        #expect(t.text == "so the plan for today is the release.")
        var u = HexWindowTranscript()
        u.update(segment: 0, text: "so the plan for today is the release")
        u.update(segment: 0, text: "So the plan for today is the release.")
        #expect(u.text == "so the plan for today is the release.")
    }

    @Test func neverShrinksOrRewrites() {
        var t = HexWindowTranscript()
        t.update(segment: 0, text: "one two three")
        let changed3 = t.update(segment: 0, text: "one two")
        #expect(!changed3)
        #expect(t.text == "one two three")
        t.update(segment: 0, text: "won too tree four")
        #expect(t.text == "one two three four")
    }

    @Test func windowsJoinAndEarlierOnesFreeze() {
        var t = HexWindowTranscript()
        t.update(segment: 0, text: "first window")
        t.update(segment: 1, text: "second")
        #expect(t.text == "first window second")
        let changed4 = t.update(segment: 0, text: "first window grew late")
        #expect(!changed4)
        #expect(t.droppedLateUpdates == 1)
        #expect(t.text == "first window second")
    }

    @Test func emptyLaterWindowStillLetsEarlierGrow() {
        var t = HexWindowTranscript()
        t.update(segment: 0, text: "hello")
        t.update(segment: 1, text: "")
        let changed5 = t.update(segment: 0, text: "Hello there.")
        #expect(changed5)
        t.update(segment: 1, text: "next")
        #expect(t.text == "hello there. next")
    }

    @Test func spacelessScriptsExtendByCharacter() {
        var t = HexWindowTranscript()
        t.update(segment: 0, text: "今天我们")
        t.update(segment: 0, text: "今天我們讨论发布。")
        #expect(t.text == "今天我们讨论发布。")
    }

    /// The property the reconciler depends on: every callback starts with the
    /// previous one.
    @Test func cumulativeTextIsAppendOnlyUnderRandomRevisions() {
        var rng = SystemRandomNumberGenerator()
        let words = ["alpha", "beta", "Gamma", "delta,", "epsilon.", "zeta"]
        for _ in 0..<200 {
            var t = HexWindowTranscript()
            var previous = ""
            var segment = 0
            for _ in 0..<40 {
                if Int.random(in: 0..<8, using: &rng) == 0 { segment += 1 }
                let count = Int.random(in: 0..<8, using: &rng)
                let text = (0..<count).map { _ in words.randomElement(using: &rng)! }.joined(separator: " ")
                t.update(segment: max(0, segment - Int.random(in: 0..<2, using: &rng)), text: text)
                #expect(t.text.hasPrefix(previous))
                previous = t.text
            }
        }
    }
}

@Suite struct HexLocalAPITests {
    @Test func parsesDiscoveryFile() throws {
        let api = try HexLocalAPI.parse(Data(#"{"port":51234,"token":"hex_x","apiVersion":3}"#.utf8))
        #expect(api.baseURL.absoluteString == "http://127.0.0.1:51234")
        #expect(api.token == "hex_x")
    }

    @Test func rejectsBrokenDiscoveryFile() {
        #expect(throws: HexEngineError.notInstalled) { try HexLocalAPI.parse(Data(#"{"port":0,"token":"x"}"#.utf8)) }
        #expect(throws: HexEngineError.notInstalled) { try HexLocalAPI.parse(Data("nope".utf8)) }
        #expect(throws: HexEngineError.notInstalled) {
            try HexLocalAPI.discover(discoveryFile: URL(fileURLWithPath: "/nonexistent/local-api.json"))
        }
    }

    @Test func missingHexFallsBackToBuiltInEngine() async throws {
        let fallback = RecordingEngine()
        let engine = PreferredEngine(
            primary: HexStreamEngine(discoveryFile: URL(fileURLWithPath: "/nonexistent/local-api.json")),
            fallback: fallback,
            primaryIsReachable: { false })
        try await engine.load { _ in }
        #expect(engine.isUsingFallback)
        #expect(fallback.loaded)
        #expect(await engine.wantsReload() == false)
    }

    @Test func fallbackReloadsOnceHexAppears() async throws {
        let engine = PreferredEngine(
            primary: HexStreamEngine(discoveryFile: URL(fileURLWithPath: "/nonexistent/local-api.json")),
            fallback: RecordingEngine(),
            primaryIsReachable: { true })
        try await engine.load { _ in }
        #expect(await engine.wantsReload())
    }

    /// Live check against a running Hex. Point SYLLIVRA_HEX_DISCOVERY at a
    /// discovery file and SYLLIVRA_HEX_WAV at 16 kHz mono speech.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SYLLIVRA_HEX_DISCOVERY"] != nil))
    func liveStreamAgainstRunningHex() async throws {
        let env = ProcessInfo.processInfo.environment
        let engine = HexStreamEngine(discoveryFile: URL(fileURLWithPath: env["SYLLIVRA_HEX_DISCOVERY"]!),
                                     requiresLivePartials: false)
        try await engine.load { print("SYLLIVRA_HEX progress", $0) }
        let samples = try Self.wavSamples(URL(fileURLWithPath: env["SYLLIVRA_HEX_WAV"]!))
        let log = PartialLog()
        await engine.reset()
        await engine.setPartial { log.add($0) }
        let started = Date()
        var offset = 0
        let chunk = 1_600  // 100 ms
        while offset < samples.count {
            let end = min(samples.count, offset + chunk)
            try await engine.process(Array(samples[offset..<end]))
            offset = end
            try await Task.sleep(for: .milliseconds(100))  // real time
        }
        let final = await engine.finishSession() ?? ""
        await engine.teardown()
        let firstText = log.firstAt.map { $0.timeIntervalSince(started) } ?? -1
        print("SYLLIVRA_HEX model=\(engine.modelName ?? "?") partials=\(log.count) firstTextAfter=\(String(format: "%.2f", firstText))s")
        print("SYLLIVRA_HEX final=\(final)")
        #expect(!final.isEmpty)
        #expect(log.appendOnly)
    }

    static func wavSamples(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        // 16-bit PCM WAV: find the "data" chunk.
        var index = 12
        while index + 8 <= data.count {
            let id = String(decoding: data[index..<index + 4], as: UTF8.self)
            let size = Int(data[index + 4]) | Int(data[index + 5]) << 8 | Int(data[index + 6]) << 16 | Int(data[index + 7]) << 24
            if id == "data" {
                let body = data[(index + 8)..<min(data.count, index + 8 + size)]
                return body.withUnsafeBytes { raw in
                    raw.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32_768 }
                }
            }
            index += 8 + size
        }
        return []
    }
}

private final class PartialLog: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ""
    private(set) var count = 0
    private(set) var firstAt: Date?
    private(set) var appendOnly = true
    func add(_ text: String) {
        lock.withLock {
            if !text.hasPrefix(last) { appendOnly = false }
            if firstAt == nil { firstAt = Date() }
            last = text
            count += 1
        }
    }
}

private final class RecordingEngine: FluidStreamingEngine, @unchecked Sendable {
    let sampleRate: Double = 16_000
    private(set) var loaded = false
    func load(progress: @escaping @Sendable (String) -> Void) async throws { loaded = true }
    func reset() async {}
    func setPartial(_ callback: @escaping @Sendable (String) -> Void) async {}
    func process(_ samples: [Float]) async throws {}
    func finishSession() async -> String? { nil }
    func teardown() async {}
}

@Suite("Hex status on the Models page")
struct HexModelsRowTests {
    @Test func onlyReadyCountsAsUsingHex() {
        #expect(ModelsPane.hexUsed(.ready(model: "parakeet")))
        for other: HexAvailability in [.notInstalled, .notRunning, .noLiveText(model: "cohere"), .unavailable("busy")] {
            #expect(!ModelsPane.hexUsed(other))
        }
    }

    @Test func descriptionNamesTheModelAndTheFallback() {
        #expect(ModelsPane.hexDescription(.noLiveText(model: "cohere-nano")).contains("cohere-nano"))
        #expect(ModelsPane.hexDescription(.ready(model: "parakeet")).contains("parakeet"))
    }
}
