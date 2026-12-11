import Foundation
import Testing

@testable import Syllivra

@Suite struct CaptionSpeakerTurnTests {
    private func frames(_ slot: Int?, from start: Double, seconds: Double) -> [CaptionSpeakerTimeline.Frame] {
        stride(from: start, to: start + seconds - 0.0001, by: 0.1).map {
            .init(start: $0, end: $0 + 0.1, speakers: slot.map { [$0] } ?? [])
        }
    }

    @Test("a new voice holding 0.6 s marks a turn where it started, after the previous voice")
    func turnAtNewVoice() {
        var a = CaptionSpeakerAttribution()
        _ = a.engineStarted(at: 0)
        _ = a.append(frames(0, from: 0, seconds: 2))
        #expect(a.takeTurnBoundaries().isEmpty, "the first voice is not a turn")
        _ = a.append(frames(nil, from: 2, seconds: 0.3) + frames(1, from: 2.3, seconds: 1))
        let turns = a.takeTurnBoundaries()
        #expect(turns.count == 1)
        #expect(abs((turns.first?.at ?? 0) - 2.3) < 0.001)
        #expect(abs((turns.first?.previousVoiceEnd ?? 0) - 2.0) < 0.001)
        #expect(a.takeTurnBoundaries().isEmpty, "each boundary is handed out once")
    }

    @Test("a short interjection is not a turn, and the same voice never breaks its own line")
    func noTurnForBlips() {
        var a = CaptionSpeakerAttribution()
        _ = a.engineStarted(at: 0)
        _ = a.append(frames(0, from: 0, seconds: 2) + frames(1, from: 2, seconds: 0.4)
                     + frames(0, from: 2.4, seconds: 2) + frames(nil, from: 4.4, seconds: 1)
                     + frames(0, from: 5.4, seconds: 1))
        #expect(a.takeTurnBoundaries().isEmpty)
    }

    @Test("overlap frames neither start nor break a turn; switched off it reports nothing")
    func overlapAndOff() {
        var a = CaptionSpeakerAttribution()
        _ = a.engineStarted(at: 0)
        let overlap = stride(from: 2.0, to: 3.0, by: 0.1).map { CaptionSpeakerTimeline.Frame(start: $0, end: $0 + 0.1, speakers: [0, 1]) }
        _ = a.append(frames(0, from: 0, seconds: 2) + overlap)
        #expect(a.takeTurnBoundaries().isEmpty)
        var off = CaptionSpeakerAttribution()
        off.breaksAtTurns = false
        _ = off.engineStarted(at: 0)
        _ = off.append(frames(0, from: 0, seconds: 1) + frames(1, from: 1, seconds: 1))
        #expect(off.takeTurnBoundaries().isEmpty)
    }

    @Test("a clause's voice is only named from frames already in")
    func voiceNeedsFrames() {
        var a = CaptionSpeakerAttribution()
        a.lagSeconds = 0
        _ = a.engineStarted(at: 0)
        _ = a.append(frames(1, from: 0, seconds: 1))
        #expect(a.voice(start: 0.1, end: 0.9) == 1)
        #expect(a.voice(start: 0.5, end: 1.5) == nil)
    }
}
