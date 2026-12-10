import Foundation
import Testing

@testable import Syllivra

/// Settings → General → Copy Problem Report, and the redaction the last error
/// goes through.
@MainActor
@Suite(.serialized) struct ProblemReportTests {
    @Test("the problem report is the version, macOS, chip, model states and last error, nothing more")
    func reportHasExactlyTheFacts() {
        let facts = Diagnostics.Facts(
            appVersion: "2.8.0", build: "412", macOS: "Version 26.2 (Build 25C56)", chip: "Apple M4",
            models: [("asr.nemotron.fast", "installed"), ("mt.madlad", "not downloaded")],
            lastError: "captions.asr: engine stopped")
        #expect(Diagnostics.problemReport(facts) == """
            Syllivra problem report
            App: 2.8.0 (412)
            macOS: Version 26.2 (Build 25C56)
            Chip: Apple M4
            asr.nemotron.fast: installed
            mt.madlad: not downloaded
            Last error: captions.asr: engine stopped

            """)
        var clean = facts
        clean.lastError = nil
        #expect(Diagnostics.problemReport(clean).contains("Last error: none\n"))
    }

    @Test("the current report names every model and keeps only the last, redacted error")
    func currentFactsUseTheLastRedactedError() {
        Diagnostics.recordFailure(operation: "first", reason: "older")
        Diagnostics.recordFailure(operation: "transcript.translation",
                                  reason: "\(NSHomeDirectory())/Library/x: Syllivra chunk final=true: secret words")
        let facts = Diagnostics.currentFacts()
        #expect(facts.lastError == "transcript.translation: ~/Library/x: Syllivra chunk final=<redacted>")
        #expect(facts.models.map(\.name) == ModelRegistry.assets().map(\.id))
        #expect(!facts.chip.isEmpty && !facts.macOS.isEmpty)
        let report = Diagnostics.problemReport(facts)
        #expect(!report.contains("older") && !report.contains("secret"))
    }

    @Test("diagnostics redact transcript payloads and home paths")
    func redactsSensitiveLogPayloads() {
        let line = "Syllivra chunk final=true: secret transcript"
        #expect(DiagnosticsRedactor.redact(line) == "Syllivra chunk final=<redacted>")
        #expect(DiagnosticsRedactor.redact(
            "/Users/example/Library/Application Support/Syllivra/error.log",
            homeDirectory: "/Users/example") == "~/Library/Application Support/Syllivra/error.log")
        #expect(DiagnosticsRedactor.redact("Syllivra live translated: private output")
            .contains("<redacted>"))
    }

    @Test("the pause readout uses plain time, not model jargon")
    func captionLatencyWording() {
        let pause = CaptionLatencyCopy.pauseLength(milliseconds: 750)
        #expect(pause.contains("0.75"))
        #expect(!pause.localizedCaseInsensitiveContains("ms"))
        #expect(CaptionLatencyCopy.pauseLength(milliseconds: 300).contains("0.3"))
        #expect(CaptionLatencyCopy.pauseLength(milliseconds: 2000).contains("2.0"))
    }
}
