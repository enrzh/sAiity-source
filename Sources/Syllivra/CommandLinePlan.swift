import Foundation

/// What the process was asked to do, decided from `argv` alone.
///
/// `verbs` is checked against the dispatch table and the usage text by the
/// tests, so a verb cannot be handled without being documented, and a verb
/// nobody handles cannot be advertised.
///
/// Parsing lives here rather than in `main.swift` because it is the one part of
/// the launch path with no side effects: no AppKit, no disk, no network. That
/// is what keeps `--version` a two-line answer — it used to read the whole
/// transcript index first, because the session list was fetched before the
/// argument switch, so a bug report could not name its build without also
/// waiting on the store — and it is what makes the table testable.
enum CommandLinePlan: Equatable {
    /// Print this build's version and exit.
    case version
    /// Launch the real app, check the launch, exit. See `LaunchSmokeTest`.
    case launchSmokeTest(timeout: TimeInterval)
    /// An argument this build does not understand.
    case unknown(argument: String)

    /// Every verb, in the order the usage line lists them. This is the list
    /// `parse` and `usage` are checked against, so adding a verb here without
    /// handling it fails a test rather than shipping a silent no-op. Both are
    /// for the release scripts and CI, not for people.
    static let verbs = ["--version", "--selftest"]

    /// `--selftest` gives up after this long. Long enough for a cold first
    /// launch (dyld resolving Sparkle and MLX, reading the transcript
    /// index) and short enough that a wedged launch fails the job instead of
    /// running until the runner's own timeout.
    static let defaultSmokeTimeout: TimeInterval = 90

    /// An upper bound on a caller-supplied timeout, so `--selftest 999999`
    /// cannot park a CI runner.
    static let maximumSmokeTimeout: TimeInterval = 600

    static let usage = "usage: Syllivra [--version | --selftest [seconds]]\n"

    /// The plan for `arguments` — `CommandLine.arguments`, `argv[0]` included —
    /// or nil to launch the app normally.
    ///
    /// Only the FIRST argument can be a verb. Anything else (a dropped file, a
    /// bare path) means a normal launch, which is exactly what Finder and
    /// `open` send.
    static func parse(_ arguments: [String]) -> CommandLinePlan? {
        guard arguments.count > 1 else { return nil }
        let first = arguments[1]
        guard first.hasPrefix("--") else { return nil }
        switch first {
        case "--version":
            return .version
        case "--selftest":
            return .launchSmokeTest(timeout: smokeTimeout(arguments))
        default:
            return .unknown(argument: first)
        }
    }

    /// A missing, unparsable or non-positive `--selftest` argument keeps the
    /// default rather than failing: the timeout is a backstop against a hung
    /// launch, not a knob whose absence should be an error.
    private static func smokeTimeout(_ arguments: [String]) -> TimeInterval {
        guard arguments.count > 2, let seconds = Double(arguments[2]), seconds > 0 else {
            return defaultSmokeTimeout
        }
        return min(seconds, maximumSmokeTimeout)
    }
}
