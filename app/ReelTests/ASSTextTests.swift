import Foundation
import Testing
@testable import Reel

/// Raw ASS event lines back to plain text, for when styled subtitles aren't drawing a track.
struct ASSTextTests {
    @Test func recognisesRawEvents() {
        #expect(ASSText.isRawEvent("0,0,Default,,0,0,0,,Hello"))
        #expect(!ASSText.isRawEvent("Hello, world"))
    }

    @Test func stripsTagsAndKeepsLineBreaks() {
        #expect(ASSText.plain(#"12,0,Default,,0,0,0,,{\i1}Where{\i0} are we?\NThe north."#) == "Where are we?\nThe north.")
        #expect(ASSText.plain("3,0,Sign,,0,0,0,,{\\an8\\pos(640,40)}Frieren's\\hHouse") == "Frieren's House")
        // Commas in the text survive.
        #expect(ASSText.plain("4,0,Default,,0,0,0,,Well, then, let's go.") == "Well, then, let's go.")
    }

    @Test func dropsDrawingsAndEmptyLines() {
        #expect(ASSText.plain(#"5,0,Mask,,0,0,0,,{\p1}m 0 0 l 100 0 100 100 0 100{\p0}"#) == "")
        #expect(ASSText.plain("6,0,Default,,0,0,0,,One\n7,0,Default,,0,0,0,,{\\fad(200,0)}Two") == "One\nTwo")
    }
}
