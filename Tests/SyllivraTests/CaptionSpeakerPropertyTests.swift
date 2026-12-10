import Foundation
import Testing

@testable import Syllivra

/// Stability properties of speaker labels: arbitrary interleavings of closed
/// lines, diarizer frames (valid and not), late starts, failures and session
/// end, checked against the rules `CaptionSpeakerAttribution` promises.
@Suite struct CaptionSpeakerPropertyTests {
    typealias Frame = CaptionSpeakerTimeline.Frame

    enum Step {
        case close(start: Double, length: Double)
        case frames([Frame])
        case garbage(Frame)
        case start(at: Double)
        case off
        case finish
    }

    static func step(_ random: inout SeededRandom, clock: inout Double, lineClock: inout Double) -> Step {
        switch random.int(in: 0...19) {
        case 0...6:
            let start = lineClock + Double(random.int(in: -5...20)) / 10
            let length = Double(random.int(in: -2...40)) / 10
            lineClock = max(lineClock, start + max(0, length))
            return .close(start: start, length: length)
        case 7...14:
            let count = random.int(in: 1...20)
            let speakers = random.element(of: [[], [0], [1], [2], [7], [0, 1], [3], [0, 1, 2]])
            let gap = random.bool(0.1) ? Double(random.int(in: 1...20)) / 10 : 0
            let frames = (0..<count).map { i in
                Frame(start: clock + gap + Double(i) / 10, end: clock + gap + Double(i + 1) / 10, speakers: speakers)
            }
            clock = frames.last!.end
            return .frames(frames)
        case 15:
            return .garbage(random.element(of: [Frame(start: .nan, end: 1, speakers: [0]),
                                                 Frame(start: 0, end: .infinity, speakers: [1]),
                                                 Frame(start: 3, end: 2, speakers: [0]),
                                                 Frame(start: max(0, clock - 1), end: clock + 0.1, speakers: [4])]))
        case 16, 17: return .start(at: Double(random.int(in: 0...50)) / 10)
        case 18: return random.bool(0.3) ? .off : .finish
        default: return .finish
        }
    }

    @Test("every line is decided exactly once, in order; a decision never changes; numbers follow first appearance; overlap names nobody")
    func attributionInvariants() {
        Property.check("CaptionSpeakerAttribution invariants", maxSize: 60) { random, size in
            var attribution = CaptionSpeakerAttribution()
            var clock = 0.0, lineClock = 0.0
            var closed = 0
            var decided: [Int: CaptionSpeakerDecision] = [:]
            var order: [Int] = []
            var highest = 0
            func absorb(_ decisions: [CaptionSpeakerDecision]) throws {
                for decision in decisions {
                    try require(decided[decision.line] == nil, "line \(decision.line) decided twice")
                    try require(decision.line < closed, "decided a line that never closed")
                    try require(!(decision.overlapping && decision.speaker != nil), "overlap with a speaker \(decision)")
                    if let number = decision.speaker?.number {
                        try require(number <= highest + 1, "speaker \(number) skipped a number after \(highest)")
                        highest = max(highest, number)
                    }
                    decided[decision.line] = decision
                    order.append(decision.line)
                }
                try require(attribution.speakerCount == highest, "speakerCount \(attribution.speakerCount) vs highest named \(highest)")
                try require(attribution.waitingLines <= CaptionSpeakerAttribution.maximumWaitingLines, "waiting \(attribution.waitingLines)")
                try require(attribution.timeline.frames.count <= Int(CaptionSpeakerTimeline.retainedSeconds * 10) + 50,
                            "timeline grew to \(attribution.timeline.frames.count)")
            }
            for _ in 0..<(size * 3) {
                switch Self.step(&random, clock: &clock, lineClock: &lineClock) {
                case .close(let start, let length):
                    closed += 1
                    try absorb(attribution.lineClosed(closed - 1, start: start, end: start + length))
                    // A repeated or stale index is ignored.
                    try absorb(attribution.lineClosed(closed - 1, start: start, end: start + length))
                    if closed > 1 { try absorb(attribution.lineClosed(closed - 2, start: 0, end: 1)) }
                case .frames(let frames): try absorb(attribution.append(frames))
                case .garbage(let frame): try absorb(attribution.append([frame]))
                case .start(let at): try absorb(attribution.engineStarted(at: at))
                case .off: try absorb(attribution.engineOff())
                case .finish: try absorb(attribution.engineFinished())
                }
                // Without a listening diarizer nothing waits.
                switch attribution.engine {
                case .waiting, .off, .finished:
                    try require(attribution.waitingLines == 0, "\(attribution.waitingLines) lines wait with engine \(attribution.engine)")
                case .running: break
                }
            }
            try absorb(attribution.engineFinished())
            try absorb(attribution.engineOff())
            try require(order == Array(0..<closed), "decisions out of order or missing: \(order.prefix(20)) of \(closed)")
        }
    }

    @Test("a slot keeps its speaker number for the whole session")
    func slotsKeepTheirNumbers() {
        Property.check("CaptionSpeakerAttribution slot stability", maxSize: 30) { random, size in
            var attribution = CaptionSpeakerAttribution()
            attribution.lagSeconds = 0
            _ = attribution.engineStarted(at: 0)
            var numberOf: [Int: Int] = [:]
            var cursor = 0.0
            for line in 0..<(size + 2) {
                let slot = random.int(in: 0...4)
                let length = random.int(in: 3...15)
                let frames = (0..<length).map { i in
                    Frame(start: cursor + Double(i) / 10, end: cursor + Double(i + 1) / 10, speakers: [slot])
                }
                let start = cursor, end = frames.last!.end
                cursor = end
                var decisions = attribution.append(frames)
                decisions += attribution.lineClosed(line, start: start, end: end)
                try require(decisions.count == 1, "line \(line) gave \(decisions.count) decisions")
                let number = try { () throws -> Int in
                    guard let n = decisions[0].speaker?.number else { throw PropertyFailure("line \(line) unnamed") }
                    return n
                }()
                if let known = numberOf[slot] { try require(known == number, "slot \(slot) was \(known), now \(number)") }
                else {
                    try require(!numberOf.values.contains(number), "number \(number) reused for slot \(slot)")
                    numberOf[slot] = number
                }
            }
        }
    }

    @Test("bubble rows: a speaker is attached at most once, startsTurn only where the named speaker changes, count is the highest number")
    func historyInvariants() {
        Property.check("CaptionHistory speakers", maxSize: 40) { random, size in
            var history = CaptionHistory(capacity: random.int(in: 1...8))
            var nextID = 0
            var settled: [Int: (SpeakerID?, Bool, Bool)] = [:]
            var lastNamed: SpeakerID?
            var highest = 0
            for _ in 0..<(size * 3) {
                switch random.int(in: 0...5) {
                case 0, 1:
                    history.upsertOriginal("line \(nextID)", sentenceID: nextID)
                    nextID += 1
                case 2:
                    // Only a row still on screen is revised.
                    guard let id = history.entries.randomElement(using: &random)?.sentenceID else { continue }
                    history.upsertOriginal("revised \(id)", sentenceID: id)
                case 3, 4:
                    // Decisions arrive in order, once each, as the pipeline relays them.
                    let id = settled.count
                    guard id < nextID else { continue }
                    let overlapping = random.bool(0.15)
                    let speaker = overlapping || random.bool(0.2) ? nil : SpeakerID(number: random.int(in: 1...(highest + 1)))
                    history.setSpeaker(speaker, overlapping: overlapping, forSentenceID: id)
                    let leads = speaker != nil && speaker != lastNamed
                    if let speaker { lastNamed = speaker; highest = max(highest, speaker.number) }
                    settled[id] = (speaker, overlapping, leads)
                    // A repeat for a row on screen is ignored.
                    if history.entries.contains(where: { $0.sentenceID == id }) {
                        history.setSpeaker(SpeakerID(number: 99), overlapping: false, forSentenceID: id)
                    }
                default:
                    if random.bool(0.2) { history.clear() }
                }
                for entry in history.entries {
                    if let (speaker, overlapping, leads) = settled[entry.sentenceID] {
                        try require(entry.speaker == speaker && entry.overlapping == overlapping && entry.startsTurn == leads
                                    && entry.speakerSettled,
                                    "row \(entry.sentenceID) changed: \(entry)")
                    } else {
                        try require(entry.speaker == nil && !entry.overlapping && !entry.startsTurn && !entry.speakerSettled,
                                    "unsettled row labelled: \(entry)")
                    }
                }
                try require(history.speakerCount == highest, "count \(history.speakerCount) vs \(highest)")
            }
        }
    }
}
