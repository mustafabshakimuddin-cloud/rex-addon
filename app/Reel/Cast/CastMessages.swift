#if os(iOS)
import Foundation

// Playing on a TV from this phone. The messages and the cryptography are the ones in the Android
// app's core (android/core/…/cast), where the whole conversation is described; CastVectorTests
// replays one recorded there, so the two can't drift apart.

/// Why casting stopped, in words for the screen.
struct CastError: LocalizedError, Equatable {
    enum Why: Equatable { case unreachable, unknownPhone, wrongCode, refused, off, later, version, protocolError, keyInLink, closed }
    let why: Why
    let message: String
    var errorDescription: String? { message }

    static let protocolError = CastError(why: .protocolError, message: "The TV and this phone couldn't agree on a safe connection. Update Reel on both and try again.".localized)
    static let closed = CastError(why: .closed, message: "The TV closed the connection.".localized)
    static let wrongCode = CastError(why: .wrongCode, message: "That isn't the code on the TV. Start again for a new one.".localized)

    static func refused(_ why: String?) -> CastError {
        switch why {
        case "unknown": return CastError(why: .unknownPhone, message: "This phone isn't paired with that TV any more. Pair it again.".localized)
        case "off": return CastError(why: .off, message: "Playing from phones is turned off in Reel's settings on that TV.".localized)
        case "later": return CastError(why: .later, message: "The TV isn't taking new phones right now after too many tries. Try again in 10 minutes.".localized)
        case "busy": return CastError(why: .refused, message: "Another phone is pairing with that TV. Try again in a moment.".localized)
        case "version": return CastError(why: .version, message: "Reel on the TV and on this phone are too far apart. Update both and try again.".localized)
        default: return .protocolError
        }
    }

    static func noAnswer(_ name: String) -> CastError {
        CastError(why: .unreachable, message: String(format: "%@ didn't answer. Open Reel on it and check both are on the same Wi-Fi.".localized, name))
    }
}

/// What a phone asks the TV to play. There is no debrid key in it, and `CastLink` checked `url`.
struct CastPlay: Codable, Equatable, Sendable {
    var id: String
    var target: PlaybackTarget
    var url: String
    var quality = ""
    var release = ""
    var size: String?
    var fileBytes: Double?
    /// Where to start, in seconds.
    var at: Double = 0
    /// Languages wanted, best first; empty leaves the file's own choice.
    var audio: [String] = []
    var subtitles: [String] = []
    var rate: Double = 1
    /// Pick the subtitle track by the rules for anime.
    var anime = false
    var animeAudio: String?
    /// Start the next episode by itself at the end.
    var autoNext = true
}

struct CastTrack: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var label: String
    var language: String?
}

/// What the TV is doing.
struct CastState: Codable, Equatable, Sendable {
    /// idle, loading, playing, paused, buffering, ended, stopped, failed
    var status = "idle"
    /// Whether this phone started what's playing.
    var mine = true
    var id: String?
    var videoID: String?
    var title: String?
    var at: Double = 0
    var duration: Double = 0
    var rate: Double = 1
    var audio: [CastTrack] = []
    var subtitles: [CastTrack] = []
    var audioOn: String?
    var subtitleOn: String?
    /// Whether the TV already holds the next episode.
    var nextReady = false
    var error: String?

    var isActive: Bool { ["loading", "playing", "paused", "buffering"].contains(status) }
}

/// Where a video got to while this phone was away.
struct CastSeen: Codable, Equatable, Sendable {
    var target: PlaybackTarget
    var at: Double
    var duration: Double
    /// Seconds since 1970.
    var seenAt: Double
    var id: String { target.videoID }
}

/// Everything said between phone and TV. `t` names it; the other fields are those it needs.
struct CastMessage: Codable, Equatable, Sendable {
    var t: String
    var id: String?
    var name: String?
    var version: String?
    var play: CastPlay?
    var url: String?
    var what: String?
    var value: Double?
    var track: String?
    var why: String?
    var state: CastState?
    var seen: [CastSeen]?
    var got: [String]?
    // Pairing, one digit at a time.
    var round: Int?
    var commit: String?
    var nonce: String?

    func encoded() throws -> Data { try CastJSON.encode(self) }
    static func decode(_ data: Data) throws -> CastMessage { try CastJSON.decode(data) }
}

/// The first message each way, before anything is encrypted. It says nothing about what you watch.
struct CastHello: Codable, Equatable, Sendable {
    static let currentVersion = 1
    var reel = CastHello.currentVersion
    var want: String?
    var ok: Bool?
    var why: String?
    var id: String?
    var name: String?
    var key: String?
    var nonce: String?

    func encoded() throws -> Data { try CastJSON.encode(self) }
    static func decode(_ data: Data) throws -> CastHello { try CastJSON.decode(data) }
}

enum CastJSON {
    /// Keys in order and slashes as they are, as the TV writes them, so both sides sign the same bytes.
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw CastError.protocolError }
    }
}

extension PlaybackTarget {
    /// The title as the TV needs it to show and to hand back: names, pictures and ids. Dates and
    /// catalogue labels stay on the phone, and so does any picture whose address holds a secret.
    func forTV(secrets: Set<String>) -> PlaybackTarget {
        func picture(_ url: URL?) -> URL? {
            guard let url, url.scheme?.hasPrefix("http") == true, !CastLink.holdsSecret(url.absoluteString, secrets: secrets) else { return nil }
            return url
        }
        var item = item
        item.poster = picture(item.poster)
        item.background = picture(item.background)
        item.logo = picture(item.logo)
        item.overview = nil
        item.anime = item.anime.map { AnimeInfo(anilistID: $0.anilistID, malID: $0.malID, kitsuID: $0.kitsuID, imdbID: $0.imdbID, format: $0.format) }
        let thumbnail = picture(episode?.thumbnail)
        var episode = episode
        episode?.overview = nil
        episode?.thumbnail = thumbnail
        episode?.released = nil
        return PlaybackTarget(item: item, episode: episode)
    }
}
#endif
