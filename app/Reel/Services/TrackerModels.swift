import Foundation

/// The anime list services Reel keeps in step: each has its own ids, sign-in and API.
enum Tracker: String, CaseIterable, Sendable {
    case anilist, mal, kitsu

    var title: String {
        switch self {
        case .anilist: return "AniList"
        case .mal: return "MyAnimeList"
        case .kitsu: return "Kitsu"
        }
    }

    /// This service's id in a mapping entry.
    func id(_ entry: AnimeMappingEntry) -> Int? {
        switch self {
        case .anilist: return entry.anilistID
        case .mal: return entry.malID
        case .kitsu: return entry.kitsuID
        }
    }

    /// This service's id for a title: from its anime info, its AniList id, or the mapping for a Cinemeta title.
    func mediaID(_ item: MediaItem) -> Int? {
        let index = AnimeMappingStore.current
        let anilist = AnimeCatalog.anilistID(item)
        let direct: Int?
        switch self {
        case .anilist: direct = anilist
        case .mal: direct = item.anime?.malID ?? anilist.flatMap { index?.anilist($0)?.malID }
        case .kitsu: direct = item.anime?.kitsuID ?? anilist.flatMap { index?.anilist($0)?.kitsuID }
        }
        return direct ?? index.flatMap { AnimeLabelLookup.mainEntry($0.imdb(item.id)) }.flatMap(id)
    }

    /// The entry and its own episode number for anything played: anime titles directly, Cinemeta
    /// episodes through the mapping (`S03E13` of a show can be episode 1 of a later entry). A film
    /// has no number.
    func episode(_ target: PlaybackTarget) -> (Int, Int?)? {
        let item = target.item
        if AnimeCatalog.anilistID(item) != nil {
            guard let id = mediaID(item) else { return nil }
            guard let episode = target.episode, item.anime?.isFilm != true else { return (id, nil) }
            return (id, episode.number)
        }
        guard let index = AnimeMappingStore.current else { return nil }
        guard let episode = target.episode else {
            return index.imdb(item.id).first { $0.type == "MOVIE" }.flatMap(id).map { ($0, nil) }
        }
        guard let found = index.entry(imdbID: item.id, season: episode.season, episode: episode.number),
              let id = id(found.entry) else { return nil }
        return (id, found.episode)
    }
}

/// A signed-in account's token. AniList's lasts a year with no refresh; Kitsu's a month, refreshed.
struct TrackerToken: Codable, Equatable, Sendable {
    var accessToken: String
    var expiresAt: Date
    var refreshToken: String?

    func expiresWithin(days: Int, at date: Date = Date()) -> Bool {
        expiresAt < date.addingTimeInterval(TimeInterval(days) * 86_400)
    }
}

struct TrackerViewer: Codable, Equatable, Sendable {
    var id: Int
    var name: String
    var avatar: URL?
}

/// One title on someone's list.
struct TrackerEntry: Codable, Equatable, Sendable {
    /// The service's own id for the title.
    var mediaID: Int
    /// AniList's words for every service: CURRENT, PLANNING, COMPLETED, DROPPED, PAUSED, REPEATING.
    var status: String
    var progress: Int = 0
    /// 0–100, whatever scale the account shows.
    var score: Int = 0
    var item: MediaItem
}

/// The service refused the token: signed out, or it expired.
struct TrackerSignedOut: LocalizedError, Equatable {
    var tracker: Tracker
    var errorDescription: String? { "\(tracker.title) signed this app out. Connect again in Settings." }
}

/// What `TrackerStore` asks of a service; tests stand in for it.
protocol TrackerAccount: Sendable {
    var tracker: Tracker { get }
    func viewer(token: String) async throws -> TrackerViewer
    func list(token: String, userID: Int) async throws -> [TrackerEntry]
    func save(token: String, userID: Int, mediaID: Int, status: String?, progress: Int?, score: Int?) async throws
    /// A fresh token before this one ends, for services that hand out refresh tokens.
    func refresh(_ token: TrackerToken) async throws -> TrackerToken?
}

extension TrackerAccount {
    func refresh(_ token: TrackerToken) async throws -> TrackerToken? { nil }
}

struct AniListAccount: TrackerAccount {
    var tracker: Tracker { .anilist }
    func viewer(token: String) async throws -> TrackerViewer { try await AniList.viewer(token: token) }
    func list(token: String, userID: Int) async throws -> [TrackerEntry] { try await AniList.list(token: token, userID: userID) }
    func save(token: String, userID: Int, mediaID: Int, status: String?, progress: Int?, score: Int?) async throws {
        try await AniList.save(token: token, mediaID: mediaID, status: status, progress: progress, score: score)
    }
}

/// A change to send: only the fields set change. Kept on disk until the service has it.
struct TrackerChange: Codable, Equatable, Sendable {
    var mediaID: Int
    var status: String?
    var progress: Int?
    var score: Int?

    /// This change followed by a later one for the same title.
    func then(_ next: TrackerChange) -> TrackerChange {
        TrackerChange(mediaID: mediaID, status: next.status ?? status,
                      progress: [progress, next.progress].compactMap { $0 }.max(), score: next.score ?? score)
    }
}
