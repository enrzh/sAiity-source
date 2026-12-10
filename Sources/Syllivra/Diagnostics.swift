import AppKit
import Foundation

/// Settings → General → "Copy Problem Report": the few facts a bug report
/// needs, as plain text on the clipboard. App and macOS version, the chip,
/// whether each model is installed, and the last error message. No history,
/// no timings, no log lines and nothing that was said; the last error is kept
/// in memory only, with the home folder and any caption text redacted.
///
/// The text is deliberately English, whatever the UI language: it is read by
/// whoever fixes the bug, and stable field names beat translated ones there.
@MainActor
enum Diagnostics {
    /// The last failure any part of the app reported, already redacted.
    private(set) static var lastError: String?

    static func recordFailure(operation: String, reason: String) {
        let message = "\(operation): \(DiagnosticsRedactor.redact(reason))"
        lastError = message
        NSLog("Syllivra failure: \(message)")
    }

    struct Facts: Equatable {
        var appVersion: String
        var build: String
        var macOS: String
        var chip: String
        /// Model name → "installed", "partly downloaded", "not downloaded",
        /// or "damaged: …", in the order the Models page lists them.
        var models: [(name: String, state: String)]
        var lastError: String?

        static func == (a: Facts, b: Facts) -> Bool {
            a.appVersion == b.appVersion && a.build == b.build && a.macOS == b.macOS && a.chip == b.chip
                && a.models.map(\.name) == b.models.map(\.name) && a.models.map(\.state) == b.models.map(\.state)
                && a.lastError == b.lastError
        }
    }

    static func problemReport(_ facts: Facts) -> String {
        var lines = [
            "Syllivra problem report",
            "App: \(facts.appVersion) (\(facts.build))",
            "macOS: \(facts.macOS)",
            "Chip: \(facts.chip)",
        ]
        for model in facts.models { lines.append("\(model.name): \(model.state)") }
        lines.append("Last error: \(facts.lastError ?? "none")")
        return lines.joined(separator: "\n") + "\n"
    }

    static func currentFacts() -> Facts {
        let info = Bundle.main
        let models = ModelRegistry.snapshot().map { status -> (name: String, state: String) in
            let state: String
            if let reason = LoadHealth.reason(for: status.asset.id) {
                state = "damaged: \(DiagnosticsRedactor.redact(reason))"
            } else if status.isInstalled {
                state = "installed"
            } else if status.isPartial {
                state = "partly downloaded"
            } else {
                state = "not downloaded"
            }
            return (status.asset.id, state)
        }
        return Facts(
            appVersion: info.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unbundled",
            build: info.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
            macOS: ProcessInfo.processInfo.operatingSystemVersionString,
            chip: chipName(),
            models: models,
            lastError: lastError)
    }

    /// Copies the report; false when the pasteboard refused it.
    @discardableResult
    static func copyProblemReport() -> Bool {
        Clipboard.copy(problemReport(currentFacts()))
    }

    /// "Apple M4 Pro", from the kernel; "unknown" if it will not say.
    static func chipName() -> String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 else { return "unknown" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: bytes)
    }
}
