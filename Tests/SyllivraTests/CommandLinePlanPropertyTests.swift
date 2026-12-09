import Foundation
import Testing

@testable import Syllivra

/// Property tests for `CommandLinePlan.parse` over arbitrary argv.
struct CommandLinePlanPropertyTests {

    static let formats = ["srt", "vtt", "md", "txt"]
    static let argumentPool = [
        "", "--", "---", "--version", "--list", "--export", "--toggle", "--start", "--stop", "--copy", "--selftest",
        "--EXPORT", "--bogus", "-x", "srt", "SRT", "vtt", "md", "txt", "pdf", "docx", "2026-12-09T101010", "2026-12-09T101010-2",
        "2026-09-26T10-00-00", "notes.md", "/tmp/a b.txt", "nan", "inf", "-5", "0", "1e999", "30", "600", "600.5", "😀", "\n",
    ]

    static func argv(_ r: inout SeededRandom, first: String? = nil) -> [String] {
        ["Syllivra"] + (first.map { [$0] } ?? []) + r.array(count: 0...5) { r in r.element(of: argumentPool) }
    }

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
            case .list?: try require(verb == "--list", "\(argv)")
            case .export?: try require(verb == "--export", "\(argv)")
            case .openApp(let name)?: try require(verb == "--" + name && CommandLinePlan.appVerbs.contains(verb), "\(argv)")
            case .launchSmokeTest?: try require(verb == "--selftest", "\(argv)")
            case .unknown(let argument)?:
                // either the unknown flag itself, or an unusable argument of --export
                try require(argument == verb || verb == "--export", "\(argv) -> unknown(\(argument))")
            case nil: throw PropertyFailure("a verb gave no plan: \(argv)")
            }
        }
    }

    @Test("I61 --export names a format from srt|vtt|md|txt, or a session id, and a bare id is never taken for a format")
    func exportArguments() {
        Property.check("cli-export", maxSize: 20) { r, _ in
            let argv = Self.argv(&r, first: "--export")
            let words = Array(argv.dropFirst(2).prefix(while: { !$0.hasPrefix("--") }).prefix(2))
            switch CommandLinePlan.parse(argv) {
            case .export(let format, let id)?:
                try require(CommandLinePlan.exportFormats == Self.formats && Self.formats.contains(format), "format \(format) for \(argv)")
                try require(id.map { !$0.hasPrefix("--") } ?? true, "id \(String(describing: id)) looks like a flag")
                switch words.count {
                case 0: try require(format == "txt" && id == nil, "\(argv)")
                case 1:
                    if Self.formats.contains(words[0].lowercased()) { try require(format == words[0].lowercased() && id == nil, "\(argv)") }
                    else { try require(format == "txt" && id == words[0], "bare id taken for a format: \(argv) -> \(format)") }
                default:
                    let a = words[0].lowercased(), b = words[1].lowercased()
                    if Self.formats.contains(a) { try require(format == a && id == words[1], "\(argv)") }
                    else { try require(Self.formats.contains(b) && format == b && id == words[0], "\(argv)") }
                }
            case .unknown(let argument)?:
                try require(words.count == 2 && argument == words[0] && !Self.formats.contains(words[0].lowercased())
                            && !Self.formats.contains(words[1].lowercased()), "unexpected unknown(\(argument)) for \(argv)")
            default: throw PropertyFailure("--export gave \(String(describing: CommandLinePlan.parse(argv)))")
            }
        }
    }

    @Test("I61 EXHAUSTIVE: every format with and without an id, and every id with and without a format")
    func exportExamples() {
        let ids = ["2026-12-09T101010", "2026-12-09T101010-10", "2026-09-26T10-00-00", "x"]
        for id in ids {
            #expect(CommandLinePlan.parse(["S", "--export", id]) == .export(format: "txt", sessionID: id), "\(id)")
            for format in Self.formats {
                #expect(CommandLinePlan.parse(["S", "--export", format, id]) == .export(format: format, sessionID: id))
                #expect(CommandLinePlan.parse(["S", "--export", id, format]) == .export(format: format, sessionID: id))
                #expect(CommandLinePlan.parse(["S", "--export", format.uppercased(), id]) == .export(format: format, sessionID: id))
            }
        }
        for format in Self.formats { #expect(CommandLinePlan.parse(["S", "--export", format]) == .export(format: format, sessionID: nil)) }
        #expect(CommandLinePlan.parse(["S", "--export", "pdf", "2026-12-09T101010"]) == .unknown(argument: "pdf"))
        #expect(CommandLinePlan.parse(["S", "--export", "pdf"]) == .export(format: "txt", sessionID: "pdf"))
        #expect(CommandLinePlan.parse(["S", "--export", "--list"]) == .export(format: "txt", sessionID: nil))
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

    @Test("B57 appURL accepts only plain verbs and keeps them as the host")
    func appURLs() {
        Property.check("cli-appurl", maxSize: 20) { r, _ in
            let verb = r.string(from: Array("abcxyz-019 /?#:@é😀\n"), length: 0...8)
            let url = CommandLinePlan.appURL(forVerb: verb)
            let plain = !verb.isEmpty && verb.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            try require((url != nil) == plain, "\(verb.debugDescription) -> \(String(describing: url))")
            if let url { try require(url.scheme == "saiity" && url.host == verb, "\(url)") }
        }
    }
}
