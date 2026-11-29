import Foundation

enum MediaKind: String, Codable, Hashable, CaseIterable, Identifiable {
    case movie
    case series

    var id: String { rawValue }
    var title: String { self == .movie ? "Movies" : "Series" }
    var singular: String { self == .movie ? "Movie" : "Series" }
}

/// A title as shown in lists: what a Cinemeta catalogue entry provides.
struct MediaItem: Identifiable, Hashable, Codable {
    let id: String          // IMDb id, e.g. tt0111161; `anilist:21` for anime with no IMDb id
    let kind: MediaKind
    var name: String
    var poster: URL?
    var background: URL?
    var logo: URL?
    var year: String?
    var rating: String?
    var genres: [String] = []
    var overview: String?
    /// Set for anime: its catalogue ids, format, season and content labels.
    var anime: AnimeInfo?
}

struct Episode: Identifiable, Hashable, Codable {
    let id: String          // Stremio video id, e.g. tt0903747:1:2
    let season: Int
    let number: Int
    var title: String
    var overview: String?
    var thumbnail: URL?
    var released: Date?
    /// What Torrentio and the addons are asked for, when it isn't `id`: `kitsu:41982:1` for anime.
    var streamID: String?

    var code: String { String(format: "S%02dE%02d", season, number) }
    var hasAired: Bool { released.map { $0 <= Date() } ?? true }
}

/// Everything the detail page shows.
struct MediaDetail: Hashable {
    var item: MediaItem
    var runtime: String?
    var released: Date?
    var cast: [String] = []
    var directors: [String] = []
    var episodes: [Episode] = []
    var trailerYouTubeID: String?
    /// Anime: prequels, sequels, side stories, as AniList lists them.
    var relations: [AnimeRelation] = []
    /// Anime: the studios that made it.
    var studios: [String] = []

    /// Regular seasons first, specials (season 0) last.
    var seasons: [Int] {
        let all = Set(episodes.map(\.season))
        return all.filter { $0 > 0 }.sorted() + (all.contains(0) ? [0] : [])
    }

    func episodes(in season: Int) -> [Episode] {
        episodes.filter { $0.season == season }.sorted { $0.number < $1.number }
    }
}

/// What the player is asked to play: a title, and an episode for series.
struct PlaybackTarget: Hashable, Identifiable, Codable {
    var item: MediaItem
    var episode: Episode?

    /// Stremio video id: the IMDb id for films, `id:season:episode` for episodes.
    var videoID: String { episode?.id ?? item.id }
    var id: String { videoID }
    var displayTitle: String {
        guard let episode else { return item.name }
        return "\(item.name) · \(episode.code)"
    }

    /// What to ask Torrentio and the addons for: the episode's own stream id for anime, else `videoID`.
    var sourceLookup: StreamLookup {
        if let id = episode?.streamID { return StreamLookup(kind: .series, videoID: id) }
        if episode == nil, let anime = item.anime, let lookup = AnimeStreams.lookup(anime, episode: nil) { return lookup }
        return StreamLookup(kind: item.kind, videoID: videoID)
    }

    /// The same title in IMDb terms, for Trakt, which knows nothing of AniList: the title's IMDb id,
    /// and for an episode the IMDb season and number its id carries (`tt…:3:13`). `nil` when there
    /// is no IMDb id to send.
    func imdbForm() -> PlaybackTarget? {
        if item.id.hasPrefix("tt") { return self }
        guard let imdb = item.anime?.imdbID else { return nil }
        let shown = item.withID(imdb)
        guard var episode else { return item.kind == .movie ? PlaybackTarget(item: shown) : nil }
        let parts = episode.id.split(separator: ":").map(String.init)
        guard parts.count == 3, parts[0] == imdb, let season = Int(parts[1]), let number = Int(parts[2]) else { return nil }
        episode = Episode(id: episode.id, season: season, number: number, title: episode.title, overview: episode.overview,
                          thumbnail: episode.thumbnail, released: episode.released, streamID: episode.streamID)
        return PlaybackTarget(item: shown, episode: episode)
    }
}

/// An anime related to another: a prequel, a sequel, a side story… (AniList's `relationType`).
struct AnimeRelation: Hashable, Codable, Sendable {
    var type: String
    var item: MediaItem

    var title: String {
        type.lowercased().split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

extension MediaItem {
    /// The same title under another id (its IMDb id, for Trakt).
    func withID(_ id: String) -> MediaItem {
        MediaItem(id: id, kind: kind, name: name, poster: poster, background: background, logo: logo, year: year,
                  rating: rating, genres: genres, overview: overview, anime: anime)
    }

    /// The title under its IMDb id, for services that only know IMDb (Trakt); `nil` when it has none.
    func imdbItem() -> MediaItem? {
        if id.hasPrefix("tt") { return self }
        return anime?.imdbID.map(withID)
    }
}

extension KeyedDecodingContainer {
    func flexString(_ key: Key) -> String? {
        if let value = try? decodeIfPresent(String.self, forKey: key) { return value }
        if let value = try? decodeIfPresent(Int.self, forKey: key) { return String(value) }
        if let value = try? decodeIfPresent(Double.self, forKey: key) { return String(value) }
        return nil
    }

    func flexInt(_ key: Key) -> Int? {
        if let value = try? decodeIfPresent(Int.self, forKey: key) { return value }
        if let value = try? decodeIfPresent(String.self, forKey: key) { return Int(value) }
        // Int(_:) traps on a value no Int can hold; an addon's bad number must not stop the app.
        if let value = try? decodeIfPresent(Double.self, forKey: key) { return Int(exactly: value.rounded(.towardZero)) }
        return nil
    }

    func strings(_ key: Key) -> [String] {
        (try? decodeIfPresent([String].self, forKey: key)) ?? []
    }

    func url(_ key: Key) -> URL? {
        guard let text = flexString(key), !text.isEmpty else { return nil }
        return URL(string: text)
    }
}

extension MediaItem {
    private enum CodingKeys: String, CodingKey {
        case id, kind, name, poster, background, logo, year, rating, genres, overview, anime
    }

    /// Saved titles from any version: fields added later may be missing from older files.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(MediaKind.self, forKey: .kind)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? id
        poster = try? c.decodeIfPresent(URL.self, forKey: .poster)
        background = try? c.decodeIfPresent(URL.self, forKey: .background)
        logo = try? c.decodeIfPresent(URL.self, forKey: .logo)
        year = try? c.decodeIfPresent(String.self, forKey: .year)
        rating = try? c.decodeIfPresent(String.self, forKey: .rating)
        genres = ((try? c.decodeIfPresent([String].self, forKey: .genres)) ?? nil) ?? []
        overview = try? c.decodeIfPresent(String.self, forKey: .overview)
        anime = (try? c.decodeIfPresent(AnimeInfo.self, forKey: .anime)) ?? nil
    }
}
