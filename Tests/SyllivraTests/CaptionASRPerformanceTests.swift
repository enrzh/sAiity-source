import AVFoundation
import CryptoKit
import FluidAudio
import Foundation
import Testing

@testable import Syllivra

/// Opt in with SYLLIVRA_CAPTION_BENCHMARK_DIR=/absolute/fixtures and filter this
/// suite. Audio is paced at real time by default so first-text latency and
/// backlog describe the live caption path, not a burst-decoding stress test.
@Suite(.serialized)
struct CaptionASRPerformanceTests {
    @Test("caption evidence uses the production mixed-language and output-script procedure")
    func pql7CaptionTranslationProcedure() async {
        let english = "Please check the invoice before continuing with the meeting today."
        let japanese = "日本語の字幕を確認してください。"
        let engine = TranslationProcedureTests.Engine()
        engine.outputs = ["Please check the Japanese subtitles."]
        let mixed = Observation(started: .now, translator: engine, target: "en")
        mixed.append(.init(text: english + " " + japanese, isFinal: true))
        _ = await mixed.translationMetrics()
        #expect(engine.inputs.map(\.source) == ["ja"])
        #expect(engine.inputs.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) } == [japanese])
        #expect(mixed.translatedText() == english + " Please check the Japanese subtitles.")

        let traditional = "我們今天需要檢查這張發票並討論會議安排。"
        let variantEngine = TranslationProcedureTests.Engine()
        variantEngine.outputs = [traditional]
        let variant = Observation(started: .now, translator: variantEngine, target: "zh-Hant")
        variant.append(.init(text: "我们今天需要检查这张发票并讨论会议安排。", isFinal: true))
        _ = await variant.translationMetrics()
        #expect(variantEngine.inputs.count == 1)
        #expect(variant.translatedText() == traditional)
    }

    private final class EvidenceTranslator: Translating, Sendable {
        let name = "Synthetic evidence translator"
        let output: String?
        init(output: String?) { self.output = output }
        func prepare(from: String, to: String, progress: @escaping @Sendable (String) -> Void) async throws {}
        func translate(_ text: String, from: String, to: String) async throws -> String? { output }
        func stop() async {}
    }

    @Test("target caption evidence measures first output, final output and post-ASR drain separately")
    func targetLatencyEvidence() async throws {
        let started = ContinuousClock.now.advanced(by: .seconds(-1))
        let observation = Observation(started: started, translator: EvidenceTranslator(output: "Hallo Welt."), target: "de")
        observation.append(.init(text: "Hello world.", isFinal: true))
        let metrics = await observation.translationMetrics()
        let first = try #require(metrics["firstTargetSeconds"] as? Double)
        let final = try #require(metrics["targetFinalSeconds"] as? Double)
        let drain = try #require(metrics["translationDrainSeconds"] as? Double)
        #expect(first >= 1)
        #expect(final >= first)
        #expect(drain >= 0)
        #expect(observation.translatedText() == "Hallo Welt.")
        #expect(observation.snapshot().finalText == "Hello world.")

        let declined = Observation(started: started, translator: EvidenceTranslator(output: nil), target: "de")
        declined.append(.init(text: "Hello world.", isFinal: true))
        let failed = await declined.translationMetrics()
        #expect(failed["firstTargetSeconds"] is NSNull)
        #expect(failed["targetFinalSeconds"] is NSNull)
        #expect(failed["translationSkipped"] as? Int == 1)
    }

    private static func requested(_ name: String) -> Bool {
        let models = ProcessInfo.processInfo.environment["SYLLIVRA_CAPTION_BENCHMARK_MODELS"] ?? "nemotron"
        return models.split(separator: ",").contains(Substring(name))
    }
    private struct BenchmarkError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private struct Fixture {
        let name: String
        let samples: [Float]
        let expectedText: String?
        let expectedLanguages: [String]?
        let maxWER: Double?
        let expectedTranslations: [String: CaptionBenchmarkFixture.TranslationReference]?
        let scoring: [String: String]?
    }

    private struct Snapshot {
        let chunks: [TranscriptChunk]
        let firstVolatileSeconds: Double?
        let firstFinalSeconds: Double?

        var finalText: String {
            chunks.filter { $0.isFinal }.reduce("") { CaptionTextMerger.concatenate($0, $1.text) }
        }
    }

    private final class Observation: @unchecked Sendable {
        private let lock = NSLock()
        private let started: ContinuousClock.Instant
        private var chunks: [TranscriptChunk] = []
        private var firstVolatile: Double?
        private var firstFinal: Double?
        private let translator: (any Translating)?
        private let target: String
        private let gate = TranslationInferenceGate()
        private var translationTasks: [Task<Void, Never>] = []
        private var pendingTranslations = 0
        private var skippedTranslations = 0
        private var translationFailures = 0
        private var translatedLines = 0
        private var gateWaitSeconds = 0.0
        private var translatedOutput: [Int: String] = [:]
        private var firstTarget: Double?
        private var targetFinal: Double?

        init(started: ContinuousClock.Instant, translator: (any Translating)?, target: String) {
            self.started = started
            self.translator = translator
            self.target = target
        }

        func append(_ chunk: TranscriptChunk) {
            let text = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let seconds = Self.seconds(started.duration(to: .now))
            lock.withLock {
                chunks.append(chunk)
                if chunk.isFinal {
                    firstFinal = firstFinal ?? seconds
                } else {
                    firstVolatile = firstVolatile ?? seconds
                }
                if chunk.isFinal, let translator {
                    guard pendingTranslations < 4 else { skippedTranslations += 1; return }
                    pendingTranslations += 1
                    let queued = ContinuousClock.now
                    let index = translationTasks.count
                    translationTasks.append(Task { [self] in
                        defer { lock.withLock { pendingTranslations -= 1 } }
                        do {
                            let output = try await gate.run { [self] () async throws -> String? in
                                let wait = Self.seconds(queued.duration(to: .now))
                                lock.withLock { gateWaitSeconds += wait }
                                let source = LanguageDetector.sourceLanguage(in: text) ?? "auto"
                                let spans = CaptionLanguageSpanDetector.analyze(text, fallbackLanguage: source)
                                // Match AppDelegate's committed-caption procedure, including
                                // uncertain/mixed sources and explicit output scripts.
                                let regions: [TranslationRegion] = CaptionLanguageSpanDetector.isMixed(spans)
                                    ? spans.map { .init(text: $0.text, source: $0.language ?? "auto") }
                                    : [.init(text: text, source: spans.first?.language ?? "auto")]
                                return try await TranslationProcedure.translate(regions, to: target, engine: translator)
                            }
                            lock.withLock {
                                if let output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    translatedLines += 1
                                    translatedOutput[index] = output
                                    let completed = Self.seconds(started.duration(to: .now))
                                    firstTarget = firstTarget ?? completed
                                    targetFinal = completed
                                } else { skippedTranslations += 1 }
                            }
                        } catch { lock.withLock { translationFailures += 1 } }
                    })
                }
            }
        }

        func translationMetrics(drainStarted: ContinuousClock.Instant = .now) async -> [String: Any] {
            let tasks = lock.withLock { translationTasks }
            for task in tasks { await task.value }
            return lock.withLock { ["translatedLines": translatedLines, "translationSkipped": skippedTranslations,
                                    "translationFailures": translationFailures, "translationGateWaitSeconds": gateWaitSeconds,
                                    "firstTargetSeconds": firstTarget ?? NSNull(), "targetFinalSeconds": targetFinal ?? NSNull(),
                                    "translationDrainSeconds": Self.seconds(drainStarted.duration(to: .now))] }
        }

        func snapshot() -> Snapshot {
            lock.withLock {
                Snapshot(chunks: chunks,
                         firstVolatileSeconds: firstVolatile,
                         firstFinalSeconds: firstFinal)
            }
        }

        func translatedText() -> String {
            lock.withLock { translatedOutput.keys.sorted().reduce("") { CaptionTextMerger.concatenate($0, translatedOutput[$1]!) } }
        }

        private static func seconds(_ duration: Duration) -> Double {
            let components = duration.components
            return Double(components.seconds)
                + Double(components.attoseconds) / 1_000_000_000_000_000_000
        }
    }

    /// The diarizer beside one benchmark run, wired as the app wires it.
    final class SpeakerRun: @unchecked Sendable {
        let sink = CaptionSpeakerSink()
        private let lock = NSLock()
        private var tracker: CaptionSpeakerTracker?
        private var loading: Task<Void, Never>?
        private var frames = 0
        private var slots: Set<Int> = []
        private var failures = 0
        private(set) var offset: Double?
        private var through = 0.0

        init() { sink.reset() }

        func start() {
            loading = Task.detached(priority: .utility) { [self] in
                do {
                    let engine = try CaptionSpeakerTracker.installedEngine()
                    let tracker = sink.attach { offset in
                        CaptionSpeakerTracker(engine: engine, offset: offset, onFrames: { [self] new in
                            lock.withLock {
                                frames += new.count
                                for frame in new where frame.speakers.count == 1 { slots.insert(frame.speakers[0]) }
                                through = new.last?.end ?? through
                            }
                        }, onFailure: { [self] _ in lock.withLock { failures += 1 } })
                    }
                    lock.withLock { self.tracker = tracker; self.offset = tracker.offset }
                } catch { lock.withLock { failures += 1 } }
            }
        }

        var confirmedThrough: Double { lock.withLock { through } }

        func stop() async {
            await loading?.value
            sink.detach()
            await lock.withLock { tracker }?.stop()
        }

        func summary() -> (offset: Double?, frames: Int, voices: Int, failures: Int) {
            lock.withLock { (offset, frames, slots.count, failures) }
        }
    }

    private final class MetricsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: StreamingASRMetrics?

        func reset() {
            lock.withLock { value = nil }
        }

        func set(_ metrics: StreamingASRMetrics) {
            lock.withLock { value = metrics }
        }

        func snapshot() -> StreamingASRMetrics? {
            lock.withLock { value }
        }
    }

    /// Uses the production FluidAudio manager directly, but only after the
    /// fixture harness has verified that the requested model is already local.
    private final class InstalledNemotron: FluidStreamingEngine, @unchecked Sendable {
        let sampleRate = 16_000.0
        let restartsMidSession = true
        let directory: URL
        let manager = StreamingNemotronMultilingualAsrManager()

        init(directory: URL) { self.directory = directory }

        func load(progress: @escaping @Sendable (String) -> Void) async throws {
            try await manager.loadModels(from: directory)
            // SYLLIVRA_CAPTION_BENCHMARK_LANGUAGE pins the model's language
            // prompt (e.g. ja-JP); unset is the app's auto.
            let env = ProcessInfo.processInfo.environment
            await manager.setLanguage(env["SYLLIVRA_CAPTION_BENCHMARK_LANGUAGE"])
            if env["SYLLIVRA_CAPTION_BENCHMARK_FORCED_PREFIX"] == "1" { await manager.setForcedPrefix(true) }
        }

        func reset() async {
            await manager.reset()
            await manager.setLanguage(ProcessInfo.processInfo.environment["SYLLIVRA_CAPTION_BENCHMARK_LANGUAGE"])
            fed = 0
            heard = []
            oracle = Self.oracleSwitches()
            said.clear()
        }

        /// Text of the utterances before the last `restart`, so the session's
        /// cumulative text keeps growing across recognizer resets.
        private let said = LockedText()
        final class LockedText: @unchecked Sendable {
            private let lock = NSLock()
            private var prefix = "", last = ""
            private var snapshots: [(fed: Int, text: String)] = []
            var fed = 0
            func partial(_ text: String) -> String {
                lock.withLock { last = text; snapshots.append((fed, text)); return Self.join(prefix, text) }
            }
            /// Ends the utterance with what it had written by `sample`.
            func commit(asOf sample: Int) {
                lock.withLock {
                    prefix = Self.join(prefix, snapshots.last { $0.fed <= sample }?.text ?? "")
                    last = ""; snapshots.removeAll()
                }
            }
            func commit(_ final: String?) { lock.withLock { prefix = Self.join(prefix, final ?? last); last = ""; snapshots.removeAll() } }
            func clear() { lock.withLock { prefix = ""; last = ""; snapshots.removeAll(); fed = 0 } }
            func whole(_ final: String?) -> String { lock.withLock { Self.join(prefix, final ?? last) } }
            static func join(_ a: String, _ b: String) -> String { a.isEmpty ? b : (b.isEmpty ? a : a + " " + b) }
        }

        func setPartial(_ callback: @escaping @Sendable (String) -> Void) async {
            let said = said
            await manager.setPartialCallback { callback(said.partial($0)) }
        }

        /// SYLLIVRA_ORACLE_SWITCHES="0.30:en,3.49:ja": set the language
        /// prompt at those seconds of audio (plus SYLLIVRA_ORACLE_DELAY), to
        /// measure what a per-speaker language could give at best.
        private var fed = 0
        private var heard: [Float] = []
        private let oracleDelay = ProcessInfo.processInfo.environment["SYLLIVRA_ORACLE_DELAY"].flatMap(Double.init) ?? 0
        private var oracle = InstalledNemotron.oracleSwitches()
        private static func oracleSwitches() -> [(at: Double, language: String)] {
            let env = ProcessInfo.processInfo.environment
            let delay = env["SYLLIVRA_ORACLE_DELAY"].flatMap(Double.init) ?? 0
            return (env["SYLLIVRA_ORACLE_SWITCHES"] ?? "").split(separator: ",").compactMap { item in
                let f = item.split(separator: ":")
                guard f.count == 2, let at = Double(f[0]) else { return nil }
                return (at + delay, String(f[1]))
            }
        }

        func process(_ samples: [Float]) async throws {
            while let next = oracle.first, next.at <= Double(fed) / 16_000 {
                oracle.removeFirst()
                if next.language == "reset" || next.language == "refeed" {
                    // A fresh recognizer state for the next turn. "refeed"
                    // hears the audio since the true boundary again, as the
                    // app would after noticing the turn late.
                    if next.language == "refeed", let keep = ProcessInfo.processInfo.environment["SYLLIVRA_ORACLE_KEEP"].flatMap(Double.init) {
                        // Keep only what the old state had written `keep`
                        // seconds past the boundary; the rest is heard again.
                        said.commit(asOf: Int((next.at - oracleDelay + keep) * 16_000))
                    } else {
                        said.commit(try? await manager.finish())
                    }
                    await manager.reset()
                    if next.language == "refeed" {
                        let from = min(heard.count, max(0, Int((next.at - oracleDelay) * 16_000)))
                        if from < heard.count { _ = try await manager.process(samples: Array(heard[from...])) }
                    }
                    continue
                }
                await manager.setLanguage(next.language == "auto" ? nil : BuiltInLanguages.prompt(for: next.language))
            }
            fed += samples.count
            said.fed = fed
            heard += samples
            _ = try await manager.process(samples: samples)
        }

        func finishSession() async -> String? { said.whole(try? await manager.finish()) }
        func teardown() async { await manager.cleanup() }
        func detectedLanguage() async -> String? { await manager.detectedLanguage() }
    }

    private func fixtures(in directory: URL) throws -> [Fixture] {
        let manifest = try CaptionBenchmarkManifest.load(from: directory)
        let urls = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard (1...12).contains(urls.count) else {
            throw BenchmarkError("Expected 1...12 WAV fixtures in \(directory.path)")
        }

        return try urls.map { url in
            let file = try AVAudioFile(forReading: url)
            guard file.fileFormat.sampleRate == 16_000,
                  file.fileFormat.channelCount == 1,
                  file.fileFormat.commonFormat == .pcmFormatFloat32,
                  file.length > 0,
                  file.length <= 16_000 * 60 else {
                throw BenchmarkError("\(url.lastPathComponent): expected mono Float32 16 kHz WAV, 0 < duration <= 60s")
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                frameCapacity: AVAudioFrameCount(file.length)) else {
                throw BenchmarkError("Cannot allocate PCM buffer for \(url.lastPathComponent)")
            }
            try file.read(into: buffer)
            guard buffer.frameLength > 0,
                  let channel = buffer.floatChannelData?[0] else {
                throw BenchmarkError("No Float32 PCM in \(url.lastPathComponent)")
            }
            let samples = Array(UnsafeBufferPointer(start: channel,
                                                     count: Int(buffer.frameLength)))
            guard samples.allSatisfy(\.isFinite) else {
                throw BenchmarkError("Non-finite samples in \(url.lastPathComponent)")
            }
            let metadata = manifest[url.lastPathComponent]
            return Fixture(name: url.lastPathComponent,
                           samples: samples,
                           expectedText: metadata?.expectedText,
                           expectedLanguages: metadata?.expectedLanguages,
                           maxWER: metadata?.maxWER, expectedTranslations: metadata?.expectedTranslations,
                           scoring: metadata?.scoring)
        }
    }

    private static func audioBuffer(_ samples: ArraySlice<Float>) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                   sampleRate: 16_000,
                                   channels: 1,
                                   interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                      frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() {
            buffer.floatChannelData![0][index] = sample
        }
        return buffer
    }


    private static func durationSeconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds)
            + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }

    private static func record(_ fields: [String: Any]) throws {
        var fields = fields
        fields["configuration"] = try Self.benchmarkConfiguration(profile: "captions")
        let data = try JSONSerialization.data(withJSONObject: fields,
                                               options: [.sortedKeys])
        print("SYLLIVRA_CAPTION_BENCHMARK " + String(decoding: data, as: UTF8.self))
    }

    private static func stream(_ samples: [Float],
                               to backend: StreamingASRBackend,
                               alongside speakers: CaptionSpeakerSink? = nil) async throws {
        let chunkSamples = 3_200 // 200 ms of the 16 kHz capture format.
        let paced = ProcessInfo.processInfo.environment["SYLLIVRA_CAPTION_BENCHMARK_REALTIME"] != "0"
        var offset = 0
        while offset < samples.count {
            try Task.checkCancellation()
            let end = min(offset + chunkSamples, samples.count)
            let buffer = audioBuffer(samples[offset..<end])
            backend.feed(buffer)
            speakers?.feed(buffer)
            offset = end
            if paced, offset < samples.count {
                try await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private static func run(_ fixture: Fixture,
                            model: String,
                            run: Int,
                            backend: StreamingASRBackend,
                            metrics: MetricsBox,
                            translator: (any Translating)?, target: String) async throws {
        let started = ContinuousClock.now
        let observation = Observation(started: started, translator: translator, target: target)
        metrics.reset()
        try await backend.start { observation.append($0) }
        // Speaker separation as the app runs it: loaded beside the running
        // recogniser, attached at the audio clock's current point.
        let speakers = try Self.benchmarkConfiguration(profile: "captions")["speakers"] as? String == "on"
            ? SpeakerRun() : nil
        speakers?.start()
        do {
            try await stream(fixture.samples, to: backend, alongside: speakers?.sink)
        } catch {
            await backend.stop()
            await speakers?.stop()
            throw error
        }
        let speakerLag = speakers.map { Double(fixture.samples.count) / 16_000 - $0.confirmedThrough }
        let stopStarted = ContinuousClock.now
        await backend.stop()
        let finalizationSeconds = durationSeconds(stopStarted.duration(to: .now))
        let speakerStopStarted = ContinuousClock.now
        await speakers?.stop()
        let speakerStopSeconds = durationSeconds(speakerStopStarted.duration(to: .now))
        let translationDrainStarted = ContinuousClock.now

        let snapshot = observation.snapshot()
        guard !snapshot.finalText.isEmpty else {
            throw BenchmarkError("\(fixture.name): \(model) emitted no final caption")
        }

        var fields: [String: Any] = [
            "model": model,
            "phase": "warm_live_stream",
            "fixture": fixture.name,
            "run": run,
            "audioSeconds": Double(fixture.samples.count) / 16_000,
            "outputChars": snapshot.finalText.count,
            "outputSHA256": Self.outputHash(snapshot.finalText),
            "finalRegions": snapshot.chunks.filter { $0.isFinal }.count,
            "physicalMemoryBytes": MemoryPolicy.physicalFootprint(),
            "firstVolatileSeconds": snapshot.firstVolatileSeconds ?? NSNull(),
            "firstFinalSeconds": snapshot.firstFinalSeconds ?? NSNull(),
            "finalizationSeconds": finalizationSeconds,
            "elapsedSeconds": durationSeconds(started.duration(to: .now)),
        ]
        let translationMetrics = await observation.translationMetrics(drainStarted: translationDrainStarted)
        fields.merge(translationMetrics, uniquingKeysWith: { _, new in new })
        fields["translationEngine"] = ProcessInfo.processInfo.environment["SYLLIVRA_CAPTION_BENCHMARK_TRANSLATION"] ?? "off"
        if translator != nil {
            let output = observation.translatedText()
            fields["outputSHA256"] = Self.outputHash(output)
            let language = LanguageDetector.languageCode(in: output, minimumCharacters: 8) ?? "und"
            let languages = CaptionLanguageSpanDetector.analyze(output, fallbackLanguage: language).map { $0.language ?? "und" }
            fields.merge(try Self.translationFields(reference: fixture.expectedTranslations?[target],
                output: output, target: target, languages: languages), uniquingKeysWith: { _, new in new })
        }
        if let speakers {
            let summary = speakers.summary()
            fields["speakerAttachOffsetSeconds"] = summary.offset ?? NSNull()
            fields["speakerFrames"] = summary.frames
            fields["speakerVoices"] = summary.voices
            fields["speakerFailures"] = summary.failures
            fields["speakerLagAtStreamEndSeconds"] = speakerLag ?? NSNull()
            fields["speakerStopSeconds"] = speakerStopSeconds
        }
        if translationMetrics["translationFailures"] as? Int != 0 {
            throw BenchmarkError("\(fixture.name): native translation failed")
        }
        if ProcessInfo.processInfo.environment["SYLLIVRA_BENCHMARK_INCLUDE_TEXT"] == "1" {
            fields["text"] = snapshot.finalText
        }
        if let expectedText = fixture.expectedText {
            let score = try Self.scoreFields(reference: expectedText, hypothesis: snapshot.finalText, scoring: fixture.scoring)
            fields.merge(score, uniquingKeysWith: { _, new in new })
            let wer = score["wer"] as! Double
            if let maxWER = fixture.maxWER, wer > maxWER {
                throw BenchmarkError("\(fixture.name): \(model) WER \(wer) exceeds max \(maxWER)")
            }
        }
        if let expectedLanguages = fixture.expectedLanguages {
            let fallback = LanguageDetector.languageCode(in: snapshot.finalText) ?? "und"
            let spans = CaptionLanguageSpanDetector.analyze(snapshot.finalText,
                                                             fallbackLanguage: fallback)
            let languages = spans.map { $0.language ?? "und" }
            fields["scoredLanguages"] = languages
            fields["languagePreserved"] = CaptionBenchmarkScorer.preservesLanguageSequence(
                expected: expectedLanguages, actual: languages)
        }
        if let asrMetrics = metrics.snapshot() {
            fields["realTimeFactor"] = asrMetrics.realTimeFactor
            fields["peakBacklogSeconds"] = asrMetrics.peakBacklogSeconds
            fields["droppedAudioSeconds"] = asrMetrics.droppedAudioSeconds
            fields["processedBatchCount"] = asrMetrics.processedBatchCount
            fields["overloadEvents"] = asrMetrics.overloadEvents
        } else {
            fields["realTimeFactor"] = NSNull()
            fields["peakBacklogSeconds"] = NSNull()
            fields["droppedAudioSeconds"] = NSNull()
            fields["processedBatchCount"] = NSNull()
            fields["overloadEvents"] = NSNull()
        }
        try record(fields)
    }

    /// Pace every fixture through one backend and record the result. Shared by
    /// both engines so the two are measured the same way: same fixtures, same
    /// chunking, same WER scorer, same metric set. A comparison where one side
    /// ran with different settings is not a comparison.
    private static func benchmark(model: String,
                                  coldPrepare: @Sendable () async throws -> [String: Any],
                                  inputs: [Fixture],
                                  backend: StreamingASRBackend,
                                  metrics: MetricsBox) async throws {
        let configuration = try Self.benchmarkConfiguration(profile: "captions")
        let runs = try #require(configuration["runs"] as? Int)
        let target = ProcessInfo.processInfo.environment["SYLLIVRA_CAPTION_BENCHMARK_TARGET"] ?? "de"
        let translator: (any Translating)?
        switch ProcessInfo.processInfo.environment["SYLLIVRA_CAPTION_BENCHMARK_TRANSLATION"] ?? "off" {
        case "off": translator = nil
        case "madlad":
            let metalLibraryRoot = URL(fileURLWithPath:
                ProcessInfo.processInfo.environment["SYLLIVRA_BENCHMARK_RESOURCE_ROOT"]
                ?? "\(FileManager.default.currentDirectoryPath)/.build/release/SyllivraTests.xctest/Contents/MacOS")
            guard MADLADTranslator.isDownloaded(),
                  TranslationPreflight.hasBundledMetalLibrary(resourceRoot: metalLibraryRoot) else {
                throw BenchmarkError("Installed MADLAD and test-bundle Metal resources required; downloads disabled")
            }
            translator = MADLADTranslator(metalLibraryRoot: metalLibraryRoot)
        default: throw BenchmarkError("Unsupported caption benchmark translation engine")
        }
        if translator != nil {
            for fixture in inputs {
                _ = try Self.translationFields(reference: fixture.expectedTranslations?[target],
                    output: "", target: target, languages: [])
            }
        }
        do {
            if let translator {
                let start = ContinuousClock.now
                try await translator.prepare(from: "auto", to: target) { _ in }
                try record(["model": model, "phase": "translation_prepare",
                            "seconds": durationSeconds(start.duration(to: .now)),
                            "physicalMemoryBytes": MemoryPolicy.physicalFootprint()])
            }
            let prepareStart = ContinuousClock.now
            try await backend.prepare { _ in }
            try record(try await coldPrepare().merging(
                ["model": model,
                 "phase": "cold_prepare",
                 "physicalMemoryBytes": MemoryPolicy.physicalFootprint(),
                 "seconds": durationSeconds(prepareStart.duration(to: .now))],
                uniquingKeysWith: { _, new in new }))
            for fixture in inputs {
                for run in 1...runs {
                    // Qualified: the loop variable `run` shadows the method.
                    try await Self.run(fixture, model: model, run: run,
                                       backend: backend, metrics: metrics, translator: translator, target: target)
                }
            }
        } catch {
            await backend.release()
            await translator?.stop()
            throw error
        }
        await backend.release()
        await translator?.stop()
    }

    @Test("Installed Nemotron live-caption latency and backlog benchmark",
          .enabled(if: requested("nemotron") && !(ProcessInfo.processInfo.environment["SYLLIVRA_CAPTION_BENCHMARK_DIR"] ?? "").isEmpty))
    func installedNemotronBenchmark() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["SYLLIVRA_CAPTION_BENCHMARK_DIR"])
        let inputs = try fixtures(in: URL(fileURLWithPath: path, isDirectory: true))
        let configuration = try Self.benchmarkConfiguration(profile: "captions")
        let chunkMs = try #require(configuration["chunkMs"] as? Int)
        guard chunkMs == SpeechModel.chunkMs else {
            throw BenchmarkError("Unsupported Nemotron chunk size: \(chunkMs); the app ships \(SpeechModel.chunkMs) ms")
        }
        let directory = SpeechModel.directory()
        for name in SpeechModel.requiredRuntimeFiles {
            guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) else {
                throw BenchmarkError("Missing installed Nemotron \(chunkMs) asset: \(name)")
            }
        }

        let model = "nemotron-\(chunkMs)"
        let metrics = MetricsBox()
        try await Self.benchmark(
            model: model,
            coldPrepare: { ["chunkMs": chunkMs] },
            inputs: inputs,
            backend: StreamingASRBackend(name: "Nemotron \(chunkMs) caption benchmark",
                                         engine: InstalledNemotron(directory: directory),
                                         onMetrics: { metrics.set($0) }),
            metrics: metrics)
    }

    static func benchmarkConfiguration(profile: String, environment env: [String: String] = ProcessInfo.processInfo.environment) throws -> [String: Any] {
        guard profile == "captions" else { throw BenchmarkError("Unsupported benchmark profile") }
        let prefix = "SYLLIVRA_CAPTION_BENCHMARK_"
        guard let chunk = Int(env[prefix + "CHUNK_MS"] ?? "\(SpeechModel.chunkMs)"),
              chunk == SpeechModel.chunkMs,
              let runs = Int(env[prefix + "RUNS"] ?? "3"),
              (1...10).contains(runs), ["0", "1"].contains(env[prefix + "REALTIME"] ?? "1") else {
            throw BenchmarkError("Unsupported benchmark tier, runs or realtime setting")
        }
        let speakers = env[prefix + "SPEAKERS"] ?? "off"
        guard ["off", "on"].contains(speakers) else { throw BenchmarkError("Unsupported speaker setting") }
        if speakers == "on", !CaptionSpeakerTracker.isInstalled {
            throw BenchmarkError("Install Speaker identification first; downloads disabled")
        }
        let translation = env[prefix + "TRANSLATION"] ?? "off"
        let target = translation == "off" ? nil : env[prefix + "TARGET"] ?? "de"
        guard ["off", "madlad"].contains(translation),
              target == nil || (!target!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !["auto", "und", "unknown"].contains(target!)) else {
            throw BenchmarkError("Explicit translation target is required")
        }
        return ["profile": profile, "language": "auto", "chunkMs": chunk, "runs": runs,
                "realtime": (env[prefix + "REALTIME"] != "0") as Any,
                "preview": NSNull(), "cleanup": "off", "cleanupModel": NSNull(),
                "translation": translation, "target": target as Any? ?? NSNull(), "speakers": speakers]
    }

    static func outputHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func scoreFields(reference: String, hypothesis: String, scoring: [String: String]?) throws -> [String: Any] {
        if let scoring {
            guard let language = scoring["language"], !language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !["auto", "und", "unknown"].contains(TranslationLanguage.baseCode(language)),
                  scoring["wordUnit"] == "natural-language", scoring["normalization"] == "nfc-grapheme-v1" else {
                throw BenchmarkError("Explicit reviewed language/word/grapheme scoring contract is required")
            }
        }
        let language = scoring?["language"]
        var fields: [String: Any] = [
            "wer": CaptionBenchmarkScorer.wordErrorRate(reference: reference, hypothesis: hypothesis, language: language),
            "cer": CaptionBenchmarkScorer.characterErrorRate(reference: reference, hypothesis: hypothesis),
            "missingWords": CaptionBenchmarkScorer.wordErrors(reference: reference, hypothesis: hypothesis, language: language).deletions]
        if let scoring { fields["scoring"] = scoring }
        return fields
    }

    static func translationFields(reference: CaptionBenchmarkFixture.TranslationReference?,
                                  output: String, target: String, languages: [String]) throws -> [String: Any] {
        guard let reference, reference.reviewed, !reference.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BenchmarkError("Explicit reviewed target reference is required")
        }
        if let scoring = reference.scoring, scoring["language"] != target {
            throw BenchmarkError("Reviewed target scoring language differs from requested target")
        }
        let alternatives = reference.alternatives ?? []
        let texts = [reference.text] + alternatives
        guard (reference.alternatives == nil || !alternatives.isEmpty), alternatives.count <= 8,
              Set(texts).count == texts.count,
              texts.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw BenchmarkError("Invalid reviewed reference alternatives")
        }
        let scores = try texts.map { try scoreFields(reference: $0, hypothesis: output, scoring: reference.scoring) }
        let best = scores.min {
            let left = $0["wer"] as! Double, right = $1["wer"] as! Double
            return left == right ? ($0["cer"] as! Double) < ($1["cer"] as! Double) : left < right
        }!
        let targetParts = target.replacingOccurrences(of: "_", with: "-").lowercased().split(separator: "-")
        let script = targetParts.first == "zh" ? targetParts.first(where: { $0 == "hans" || $0 == "hant" }) : nil
        let tagsPreserved = !languages.isEmpty && languages.allSatisfy { language in
            guard TranslationLanguage.isSame(language, as: target) else { return false }
            guard let script else { return true }
            return language.replacingOccurrences(of: "_", with: "-").lowercased().split(separator: "-").contains(script)
        }
        var fields: [String: Any] = ["target": target,
            "translationReferenceSHA256": outputHash(reference.text),
            "translationWER": best["wer"]!, "translationCER": best["cer"]!,
            "translationMissingWords": best["missingWords"]!, "targetLanguagePreserved": tagsPreserved,
            "targetVariantPreserved": TranslationLanguage.satisfiesOutputVariant(in: output, target: target)]
        if reference.alternatives != nil { fields["translationReferencesSHA256"] = outputHash(texts.map(outputHash).joined(separator: "\n")) }
        if let scoring = reference.scoring { fields["translationScoring"] = scoring }
        return fields
    }

    @Test("PQL7 language evidence rejects unexplained extra or unknown spans")
    func pql7ExactLanguageSequence() {
        #expect(CaptionBenchmarkScorer.preservesLanguageSequence(expected: ["de", "en"], actual: ["de-DE", "de", "en-US"]))
        for actual in [["fr", "de", "en"], ["de", "fr", "en"], ["de", "en", "fr"], ["de", "und", "en"], ["de", "auto", "en"], ["de", "en", "de"]] {
            #expect(!CaptionBenchmarkScorer.preservesLanguageSequence(expected: ["de", "en"], actual: actual))
        }
    }

    @Test("PQL7 scoring preserves canonical graphemes and real word omissions")
    func pql7CanonicalScoring() {
        for (reference, hypothesis) in [("café déjà", "cafe\u{301} de\u{301}ja\u{300}"), ("가 나", "\u{1100}\u{1161} 나"), ("が", "か\u{3099}")] {
            #expect(CaptionBenchmarkScorer.wordErrorRate(reference: reference, hypothesis: hypothesis) == 0)
            #expect(CaptionBenchmarkScorer.characterErrorRate(reference: reference, hypothesis: hypothesis) == 0)
            #expect(CaptionBenchmarkScorer.wordErrors(reference: reference, hypothesis: hypothesis).deletions == 0)
        }
        #expect(CaptionBenchmarkScorer.wordErrors(reference: "café très bon", hypothesis: "cafe\u{301} bon").deletions == 1)
        #expect(CaptionBenchmarkScorer.characterErrorRate(reference: "कि", hypothesis: "क") == 1)
    }

    @Test("PQL7 script targets require their own outcome")
    func pql7TargetVariant() throws {
        let reference = CaptionBenchmarkFixture.TranslationReference(text: "學校", reviewed: true)
        for languages in [["zh"], ["zh-Hans"], ["zh-Hant", "zh-Hans"]] {
            let fields = try Self.translationFields(reference: reference, output: "學校", target: "zh-Hant", languages: languages)
            #expect(fields["targetLanguagePreserved"] as? Bool == false)
        }
        let fields = try Self.translationFields(reference: reference, output: "學校", target: "zh-Hant", languages: ["zh-Hant"])
        #expect(fields["targetLanguagePreserved"] as? Bool == true)
    }

    @Test("PQL7 optional reviewed alternatives survive decoding and score independently")
    func pql7ReviewedAlternatives() throws {
        let data = Data(#"{"text":"Hello world","reviewed":true,"alternatives":["Hi world"]}"#.utf8)
        let reference = try JSONDecoder().decode(CaptionBenchmarkFixture.TranslationReference.self, from: data)
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(reference)) as? [String: Any])
        #expect(encoded["alternatives"] as? [String] == ["Hi world"])
        let fields = try Self.translationFields(reference: reference, output: "Hi world", target: "en", languages: ["en"])
        #expect(fields["translationWER"] as? Double == 0)
        #expect(fields["translationCER"] as? Double == 0)
        #expect(fields["translationMissingWords"] as? Int == 0)
        #expect(fields["translationReferenceSHA256"] as? String == SHA256.hash(data: Data("Hello world".utf8)).map { String(format: "%02x", $0) }.joined())
        #expect(fields["translationReferencesSHA256"] is String)
    }

    @Test("PQL7 reviewed Korean contract counts missing words rather than Hangul scalars")
    func pql7ReviewedWordContract() throws {
        let data = Data(#"{"text":"안녕하세요 세계","reviewed":true,"scoring":{"language":"ko","wordUnit":"natural-language","normalization":"nfc-grapheme-v1"}}"#.utf8)
        let reference = try JSONDecoder().decode(CaptionBenchmarkFixture.TranslationReference.self, from: data)
        let fields = try Self.translationFields(reference: reference, output: "안녕하세요", target: "ko", languages: ["ko"])
        #expect(fields["translationMissingWords"] as? Int == 1)
        #expect(fields["translationWER"] as? Double == 0.5)
        #expect((fields["translationScoring"] as? [String: String])?["language"] == "ko")
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(reference)) as? [String: Any])
        #expect((encoded["scoring"] as? [String: String])?["normalization"] == "nfc-grapheme-v1")
        let legacy = CaptionBenchmarkFixture.TranslationReference(text: "안녕하세요 세계", reviewed: true)
        let old = try Self.translationFields(reference: legacy, output: "안녕하세요", target: "ko", languages: ["ko"])
        #expect(old["translationMissingWords"] as? Int == 2)
        #expect(old["translationScoring"] == nil)
    }

    @Test("reviewed target scoring is separate from source recognition")
    func reviewedTargetScoring() throws {
        let reference = CaptionBenchmarkFixture.TranslationReference(text: "Hello world", reviewed: true)
        let fields = try Self.translationFields(reference: reference, output: "Hello world", target: "en", languages: ["en-US"])
        #expect(fields["translationWER"] as? Double == 0)
        #expect(fields["translationMissingWords"] as? Int == 0)
        #expect(fields["targetLanguagePreserved"] as? Bool == true)
        #expect(fields["wer"] == nil)
        #expect(fields["translationReferenceSHA256"] as? String == SHA256.hash(data: Data(reference.text.utf8)).map { String(format: "%02x", $0) }.joined())
        let wrongLanguage = try Self.translationFields(reference: reference, output: "Hello world", target: "de", languages: ["en"])
        #expect(wrongLanguage["targetLanguagePreserved"] as? Bool == false)
        #expect(throws: BenchmarkError.self) {
            try Self.translationFields(reference: nil, output: "Hello world", target: "en", languages: ["en"])
        }
        #expect(throws: BenchmarkError.self) {
            try Self.translationFields(reference: .init(text: "Hello world", reviewed: false), output: "Hello world", target: "en", languages: ["en"])
        }
    }

    @Test("optional reviewed translation references decode without altering source metadata")
    func reviewedTargetManifest() throws {
        let data = Data(#"{"audio":"fixture.wav","expectedText":"Hallo Welt","expectedLanguages":["de"],"expectedTranslations":{"en":{"text":"Hello world","reviewed":true}}}"#.utf8)
        let fixture = try JSONDecoder().decode(CaptionBenchmarkFixture.self, from: data)
        #expect(fixture.expectedText == "Hallo Welt")
        #expect(fixture.expectedLanguages == ["de"])
        #expect(fixture.expectedTranslations?["en"]?.reviewed == true)
        let legacy = try JSONDecoder().decode(CaptionBenchmarkFixture.self, from: Data(#"{"audio":"fixture.wav"}"#.utf8))
        #expect(legacy.expectedTranslations == nil)
    }

    @Test("Optional product duration and condition survive manifest decoding without changing legacy fixture shape")
    func productFixtureMetadataRoundTrips() throws {
        let fixture = try JSONDecoder().decode(CaptionBenchmarkFixture.self,
            from: Data(#"{"audio":"synthetic.wav","condition":"clean","durationSeconds":5.25}"#.utf8))
        let fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture)) as? [String: Any])
        #expect(fields["condition"] as? String == "clean")
        #expect(fields["durationSeconds"] as? Double == 5.25)
        let legacy = try JSONDecoder().decode(CaptionBenchmarkFixture.self, from: Data(#"{"audio":"legacy.wav"}"#.utf8))
        let old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        #expect(old["condition"] == nil && old["durationSeconds"] == nil)
    }

    @Test("canonical benchmark configuration preserves tier and installed processing selection")
    func benchmarkConfigurationFields() throws {
        let translated = try Self.benchmarkConfiguration(profile: "captions", environment: [
            "SYLLIVRA_CAPTION_BENCHMARK_CHUNK_MS": "1120",
            "SYLLIVRA_CAPTION_BENCHMARK_TRANSLATION": "madlad", "SYLLIVRA_CAPTION_BENCHMARK_TARGET": "en"])
        #expect(translated["chunkMs"] as? Int == 1120)
        #expect(translated["translation"] as? String == "madlad")
        #expect(translated["target"] as? String == "en")
        let caption = try Self.benchmarkConfiguration(profile: "captions", environment: [:])
        #expect(caption["chunkMs"] as? Int == 1120)
        #expect(caption["runs"] as? Int == 3)
        #expect(caption["realtime"] as? Bool == true)
        #expect(caption["cleanupModel"] is NSNull)
        #expect(caption["target"] is NSNull)
        #expect(throws: BenchmarkError.self) {
            try Self.benchmarkConfiguration(profile: "captions", environment: ["SYLLIVRA_CAPTION_BENCHMARK_RUNS": "11"])
        }
        #expect(throws: BenchmarkError.self) {
            try Self.benchmarkConfiguration(profile: "pipeline", environment: [:])
        }
    }
}

// MARK: - Speaker separation quality

/// Opt in with SYLLIVRA_SPEAKER_BENCHMARK_DIR=/absolute/dir holding
/// `speakers.json`: scenarios of reference turns (audio, speaker, text, gap
/// before, optional overlap with the previous turn). Each scenario is mixed
/// into one stream and measured twice: the diarizer's frames against the
/// reference timeline, and the label every caption line actually gets
/// through the recogniser and `CaptionSpeakerAttribution`, as the bubble
/// would show it. Measures; asserts only the stability rules.
extension CaptionASRPerformanceTests {
    struct SpeakerScenarios: Decodable {
        struct Turn: Decodable {
            let audio: String
            let speaker: String
            let text: String
            let gap: Double
            let overlap: Double?
        }
        struct Scenario: Decodable {
            let name: String
            let turns: [Turn]
        }
        let scenarios: [Scenario]
    }

    private struct ReferenceTurn {
        let start: Double
        let end: Double
        let speaker: String
        let text: String
    }

    private static func load(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.fileFormat.sampleRate == 16_000, file.fileFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw BenchmarkError("\(url.lastPathComponent): expected 16 kHz mono")
        }
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    private static func mix(_ scenario: SpeakerScenarios.Scenario, in directory: URL) throws -> ([Float], [ReferenceTurn]) {
        var samples: [Float] = []
        var turns: [ReferenceTurn] = []
        var end = 0
        for turn in scenario.turns {
            let url = turn.audio.hasPrefix("/") ? URL(fileURLWithPath: turn.audio) : directory.appendingPathComponent(turn.audio)
            let audio = try load(url)
            let start = max(0, end + Int(turn.gap * 16_000) - Int((turn.overlap ?? 0) * 16_000))
            if samples.count < start + audio.count { samples += Array(repeating: 0, count: start + audio.count - samples.count) }
            for (i, value) in audio.enumerated() { samples[start + i] += value }
            turns.append(.init(start: Double(start) / 16_000, end: Double(start + audio.count) / 16_000,
                               speaker: turn.speaker, text: turn.text))
            end = max(end, start + audio.count)
        }
        samples += Array(repeating: 0, count: 16_000)
        return (samples, turns)
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The reference turn that shares the most words with `text`.
    private static func referenceSpeaker(for text: String, in turns: [ReferenceTurn]) -> String? {
        let line = Set(words(text))
        let best = turns.map { turn in (turn.speaker, Set(words(turn.text)).intersection(line).count) }
            .max { $0.1 < $1.1 }
        guard let best, best.1 > 0, best.0 != "?" else { return nil }
        return best.0
    }

    /// Accuracy under the best one-to-one mapping of predicted to reference
    /// labels (greedy on co-occurrence).
    private static func mappedAgreement<P: Hashable>(_ pairs: [(P, String)]) -> (agree: Int, mapping: [P: String]) {
        var counts: [P: [String: Int]] = [:]
        for (p, r) in pairs { counts[p, default: [:]][r, default: 0] += 1 }
        var cells = counts.flatMap { p, row in row.map { (p, $0.key, $0.value) } }.sorted { $0.2 > $1.2 }
        var mapping: [P: String] = [:]
        var used: Set<String> = []
        var agree = 0
        while let cell = cells.first {
            cells.removeFirst()
            guard mapping[cell.0] == nil, !used.contains(cell.1) else { continue }
            mapping[cell.0] = cell.1
            used.insert(cell.1)
            agree += cell.2
        }
        return (agree, mapping)
    }

    @Test("Installed speaker separation quality on mixed multi-voice dialogue",
          .enabled(if: !(ProcessInfo.processInfo.environment["SYLLIVRA_SPEAKER_BENCHMARK_DIR"] ?? "").isEmpty))
    func installedSpeakerQuality() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SYLLIVRA_SPEAKER_BENCHMARK_DIR"]))
        try #require(CaptionSpeakerTracker.isInstalled, "Install Speaker identification first; downloads disabled")
        let directory = SpeechModel.directory()
        let manifest = try JSONDecoder().decode(SpeakerScenarios.self,
                                                from: Data(contentsOf: root.appendingPathComponent("speakers.json")))
        let only = ProcessInfo.processInfo.environment["SYLLIVRA_SPEAKER_BENCHMARK_ONLY"]
        let backend = StreamingASRBackend(name: "speaker quality", engine: InstalledNemotron(directory: directory))
        try await backend.prepare { _ in }
        defer { Task { await backend.release() } }
        for scenario in manifest.scenarios where only == nil || only == scenario.name {
            let (samples, turns) = try Self.mix(scenario, in: root)

            // 1. Frames: the diarizer alone, as fast as it goes.
            let engine = try CaptionSpeakerTracker.installedEngine()
            var timeline: [CaptionSpeakerTimeline.Frame] = []
            let diarizeStarted = ContinuousClock.now
            for offset in stride(from: 0, to: samples.count, by: CaptionSpeakerTracker.batchSamples) {
                timeline += try engine.process(Array(samples[offset..<min(samples.count, offset + CaptionSpeakerTracker.batchSamples)]))
            }
            timeline += try engine.finish()
            engine.stop()
            let diarizeSeconds = Self.durationSeconds(diarizeStarted.duration(to: .now))
            var single: [(Int, String)] = []
            var singleFrames = 0, missed = 0, overlapFrames = 0, overlapDetected = 0, silenceFrames = 0, falseSpeech = 0
            for frame in timeline {
                let mid = (frame.start + frame.end) / 2
                let active = Set(turns.filter { $0.start <= mid && mid < $0.end }.map(\.speaker))
                if active.isEmpty {
                    silenceFrames += 1
                    if !frame.speakers.isEmpty { falseSpeech += 1 }
                } else if active.count > 1 {
                    overlapFrames += 1
                    if frame.speakers.count > 1 { overlapDetected += 1 }
                } else if active.first != "?" {
                    singleFrames += 1
                    if frame.speakers.count == 1 { single.append((frame.speakers[0], active.first!)) } else { missed += 1 }
                }
            }
            let frameMapping = Self.mappedAgreement(single)

            // 2. Lines: recogniser and diarizer on the same paced stream, as the app runs them.
            let lines = LinesBox()
            try await backend.start { chunk in if chunk.isFinal { lines.add(chunk) } }
            let run = SpeakerRun()
            run.start()
            try await Self.stream(samples, to: backend, alongside: run.sink)
            await backend.stop()
            let frames = FramesBox()
            let lineEngine = try CaptionSpeakerTracker.installedEngine()
            // Replays the live timeline in arrival order for the attribution;
            // the paced run above measured the live lag.
            for offset in stride(from: 0, to: samples.count, by: CaptionSpeakerTracker.batchSamples) {
                frames.add(try lineEngine.process(Array(samples[offset..<min(samples.count, offset + CaptionSpeakerTracker.batchSamples)])), until: Double(min(samples.count, offset + CaptionSpeakerTracker.batchSamples)) / 16_000)
            }
            frames.add(try lineEngine.finish(), until: .infinity)
            lineEngine.stop()
            await run.stop()

            // Each final chunk closes a line at its stamped end; frames are
            // released only up to the audio the diarizer would have heard by then.
            var attribution = CaptionSpeakerAttribution()
            if let lag = ProcessInfo.processInfo.environment["SYLLIVRA_SPEAKER_LAG"].flatMap(Double.init) { attribution.lagSeconds = lag }
            var decisions: [CaptionSpeakerDecision] = attribution.engineStarted(at: 0)
            let chunks = lines.all
            for (index, chunk) in chunks.enumerated() {
                decisions += attribution.append(frames.take(through: chunk.end))
                decisions += attribution.lineClosed(index, start: chunk.start, end: chunk.end)
            }
            decisions += attribution.append(frames.take(through: .infinity))
            decisions += attribution.engineFinished()
            #expect(decisions.map(\.line) == Array(chunks.indices), "every line decided once, in order")
            let numbers = decisions.compactMap(\.speaker?.number)
            var seen = 0
            for number in numbers {
                #expect(number <= seen + 1, "speakers numbered in order of first appearance")
                seen = max(seen, number)
            }
            var pairs: [(Int, String)] = []
            var unlabelled = 0, overlapped = 0, referenced = 0
            for decision in decisions {
                guard let reference = Self.referenceSpeaker(for: chunks[decision.line].text, in: turns) else { continue }
                referenced += 1
                if decision.overlapping { overlapped += 1 }
                else if let speaker = decision.speaker { pairs.append((speaker.number, reference)) }
                else { unlabelled += 1 }
            }
            let lineMapping = Self.mappedAgreement(pairs)
            let fields: [String: Any] = [
                "scenario": scenario.name,
                "audioSeconds": Double(samples.count) / 16_000,
                "referenceSpeakers": Set(turns.map(\.speaker)).subtracting(["?"]).count,
                "diarizerSeconds": diarizeSeconds,
                "frameSingleSpeaker": singleFrames, "frameMissed": missed,
                "frameMappedAgree": frameMapping.agree,
                "frameAccuracy": singleFrames == 0 ? NSNull() : Double(frameMapping.agree) / Double(singleFrames) as Any,
                "frameVoicesFound": Set(single.map(\.0)).count,
                "overlapFrames": overlapFrames, "overlapDetected": overlapDetected,
                "silenceFrames": silenceFrames, "falseSpeechFrames": falseSpeech,
                "lines": chunks.count, "linesWithReference": referenced,
                "linesLabelled": pairs.count, "linesCorrect": lineMapping.agree,
                "linesUnlabelled": unlabelled, "linesOverlapFlagged": overlapped,
                "speakersNamed": attribution.speakerCount,
                "liveAttachOffsetSeconds": run.offset ?? NSNull(),
                "lineMapping": lineMapping.mapping.map { "Speaker \($0.key)=\($0.value)" }.sorted(),
                "lineDetail": decisions.map { d in
                    "\(Self.referenceSpeaker(for: chunks[d.line].text, in: turns) ?? "-")→\(d.overlapping ? "overlap" : d.speaker.map { "S\($0.number)" } ?? "none")" },
            ]
            let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
            print("SYLLIVRA_SPEAKER_QUALITY " + String(decoding: data, as: UTF8.self))
        }
    }

    final class LinesBox: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [TranscriptChunk] = []
        func add(_ chunk: TranscriptChunk) { lock.withLock { chunks.append(chunk) } }
        var all: [TranscriptChunk] { lock.withLock { chunks } }
    }

    final class FramesBox: @unchecked Sendable {
        private var queued: [(available: Double, frame: CaptionSpeakerTimeline.Frame)] = []
        func add(_ frames: [CaptionSpeakerTimeline.Frame], until heard: Double) {
            queued += frames.map { (heard, $0) }
        }
        func take(through heard: Double) -> [CaptionSpeakerTimeline.Frame] {
            let ready = queued.prefix { $0.available <= heard }
            queued.removeFirst(ready.count)
            return ready.map(\.frame)
        }
    }
}

extension CaptionASRPerformanceTests {
    /// Opt in with SYLLIVRA_SPEAKER_SOAK_MINUTES and SYLLIVRA_SPEAKER_BENCHMARK_DIR:
    /// loops the first scenario through the real worker and attribution for
    /// that much audio, as fast as it runs, and prints the footprint as it goes.
    @Test("Installed speaker separation memory over a long session",
          .enabled(if: ProcessInfo.processInfo.environment["SYLLIVRA_SPEAKER_SOAK_MINUTES"] != nil))
    func installedSpeakerSoak() async throws {
        let env = ProcessInfo.processInfo.environment
        let minutes = try #require(env["SYLLIVRA_SPEAKER_SOAK_MINUTES"].flatMap(Int.init))
        let root = URL(fileURLWithPath: try #require(env["SYLLIVRA_SPEAKER_BENCHMARK_DIR"]))
        let manifest = try JSONDecoder().decode(SpeakerScenarios.self, from: Data(contentsOf: root.appendingPathComponent("speakers.json")))
        let (samples, _) = try Self.mix(manifest.scenarios[0], in: root)
        let inbox = CaptionSpeakerInbox()
        let tracker = CaptionSpeakerTracker(engine: try CaptionSpeakerTracker.installedEngine(),
                                            onFrames: { _ = inbox.put($0) }, onFailure: { print("SYLLIVRA_SPEAKER_SOAK failure \($0)") })
        var attribution = CaptionSpeakerAttribution()
        _ = attribution.engineStarted(at: 0)
        var fed = 0, line = 0, decided = 0
        let total = minutes * 60 * 16_000
        let started = ContinuousClock.now
        while fed < total {
            for offset in stride(from: 0, to: samples.count, by: 3_200) where fed < total {
                let batch = Array(samples[offset..<min(samples.count, offset + 3_200)])
                tracker.feed(batch)
                fed += batch.count
                // Do not outrun the worker: its backlog is bounded on purpose.
                while tracker.pendingSamples > 16_000 { try await Task.sleep(for: .milliseconds(2)) }
                decided += attribution.append(inbox.take()).count
                let seconds = Double(fed) / 16_000
                if fed % (16_000 * 3) < 3_200 {
                    decided += attribution.lineClosed(line, start: seconds - 3, end: seconds).count
                    line += 1
                }
                if fed % (16_000 * 300) < 3_200 {
                    print("SYLLIVRA_SPEAKER_SOAK audioMinutes=\(Int(seconds / 60)) footprintMB=\(MemoryPolicy.physicalFootprint() / 1_000_000) frames=\(attribution.timeline.frames.count) waiting=\(attribution.waitingLines) lines=\(line) decided=\(decided) speakers=\(attribution.speakerCount) wall=\(Self.durationSeconds(started.duration(to: .now)))")
                }
            }
        }
        await tracker.stop()
        decided += attribution.append(inbox.take()).count + attribution.engineFinished().count
        #expect(decided == line)
        #expect(attribution.timeline.frames.count <= 1_201)
    }
}

// MARK: - Speaker labels end to end on recordings with a reference

/// Opt in with SYLLIVRA_SPEAKER_E2E_DIR=/absolute/dir of `name.wav` (16 kHz
/// mono) + `name.rttm` pairs. Optional SYLLIVRA_SPEAKER_E2E_SECONDS (window
/// length, default 300, starting 1 s before the first reference turn) and
/// SYLLIVRA_SPEAKER_E2E_ONLY (one name).
///
/// SYLLIVRA_SPEAKER_E2E_ENGINE picks the diarizer (see `speakerEngineFactory`),
/// SYLLIVRA_SPEAKER_E2E_SPEED the feed rate (default 8× real time) and
/// SYLLIVRA_SPEAKER_E2E_TURNS=0 turns line breaks at speaker turns off.
///
/// Unlike `installedSpeakerQuality`, this runs the app's own caption path: the
/// real recogniser and diarizer worker attached to a real `CaptionPipeline`,
/// fed the same buffers, with pauses from the capture's gap gate. It scores
/// what the transcript and the bubble end up with.
extension CaptionASRPerformanceTests {
    struct ReferenceSpan { let start: Double; let end: Double; let speaker: String }

    static func rttm(_ url: URL) throws -> [ReferenceSpan] {
        try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).compactMap { line in
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 8, f[0] == "SPEAKER", let s = Double(f[3]), let d = Double(f[4]) else { return nil }
            return ReferenceSpan(start: s, end: s + d, speaker: String(f[7]))
        }
    }

    /// The reference voice carrying `start..<end`, with its share of the speech there.
    static func referenceVoice(_ spans: [ReferenceSpan], start: Double, end: Double) -> (speaker: String, share: Double)? {
        var seconds: [String: Double] = [:]
        for span in spans where span.end > start && span.start < end {
            seconds[span.speaker, default: 0] += min(span.end, end) - max(span.start, start)
        }
        let total = seconds.values.reduce(0, +)
        guard total > 0.2, let best = seconds.max(by: { $0.value < $1.value }) else { return nil }
        return (best.key, best.value / total)
    }

    final class FramesRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [CaptionSpeakerTimeline.Frame] = []
        func add(_ new: [CaptionSpeakerTimeline.Frame]) { lock.withLock { frames += new } }
        var all: [CaptionSpeakerTimeline.Frame] { lock.withLock { frames } }
    }

    /// `installed`, `lseend-<ami|callhome|dihard2|dihard3>` or
    /// `sortformer-<fast|balanced|efficient|high>`, optionally `@threshold`.
    /// Anything but `installed` downloads (anonymously) into `cache`.
    static func speakerEngineFactory(_ spec: String, cache: URL) async throws -> () throws -> CaptionSpeakerTracker.Engine {
        let parts = spec.split(separator: "@")
        let threshold = parts.count > 1 ? Float(parts[1]) ?? CaptionSpeakerTracker.activeProbability : CaptionSpeakerTracker.activeProbability
        let kind = String(parts[0])
        if kind == "installed" {
            let model = try LSEENDModel(modelURL: CaptionSpeakerTracker.modelURL)
            return { try CaptionSpeakerTracker.lseendEngine(model, threshold: threshold) }
        }
        if kind.hasPrefix("lseend-") {
            let variant: LSEENDVariant = switch kind.dropFirst(7) {
            case "ami": .ami
            case "callhome": .callhome
            case "dihard2": .dihard2
            default: .dihard3
            }
            let model = try await LSEENDModel.loadFromHuggingFace(variant: variant, cacheDirectory: cache)
            return { try CaptionSpeakerTracker.lseendEngine(model, threshold: threshold) }
        }
        let config: SortformerConfig = switch kind.dropFirst("sortformer-".count) {
        case "balanced": .balancedV2_1
        case "efficient": .efficientV2_1
        case "high": .highContextV2_1
        default: .fastV2_1
        }
        let models = try await SortformerModels.loadFromHuggingFace(config: config, cacheDirectory: cache)
        return {
            let diarizer = SortformerDiarizer(config: config, timelineConfig: DiarizerTimelineConfig(
                numSpeakers: config.numSpeakers, frameDurationSeconds: 0.08, maxStoredFrames: 1, storeSegments: false))
            diarizer.initialize(models: models)
            return CaptionSpeakerTracker.engine(
                process: { try diarizer.process(samples: $0, sourceSampleRate: 16_000) },
                finish: { try diarizer.finalizeSession() }, stop: { diarizer.cleanup() },
                speakers: config.numSpeakers, frameSeconds: 0.08, threshold: threshold)
        }
    }

    @Test("Speaker labels end to end through the caption path on referenced recordings",
          .enabled(if: !(ProcessInfo.processInfo.environment["SYLLIVRA_SPEAKER_E2E_DIR"] ?? "").isEmpty))
    func speakerLabelsEndToEnd() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["SYLLIVRA_SPEAKER_E2E_DIR"]))
        try #require(CaptionSpeakerTracker.isInstalled, "Install Speaker identification first; downloads disabled")
        let window = env["SYLLIVRA_SPEAKER_E2E_SECONDS"].flatMap(Double.init) ?? 300
        if let share = env["SYLLIVRA_SPEAKER_E2E_DOMINANT"].flatMap(Double.init) { CaptionSpeakerTimeline.dominantShare = share }
        if let share = env["SYLLIVRA_SPEAKER_E2E_OVERLAP"].flatMap(Double.init) { CaptionSpeakerTimeline.overlapShare = share }
        StreamingASRBackend.restartsAtTurns = env["SYLLIVRA_SPEAKER_E2E_RESTART"] != "0"
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasSuffix(".wav") }.map { String($0.dropLast(4)) }.sorted()
            .filter { env["SYLLIVRA_SPEAKER_E2E_ONLY"] == nil || $0.hasPrefix(env["SYLLIVRA_SPEAKER_E2E_ONLY"]!) }
        let makeEngine = try await Self.speakerEngineFactory(env["SYLLIVRA_SPEAKER_E2E_ENGINE"] ?? "installed",
            cache: URL(fileURLWithPath: env["SYLLIVRA_SPEAKER_E2E_CACHE"] ?? root.appendingPathComponent("models").path))
        // SYLLIVRA_SPEAKER_E2E_HEX=<local-api.json>: recognise through Hex's
        // /streams instead of the installed Nemotron.
        let asr: any FluidStreamingEngine = env["SYLLIVRA_SPEAKER_E2E_HEX"].map {
            HexStreamEngine(discoveryFile: URL(fileURLWithPath: $0), requiresLivePartials: false)
        } ?? InstalledNemotron(directory: SpeechModel.directory())
        let backend = StreamingASRBackend(name: "speaker e2e", engine: asr)
        try await backend.prepare { _ in }
        defer { Task { await backend.release() } }

        for name in names {
            let reference = root.appendingPathComponent(name + ".rttm")
            guard FileManager.default.fileExists(atPath: reference.path) else { continue }
            let all = try Self.load(root.appendingPathComponent(name + ".wav"))
            let fullSpans = try Self.rttm(reference)
            let offset = max(0, (fullSpans.map(\.start).min() ?? 0) - 1)
            let first = Int(offset * 16_000)
            let samples = Array(all[first..<min(all.count, first + Int(window * 16_000))])
            let seconds = Double(samples.count) / 16_000
            let spans = fullSpans.compactMap { s -> ReferenceSpan? in
                let a = s.start - offset, b = min(s.end - offset, seconds)
                return b > max(0, a) ? ReferenceSpan(start: max(0, a), end: b, speaker: s.speaker) : nil
            }
            let speed = env["SYLLIVRA_SPEAKER_E2E_SPEED"].flatMap(Double.init) ?? 8
            let recorded = FramesRecorder()
            let base = try makeEngine()
            let engine = CaptionSpeakerTracker.Engine(
                process: { let f = try base.process($0); recorded.add(f); return f },
                finish: { let f = try base.finish(); recorded.add(f); return f }, stop: base.stop)
            var finals: [TranscriptChunk] = []
            var gapCount = 0

            // The live path: the real recogniser and diarizer worker fed the
            // same buffers, pauses from the capture's gate, all into one app.
            let result = try await withIsolatedPreferences { _ in
                try await TranscriptTestLibrary.withTemporaryDirectory { _ -> ([Segment], [CaptionHistoryEntry]) in
                    var style = CaptionStyle.current
                    style.hidden = true
                    CaptionStyle.current = style
                    let app = CaptionPipeline()
                    CaptionSession.shared.attach(app)
                    defer { app.setCaptionStateForTests(.idle) }
                    app.setCaptionStateForTests(.running)
                    app.resetCaptionSpeakers()
                    app.speakerAttribution.breaksAtTurns = env["SYLLIVRA_SPEAKER_E2E_TURNS"] != "0"
                    app.attachBackendForTests(backend)
                    let chunks = LinesBox()
                    try await backend.start { chunk in
                        if chunk.isFinal { chunks.add(chunk) }
                        Task { @MainActor in app.render(chunk) }
                    }
                    app.attachCaptionSpeakers(engine, generation: app.sessionGeneration)
                    let gate = SpeechGapGate(holdFrames: SpeechGap.holdFrames(at: SystemAudioCapture.streamSampleRate))
                    var fed = 0
                    while fed < samples.count {
                        let end = min(fed + 3_200, samples.count)
                        let buffer = Self.audioBuffer(samples[fed..<end])
                        backend.feed(buffer)
                        app.resources.speakerSink.feed(buffer)
                        for start in stride(from: fed, to: end, by: 320) {
                            let frame = samples[start..<min(end, start + 320)]
                            let rms = sqrt(frame.reduce(0) { $0 + $1 * $1 } / Float(frame.count))
                            if let gap = gate.consume(rms: rms, frames: frame.count * 3, sampleRate: 48_000).gap {
                                gapCount += 1
                                app.scheduleSpeechGapCommit(gap)
                            }
                        }
                        fed = end
                        try await Task.sleep(nanoseconds: UInt64(200_000_000 / speed))
                        while backend.pendingLock.withLock({ backend.pending.count }) > 36_000 {
                            try await Task.sleep(nanoseconds: 2_000_000)
                        }
                    }
                    while backend.pendingLock.withLock({ backend.pending.count }) > 0 {
                        try await Task.sleep(nanoseconds: 5_000_000)
                    }
                    let finished = await app.resources.stopSpeakers()
                    try await Task.sleep(nanoseconds: 50_000_000)
                    await app.resources.turnTask?.value
                    await app.resources.gapTask?.value
                    await backend.stop()
                    try await Task.sleep(nanoseconds: 100_000_000)
                    app.closeSentence()
                    app.finishCaptionSpeakers(finished: finished)
                    app.attachBackendForTests(nil)
                    finals = chunks.all
                    return (app.recorder.lines, app.overlay.historyEntriesForTests)
                }
            }
            let allFrames = recorded.all
            let chunkSeconds = finals.map { $0.end - $0.start }.sorted()
            let (lines, rows) = result

            // Frames against the reference.
            var framePairs: [(Int, String)] = []
            var singleFrames = 0
            for frame in allFrames {
                let mid = (frame.start + frame.end) / 2
                let active = Set(spans.filter { $0.start <= mid && mid < $0.end }.map(\.speaker))
                guard active.count == 1 else { continue }
                singleFrames += 1
                if frame.speakers.count == 1 { framePairs.append((frame.speakers[0], active.first!)) }
            }
            let frameMap = Self.mappedAgreement(framePairs)

            // Lines against the reference, on the words' own window.
            let lag = CaptionSpeakerAttribution.recognitionLagSeconds
            var pairs: [(Int, String)] = []
            var mixed = 0, labelled = 0, unlabelled = 0, overlapped = 0, scored = 0
            var detail: [String] = []
            for line in lines {
                guard let ref = Self.referenceVoice(spans, start: line.t0 - lag, end: line.t1 - lag) else { continue }
                scored += 1
                if ref.share < 0.7 { mixed += 1 }
                if line.overlappingSpeech == true { overlapped += 1 }
                else if let speaker = line.speaker { labelled += 1; pairs.append((speaker.number, ref.speaker)) }
                else { unlabelled += 1 }
                if detail.count < 40 {
                    detail.append("\(ref.speaker)(\(Int(ref.share * 100))%)→\(line.speaker.map { "S\($0.number)" } ?? (line.overlappingSpeech == true ? "ovl" : "none")) \(String(format: "%.1f", line.t1 - line.t0))s")
                }
            }
            let lineMap = Self.mappedAgreement(pairs)
            let fields: [String: Any] = [
                "name": name, "seconds": seconds, "engine": env["SYLLIVRA_SPEAKER_E2E_ENGINE"] ?? "installed",
                "referenceSpeakers": Set(spans.map(\.speaker)).count,
                "frameSingle": singleFrames, "frameLabelled": framePairs.count,
                "frameAccuracy": singleFrames == 0 ? 0 : Double(frameMap.agree) / Double(singleFrames),
                "frameVoices": Set(framePairs.map(\.0)).count,
                "lines": lines.count, "linesScored": scored, "linesMixedReference": mixed,
                "medianLineSeconds": lines.map { $0.t1 - $0.t0 }.sorted()[safe: lines.count / 2] ?? 0,
                "linesLabelled": labelled, "linesCorrect": lineMap.agree,
                "linesUnlabelled": unlabelled, "linesOverlap": overlapped,
                "finalChunks": finals.count, "medianChunkSeconds": chunkSeconds[safe: chunkSeconds.count / 2] ?? 0,
                "p90ChunkSeconds": chunkSeconds[safe: chunkSeconds.count * 9 / 10] ?? 0,
                "chunkSample": finals.prefix(12).map { String(format: "%.1f-%.1f ", $0.start, $0.end) + $0.text.prefix(40) },
                "gaps": gapCount, "lastFailure": await MainActor.run { Diagnostics.lastError } ?? "",
                "speakersNamed": Set(lines.compactMap(\.speaker?.number)).count,
                "bubbleRowsWithLabel": rows.filter { $0.speaker != nil }.count,
                "detail": detail,
                "text": lines.map(\.text).joined(separator: " "),
                "lineTexts": lines.prefix(40).map { "\($0.speaker.map { "S\($0.number)" } ?? "-") [\($0.loc)] \($0.text)" },
            ]
            let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
            print("SYLLIVRA_SPEAKER_E2E " + String(decoding: data, as: UTF8.self))
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
