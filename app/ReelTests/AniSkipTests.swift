import Foundation
import Testing
@testable import Reel

/// AniSkip timings, matched to the file's own length.
struct AniSkipTests {
    // A real answer (2026-11-29): Frieren episode 5 (MAL 52991), plus an opening timed on another cut.
    private let answer: [String: Any] = [
        "found": true,
        "results": [
            ["interval": ["startTime": 153.346, "endTime": 243.346], "skipType": "op", "skipId": "f5ca", "episodeLength": 1469.9685],
            ["interval": ["startTime": 1370, "endTime": 1460], "skipType": "ed", "skipId": "2ff5", "episodeLength": 1471],
            ["interval": ["startTime": 140, "endTime": 230], "skipType": "op", "skipId": "x", "episodeLength": 1440],
        ],
    ]

    @Test func picksTheTimingTakenOnTheClosestCut() {
        let segments = AniSkip.choose(AniSkip.parse(answer), duration: 1470)
        #expect(segments == [AniSkip.Segment(kind: .intro, start: 153.346, end: 243.346), AniSkip.Segment(kind: .credits, start: 1370, end: 1460)])
        #expect(AniSkip.choose(AniSkip.parse(answer), duration: 1442).first { $0.kind == .intro }?.start == 140)
    }

    @Test func aDifferentCutGetsNothing() {
        #expect(!AniSkip.choose(AniSkip.parse(answer), duration: 1500).contains { $0.kind == .credits })
        #expect(AniSkip.choose(AniSkip.parse(answer), duration: 0).isEmpty)
    }

    @Test func endingsAreKeptInsideTheFile() {
        let timings = [AniSkip.Timing(kind: .credits, start: 1400, end: 1480, episodeLength: 1471)]
        #expect(AniSkip.choose(timings, duration: 1465).first?.end == 1465)
    }

    @Test func namesTheSkipLogicReads() {
        #expect(AniSkip.Kind.intro.chapterName == "Opening")
        #expect(AniSkip.Kind.credits.chapterName == "Ending")
    }
}
