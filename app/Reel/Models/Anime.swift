import Foundation

/// What an anime catalogue (AniList, with MAL and Kitsu ids joined through the mapping) says about
/// a title. Saved with the title, so every field decodes leniently: older files and titles that
/// never met AniList come back as `nil` or empty.
struct AnimeInfo: Hashable, Codable, Sendable {
    var anilistID: Int?
    var malID: Int?
    var kitsuID: Int?
    var imdbID: String?
    /// AniList's format: TV, TV_SHORT, MOVIE, OVA, ONA, SPECIAL, MUSIC.
    var format: String?
    /// FINISHED, RELEASING, NOT_YET_RELEASED, CANCELLED, HIATUS.
    var status: String?
    /// WINTER, SPRING, SUMMER, FALL.
    var season: String?
    var seasonYear: Int?
    var episodes: Int?
    var titleRomaji: String?
    var titleEnglish: String?
    var titleNative: String?
    var nextEpisode: Int?
    var nextEpisodeAt: Date?
    /// What the catalogues say about the content; `nil` until they have been asked.
    var labels: ContentLabels?

    init(anilistID: Int? = nil, malID: Int? = nil, kitsuID: Int? = nil, imdbID: String? = nil,
         format: String? = nil, status: String? = nil, season: String? = nil, seasonYear: Int? = nil,
         episodes: Int? = nil, titleRomaji: String? = nil, titleEnglish: String? = nil, titleNative: String? = nil,
         nextEpisode: Int? = nil, nextEpisodeAt: Date? = nil, labels: ContentLabels? = nil) {
        self.anilistID = anilistID
        self.malID = malID
        self.kitsuID = kitsuID
        self.imdbID = imdbID
        self.format = format
        self.status = status
        self.season = season
        self.seasonYear = seasonYear
        self.episodes = episodes
        self.titleRomaji = titleRomaji
        self.titleEnglish = titleEnglish
        self.titleNative = titleNative
        self.nextEpisode = nextEpisode
        self.nextEpisodeAt = nextEpisodeAt
        self.labels = labels
    }

    /// Ids this title is known by in blocklists and caches: `anilist:21`, `mal:21`, `kitsu:12`, `tt0388629`.
    var keys: [String] {
        [anilistID.map { "anilist:\($0)" }, malID.map { "mal:\($0)" }, kitsuID.map { "kitsu:\($0)" },
         imdbID.flatMap { $0.hasPrefix("tt") ? $0 : nil }].compactMap { $0 }
    }

    var isFilm: Bool { format == "MOVIE" }

    private enum CodingKeys: String, CodingKey {
        case anilistID, malID, kitsuID, imdbID, format, status, season, seasonYear, episodes
        case titleRomaji, titleEnglish, titleNative, nextEpisode, nextEpisodeAt, labels
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        anilistID = c.flexInt(.anilistID)
        malID = c.flexInt(.malID)
        kitsuID = c.flexInt(.kitsuID)
        imdbID = c.flexString(.imdbID)
        format = c.flexString(.format)
        status = c.flexString(.status)
        season = c.flexString(.season)
        seasonYear = c.flexInt(.seasonYear)
        episodes = c.flexInt(.episodes)
        titleRomaji = c.flexString(.titleRomaji)
        titleEnglish = c.flexString(.titleEnglish)
        titleNative = c.flexString(.titleNative)
        nextEpisode = c.flexInt(.nextEpisode)
        nextEpisodeAt = (try? c.decodeIfPresent(Date.self, forKey: .nextEpisodeAt)) ?? nil
        labels = (try? c.decodeIfPresent(ContentLabels.self, forKey: .labels)) ?? nil
    }
}

/// The labels `ContentPolicy` reads. Each source's own words are kept as they came, so a rule
/// change never needs the data fetched again.
struct ContentLabels: Hashable, Codable, Sendable {
    var anilistGenres: [String] = []
    var anilistTags: [RankedTag] = []
    /// AniList's `isAdult`: broader than hentai (risqué series and art films carry it too).
    var anilistAdult: Bool?
    var malGenres: [String] = []
    /// MAL's rating as either API writes it: `rx` or "Rx - Hentai", `r+` or "R+ - Mild Nudity".
    var malRating: String?
    var kitsuNSFW: Bool?

    init(anilistGenres: [String] = [], anilistTags: [RankedTag] = [], anilistAdult: Bool? = nil,
         malGenres: [String] = [], malRating: String? = nil, kitsuNSFW: Bool? = nil) {
        self.anilistGenres = anilistGenres
        self.anilistTags = anilistTags
        self.anilistAdult = anilistAdult
        self.malGenres = malGenres
        self.malRating = malRating
        self.kitsuNSFW = kitsuNSFW
    }

    private enum CodingKeys: String, CodingKey { case anilistGenres, anilistTags, anilistAdult, malGenres, malRating, kitsuNSFW }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        anilistGenres = c.strings(.anilistGenres)
        anilistTags = ((try? c.decodeIfPresent([Lossy<RankedTag>].self, forKey: .anilistTags)) ?? nil)?.compactMap(\.value) ?? []
        anilistAdult = (try? c.decodeIfPresent(Bool.self, forKey: .anilistAdult)) ?? nil
        malGenres = c.strings(.malGenres)
        malRating = c.flexString(.malRating)
        kitsuNSFW = (try? c.decodeIfPresent(Bool.self, forKey: .kitsuNSFW)) ?? nil
    }
}

/// An AniList tag with how central it is to the title (0–100).
struct RankedTag: Hashable, Codable, Sendable {
    var name: String
    var rank: Int = 0
    var category: String?
    var isAdult = false

    init(_ name: String, rank: Int = 0, category: String? = nil, isAdult: Bool = false) {
        self.name = name
        self.rank = rank
        self.category = category
        self.isAdult = isAdult
    }

    private enum CodingKeys: String, CodingKey { case name, rank, category, isAdult }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        rank = c.flexInt(.rank) ?? 0
        category = c.flexString(.category)
        isAdult = (try? c.decodeIfPresent(Bool.self, forKey: .isAdult)) ?? nil ?? false
    }
}

extension MediaItem {
    /// Every id the title is known by, for blocklists and caches.
    var animeKeys: [String] { (anime?.keys ?? []) + [id] }
}
