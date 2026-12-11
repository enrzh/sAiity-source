import AVFoundation
import Foundation
import Testing

@testable import Syllivra

/// Opt-in: where the time goes between a caption and its translation.
///
///     SYLLIVRA_TRANSLATION_LATENCY_DIR=/absolute/fixtures \
///     SYLLIVRA_TRANSLATION_LATENCY_TARGET=en \
///     SYLLIVRA_BENCHMARK_RESOURCE_ROOT=<dir with mlx.metallib> \
///     swift test --filter TranslationLatencyBenchmarkTests
///
/// Streams each 16 kHz fixture through the installed Nemotron recogniser at
/// real time, closes sentences exactly as the caption pipeline does (final
/// clauses, the speech-gap detector, the sentence assembler) and translates
/// each closed sentence through the installed MADLAD with the coordinator's
/// own procedure, gate and backlog limit. Prints one JSON line per sentence
/// and one summary per fixture. Nothing is downloaded.
@Suite(.serialized)
struct TranslationLatencyBenchmarkTests {
    private static let env = ProcessInfo.processInfo.environment

    struct BenchmarkError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    struct Sentence: Codable {
        var text: String
        var chars: Int
        /// Wall seconds since the stream started.
        var firstFinalAt: Double
        var lastFinalAt: Double
        var closedAt: Double
        var closedBy: String
        var inferenceStartAt: Double?
        var translatedAt: Double?
        var inferenceSeconds: Double?
        var outcome: String
        var translation: String?
        /// Wall arrival of every final clause in the sentence.
        var clauseArrivals: [Double] = []
    }

    @MainActor
    final class Driver {
        let started = ContinuousClock.now
        var sentence = SentenceAssembler()
        let translator: any Translating
        let target: String
        let gate = TranslationInferenceGate()
        var pending = 0
        var sentences: [Sentence] = []
        var openFirstFinalAt: Double?
        var openLastFinalAt: Double = 0
        var openClauseArrivals: [Double] = []
        var tasks: [Task<Void, Never>] = []

        init(translator: any Translating, target: String) {
            self.translator = translator
            self.target = target
            let env = ProcessInfo.processInfo.environment
            if let chars = Int(env["SYLLIVRA_TRANSLATION_LATENCY_SOFT_CHARS"] ?? "") { sentence.softCloseChars = chars }
            if let seconds = Double(env["SYLLIVRA_TRANSLATION_LATENCY_SOFT_SECONDS"] ?? "") { sentence.softCloseSeconds = seconds }
        }

        func now() -> Double { Self.seconds(started.duration(to: .now)) }

        nonisolated static func seconds(_ d: Duration) -> Double {
            Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        }

        /// Mirrors CaptionPipeline.renderCaptionText.
        func render(_ chunk: TranscriptChunk) {
            let text = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.rangeOfCharacter(from: .alphanumerics) != nil else { return }
            guard chunk.isFinal else { sentence.reviseVolatile(text); return }
            sentence.appendFinal(text, chunk: chunk)
            let t = now()
            if openFirstFinalAt == nil { openFirstFinalAt = t }
            openLastFinalAt = t
            openClauseArrivals.append(t)
            if sentence.shouldClose { close(by: "final") }
        }

        /// Mirrors CaptionPipeline.commitAtSpeechGap.
        func gap(_ range: Range<Int>, backend: StreamingASRBackend) async {
            await backend.drain(toAudioSample: range.upperBound)
            await backend.flushPending()
            if sentence.endsMidClause { return }
            close(by: "gap")
        }

        func close(by reason: String) {
            guard let (text, _) = sentence.close() else { return }
            let closedAt = now()
            var record = Sentence(text: text, chars: text.count,
                                  firstFinalAt: openFirstFinalAt ?? closedAt,
                                  lastFinalAt: openLastFinalAt, closedAt: closedAt,
                                  closedBy: reason, outcome: "pending")
            record.clauseArrivals = openClauseArrivals
            openClauseArrivals.removeAll()
            openFirstFinalAt = nil
            let index = sentences.count
            if text.count >= 12, TranslationProcedure.isAlreadyInTarget(text, target: target) {
                record.outcome = "alreadyInTarget"
                sentences.append(record)
                return
            }
            guard pending < 4 else {
                record.outcome = "backlogged"
                sentences.append(record)
                return
            }
            sentences.append(record)
            pending += 1
            let source = TranslationCoordinator.captionSourceLanguage(for: text)
            let translator = self.translator, target = self.target, gate = self.gate
            tasks.append(Task { @MainActor in
                defer { self.pending -= 1 }
                let out: String?
                let inferenceStart: ContinuousClock.Instant
                do {
                    (inferenceStart, out) = try await gate.run { @Sendable in
                        let begun = ContinuousClock.now
                        let value = try await TranslationCoordinator.translateCaptionText(
                            text, fallbackSource: source, target: target, engine: translator)
                        return (begun, value)
                    }
                } catch {
                    self.sentences[index].outcome = "failed"
                    return
                }
                let done = self.now()
                let startedAt = done - Self.seconds(inferenceStart.duration(to: .now))
                self.sentences[index].inferenceStartAt = startedAt
                self.sentences[index].translatedAt = done
                self.sentences[index].inferenceSeconds = done - startedAt
                self.sentences[index].translation = out
                self.sentences[index].outcome = out?.isEmpty == false ? "translated" : "empty"
            })
        }

        func finish() async {
            close(by: "stop")
            for task in tasks { await task.value }
        }
    }

    private static func load(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.fileFormat.sampleRate == 16_000, file.fileFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(file.length)) else {
            throw BenchmarkError("\(url.lastPathComponent): expected 16 kHz mono")
        }
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    private static func buffer(_ samples: ArraySlice<Float>) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                   channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (i, s) in samples.enumerated() { buffer.floatChannelData![0][i] = s }
        return buffer
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let rank = p * Double(sorted.count - 1)
        let lo = Int(rank.rounded(.down)), hi = Int(rank.rounded(.up))
        return sorted[lo] + (sorted[hi] - sorted[lo]) * (rank - Double(lo))
    }

    @Test("Live translation latency through the caption sentence policy",
          .enabled(if: !(ProcessInfo.processInfo.environment["SYLLIVRA_TRANSLATION_LATENCY_DIR"] ?? "").isEmpty))
    @MainActor
    func liveTranslationLatency() async throws {
        let directory = URL(fileURLWithPath: try #require(Self.env["SYLLIVRA_TRANSLATION_LATENCY_DIR"]))
        let target = Self.env["SYLLIVRA_TRANSLATION_LATENCY_TARGET"] ?? "en"
        let root = URL(fileURLWithPath: Self.env["SYLLIVRA_BENCHMARK_RESOURCE_ROOT"]
            ?? "\(FileManager.default.currentDirectoryPath)/.build/release/SyllivraTests.xctest/Contents/MacOS")
        guard MADLADTranslator.isDownloaded(), SpeechModel.isInstalled(),
              TranslationPreflight.hasBundledMetalLibrary(resourceRoot: root) else {
            throw BenchmarkError("Installed MADLAD, installed Nemotron and test-bundle Metal resources required")
        }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let translator = MADLADTranslator(metalLibraryRoot: root)
        let prepareStart = ContinuousClock.now
        try await translator.prepare(from: "auto", to: target) { _ in }
        print("SYLLIVRA_TRANSLATION_LATENCY_PREPARE \(prepareStart.duration(to: .now))")

        let backend = StreamingASRBackend(name: "latency benchmark", engine: NemotronEngine())
        try await backend.prepare { _ in }
        defer { Task { await backend.release(); await translator.stop() } }

        for file in files {
            var samples = try Self.load(file)
            if let cap = Double(Self.env["SYLLIVRA_TRANSLATION_LATENCY_MAX_SECONDS"] ?? ""), cap > 0 {
                samples = Array(samples.prefix(Int(cap * 16_000)))
            }
            let driver = Driver(translator: translator, target: target)
            try await backend.start { chunk in
                Task { @MainActor in driver.render(chunk) }
            }
            // The capture path measures 20 ms frames; at 16 kHz that is 320.
            var detector = SpeechActivityDetector(configuration: .init(holdMs: SpeechGap.holdMs))
            var gapTask: Task<Void, Never>?
            let step = 3_200
            var offset = 0
            while offset < samples.count {
                let end = min(offset + step, samples.count)
                backend.feed(Self.buffer(samples[offset..<end]))
                var frame = offset
                while frame < end {
                    let frameEnd = min(frame + 320, end)
                    var sum: Float = 0
                    for i in frame..<frameEnd { sum += samples[i] * samples[i] }
                    let rms = (sum / Float(frameEnd - frame)).squareRoot()
                    if case .gap(let range)? = detector.process(rms: rms, frames: frameEnd - frame, sampleRate: 16_000) {
                        gapTask?.cancel()
                        gapTask = Task { @MainActor in await driver.gap(range, backend: backend) }
                    }
                    frame = frameEnd
                }
                offset = end
                if offset < samples.count { try await Task.sleep(nanoseconds: 200_000_000) }
            }
            await gapTask?.value
            await backend.stop()
            // Let the stop flush's render hop land.
            try await Task.sleep(nanoseconds: 100_000_000)
            await driver.finish()

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            for s in driver.sentences {
                print("SYLLIVRA_TRANSLATION_LATENCY_SENTENCE " + String(decoding: try encoder.encode(s), as: UTF8.self))
            }
            let translated = driver.sentences.filter { $0.translatedAt != nil }
            let shown = translated.map { $0.translatedAt! - $0.lastFinalAt }
            let fromFirst = translated.map { $0.translatedAt! - $0.firstFinalAt }
            let closeWait = driver.sentences.map { $0.closedAt - $0.lastFinalAt }
            let openFor = driver.sentences.map { $0.closedAt - $0.firstFinalAt }
            let clauseDelay = translated.flatMap { s in s.clauseArrivals.map { s.translatedAt! - $0 } }
            let queue = translated.map { $0.inferenceStartAt! - $0.closedAt }
            let inference = translated.compactMap(\.inferenceSeconds)
            func stats(_ v: [Double]) -> [String: Double] {
                ["median": Self.percentile(v, 0.5) ?? -1, "p90": Self.percentile(v, 0.9) ?? -1,
                 "max": v.max() ?? -1]
            }
            let summary: [String: Any] = [
                "fixture": file.lastPathComponent, "target": target,
                "softCloseChars": driver.sentence.softCloseChars, "softCloseSeconds": driver.sentence.softCloseSeconds,
                "sentences": driver.sentences.count, "translated": translated.count,
                "backlogged": driver.sentences.filter { $0.outcome == "backlogged" }.count,
                "closedByGap": driver.sentences.filter { $0.closedBy == "gap" }.count,
                "closedByFinal": driver.sentences.filter { $0.closedBy == "final" }.count,
                "meanChars": Double(driver.sentences.map(\.chars).reduce(0, +)) / Double(max(1, driver.sentences.count)),
                "lastFinalToTranslation": stats(shown),
                "clauseToTranslation": stats(clauseDelay),
                "audioSeconds": Double(samples.count) / 16_000,
                "firstFinalToTranslation": stats(fromFirst),
                "lastFinalToClose": stats(closeWait),
                "firstFinalToClose": stats(openFor),
                "closeToInference": stats(queue),
                "inference": stats(inference),
            ]
            let data = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
            print("SYLLIVRA_TRANSLATION_LATENCY " + String(decoding: data, as: UTF8.self))
        }
    }
}
