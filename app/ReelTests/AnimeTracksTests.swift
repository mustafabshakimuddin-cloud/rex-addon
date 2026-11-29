import Foundation
import Testing
@testable import Reel

/// Sub or dub: which tracks play.
struct AnimeTracksTests {
    // A typical fansub release: two English tracks, full and signs-only, and a Spanish one.
    private let tracks = [
        AnimeTracks.Track(key: 1, language: "eng", name: "Signs & Songs", forced: false),
        AnimeTracks.Track(key: 2, language: "eng", name: "Full Subtitles", forced: false),
        AnimeTracks.Track(key: 3, language: "spa", name: "Español", forced: false),
    ]

    @Test func subtitlesPickTheFullTrack() {
        #expect(AnimeTracks.subtitle(tracks, subtitleLanguage: "en", audio: .sub) == 2)
        #expect(AnimeTracks.subtitle(tracks, subtitleLanguage: "es", audio: .sub) == 3)
        let forced = [AnimeTracks.Track(key: 7, language: "eng", name: "English", forced: true),
                      AnimeTracks.Track(key: 8, language: "eng", name: "English", forced: false)]
        #expect(AnimeTracks.subtitle(forced, subtitleLanguage: "en", audio: .sub) == 8)
        #expect(AnimeTracks.subtitle(Array(tracks.prefix(1)), subtitleLanguage: "en", audio: .sub) == 1)
    }

    @Test func aDubKeepsOnlySigns() {
        #expect(AnimeTracks.subtitle(tracks, subtitleLanguage: "en", audio: .dub) == 1)
        #expect(AnimeTracks.subtitle(Array(tracks.dropFirst()), subtitleLanguage: "en", audio: .dub) == nil)
    }

    @Test func languagesToAskFor() {
        #expect(AnimeTracks.languages(.sub, subtitleLanguage: "en").audio.contains("jpn"))
        #expect(AnimeTracks.languages(.dub, subtitleLanguage: "").audio.contains("eng"))
        #expect(AnimeTracks.languages(.dub, subtitleLanguage: "").subtitles.contains("en"))
    }
}
