import Foundation

/// How anime is watched: the original Japanese with subtitles, or an English dub.
enum AnimeAudio: String, CaseIterable, Identifiable, Sendable {
    case sub, dub

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sub: return "Japanese with subtitles"
        case .dub: return "English dub"
        }
    }
}

/// Audio and subtitle tracks for anime. With subtitles, the Japanese audio and the full subtitle
/// track in your language, not the "Signs & Songs" one. With a dub, the English audio and, if
/// there is one, the signs-only track, so on-screen text is still translated.
enum AnimeTracks {
    /// A track as both players list it.
    struct Track: Equatable, Sendable {
        var key: Int
        var language: String?
        var name: String
        var forced: Bool
    }

    private static let signs = try! NSRegularExpression(pattern: #"\b(signs?|songs?|forced|s\s*&\s*s|karaoke only)\b"#, options: .caseInsensitive)

    static func isSignsOnly(_ track: Track) -> Bool {
        track.forced || signs.firstMatch(in: track.name, range: NSRange(track.name.startIndex..., in: track.name)) != nil
    }

    /// The languages to ask the player for: audio, then subtitles.
    static func languages(_ audio: AnimeAudio, subtitleLanguage: String) -> (audio: [String], subtitles: [String]) {
        let subtitles = Languages.codes(for: subtitleLanguage.isEmpty ? "en" : subtitleLanguage)
        switch audio {
        case .sub: return (Languages.codes(for: "ja"), subtitles)
        case .dub: return (Languages.codes(for: "en"), subtitles)
        }
    }

    /// The subtitle track to show, or `nil` for none. Tracks with no language count as a match.
    static func subtitle(_ tracks: [Track], subtitleLanguage: String, audio: AnimeAudio) -> Int? {
        let wanted = subtitleLanguage.isEmpty ? "en" : subtitleLanguage
        let inLanguage = tracks.filter { ($0.language ?? "").isEmpty || Languages.matches($0.language ?? "", preferred: wanted) }
        let labelled = inLanguage.filter { !($0.language ?? "").isEmpty }
        let exact = labelled.isEmpty ? inLanguage : labelled
        switch audio {
        case .sub: return (exact.first { !isSignsOnly($0) } ?? exact.first)?.key
        case .dub: return exact.first(where: isSignsOnly)?.key
        }
    }
}
