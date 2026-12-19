import Foundation

/// The player that was open when Reel went to the background on iPhone or iPad. A paused video is
/// kept whole while Reel is away, but iOS can still end Reel to free memory, and then the next
/// launch would start at the home screen. This is what that launch needs to open the same file
/// from the same source again, paused at the same moment, with the same tracks.
///
/// Written when the app leaves with a player showing a picture, cleared when the app comes back to
/// it (Reel survived, nothing to reopen) and when the player closes. So one is only found at launch
/// when Reel was ended while away.
struct InterruptedPlayback: Codable, Equatable {
    var target: PlaybackTarget
    var source: StreamSource
    /// The address that was playing: used again only for a file on the device or in the debrid
    /// account's own list. A catalogue release gets a fresh link from the same source.
    var url: URL
    var position: Double
    var isLocal: Bool
    var isCloud: Bool
    var tracks: TrackChoice
    /// The profile it was watched in: another profile's player is not reopened.
    var profileID: String
    var savedAt: Date

    /// The audio and subtitle tracks in use, by the file's own stream numbers. The same file has the
    /// same numbers, so they pick out the exact track even when two share a language.
    struct TrackChoice: Codable, Equatable {
        var audio: Int?
        /// nil with `subtitleOff` false: a subtitle Reel can't pick again by number (one added from
        /// OpenSubtitles); the remembered language choice decides instead.
        var subtitle: Int?
        var subtitleOff: Bool
    }

    /// Older than this, the launch is a new visit, not the same one carried on: the home screen.
    static let maxAge: TimeInterval = 12 * 60 * 60
    private static let key = "player.interrupted"

    static func save(_ value: InterruptedPlayback, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }

    /// The saved player, read once: it's cleared as it's read, so a launch can never reopen it twice,
    /// and a player that does reopen saves itself again the next time the app leaves.
    static func take(now: Date = Date(), defaults: UserDefaults = .standard) -> InterruptedPlayback? {
        defer { clear(defaults: defaults) }
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(InterruptedPlayback.self, from: data),
              now.timeIntervalSince(value.savedAt) >= 0,
              now.timeIntervalSince(value.savedAt) < maxAge else { return nil }
        return value
    }
}
