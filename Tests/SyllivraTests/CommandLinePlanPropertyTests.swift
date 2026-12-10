import Foundation
import Testing

@testable import Syllivra

/// Property tests for `CommandLinePlan.parse` over arbitrary argv.
struct CommandLinePlanPropertyTests {

    static let argumentPool = [
        "", "--", "---", "--version", "--list", "--export", "--toggle", "--start", "--stop", "--copy", "--selftest",
        "--EXPORT", "--bogus", "-x", "srt", "SRT", "vtt", "md", "txt", "pdf", "docx", "2026-12-09T101010", "2026-12-09T101010-2",
        "2026-09-26T10-00-00", "notes.md", "/tmp/a b.txt", "nan", "inf", "-5", "0", "1e999", "30", "600", "600.5", "😀", "\n",
    ]

    @Test("B57 parse is total, and only the first argument can be a verb")
    func parseIsTotal() {
        Property.check("cli-total", maxSize: 20) { r, _ in
            let argv = (r.bool(0.2) ? [] : ["Syllivra"]) + r.array(count: 0...6) { r in r.element(of: Self.argumentPool) }
            let plan = CommandLinePlan.parse(argv)
            if argv.count < 2 || !argv[1].hasPrefix("--") {
                try require(plan == nil, "launched normally expected for \(argv)")
                return
            }
            let verb = argv[1]
            switch plan {
            case .version?: try require(verb == "--version", "\(argv)")
            case .launchSmokeTest?: try require(verb == "--selftest", "\(argv)")
            case .unknown(let argument)?:
                try require(argument == verb && !CommandLinePlan.verbs.contains(verb), "\(argv) -> unknown(\(argument))")
            case nil: throw PropertyFailure("a verb gave no plan: \(argv)")
            }
        }
    }

    @Test("I62 the selftest timeout is always in (0, 600], whatever follows")
    func selftestTimeoutIsBounded() {
        Property.check("cli-timeout", maxSize: 20) { r, _ in
            let extras = ["nan", "inf", "-inf", "-5", "0", "1e999", "1e-999", "30", "600", "600.5", "abc", "", "0x10", "٣"]
            let argv = ["S", "--selftest"] + (r.bool(0.8) ? [r.element(of: extras)] : [])
            guard case .launchSmokeTest(let timeout)? = CommandLinePlan.parse(argv) else { throw PropertyFailure("no plan") }
            try require(timeout > 0 && timeout <= CommandLinePlan.maximumSmokeTimeout, "\(argv) -> \(timeout)")
        }
    }
}
