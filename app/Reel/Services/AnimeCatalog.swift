import Foundation

/// The anime-lists mapping dataset, kept on disk and refreshed weekly. `current` answers "is this
/// Cinemeta title anime?" and joins ids; it stays `nil` until the first copy has loaded, and a failed
/// download keeps the copy already there.
actor AnimeMappingStore {
    static let shared = AnimeMappingStore()
    /// Read from anywhere without waiting; replaced whole when a copy loads.
    nonisolated(unsafe) static var current: AnimeMappingIndex?
    static let maxAge: TimeInterval = 7 * 86_400

    private let file: URL

    init(file: URL? = nil) {
        self.file = file ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("anime-list.json")
    }

    /// Loads the copy on disk, then downloads a fresh one when it is missing or a week old.
    func prepare(download: @Sendable () async throws -> Data = {
        try await HTTP.session.data(from: AnimeMappingIndex.sourceURL).0
    }) async {
        let fileManager = FileManager.default
        if Self.current == nil, let data = try? Data(contentsOf: file) {
            Self.current = AnimeMappingIndex.parse(data)
        }
        let modified = (try? fileManager.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date
        if let modified, Date().timeIntervalSince(modified) < Self.maxAge, Self.current != nil { return }
        guard let data = try? await download(), let index = AnimeMappingIndex.parse(data), index.count > 0 else { return }
        Self.current = index
        try? data.write(to: file, options: .atomic)
    }
}

enum AnimeCatalog {
    /// Episode titles in this order: the device's language, then English, then romaji.
    static func titleLanguages(_ device: String = Locale.current.language.languageCode?.identifier ?? "en") -> [String] {
        var seen = Set<String>()
        return [device, "en", "x-jat", "ja"].filter { seen.insert($0).inserted }
    }

    /// The AniList id behind an anime title: from its anime info, or an `anilist:N` id.
    static func anilistID(_ item: MediaItem) -> Int? {
        item.anime?.anilistID ?? (item.id.hasPrefix("anilist:") ? Int(item.id.dropFirst("anilist:".count)) : nil)
    }

    /// A title page for an AniList title: AniList for the title and its relations, ani.zip for the
    /// episodes, the mapping for ids AniList lacks. Each episode carries the id progress is saved
    /// under (the IMDb episode when known) and what Torrentio is asked for (Kitsu first).
    static func detail(_ item: MediaItem, filter: ContentFilter) async throws -> MediaDetail {
        guard let id = anilistID(item) else { throw AniList.Failure(message: "this isn't an AniList title") }
        guard let found = try await AniList.detail(id: id, filter: filter) else { throw HTTPError.status(404, AniList.endpoint) }
        let table = try? await AnimeEpisodeTable.parse(HTTP.session.data(from: AnimeEpisodeTable.url(anilistID: id)).0)
        let mapping = AnimeMappingStore.current?.anilist(id)
        let anime = complete(found.item.anime ?? AnimeInfo(anilistID: id), table: table, mapping: mapping)
        var shown = found.item
        shown.anime = anime
        return MediaDetail(
            item: shown,
            runtime: found.durationMinutes.map { "\($0) min" },
            released: found.startDate,
            episodes: anime.isFilm ? [] : episodes(anime, table: table, mapping: mapping),
            trailerYouTubeID: found.trailerYouTubeID,
            relations: found.relations,
            studios: found.studios
        )
    }

    /// The anime info with the ids ani.zip and the mapping know and AniList doesn't.
    static func complete(_ anime: AnimeInfo, table: AnimeEpisodeTable?, mapping: AnimeMappingEntry?) -> AnimeInfo {
        var anime = anime
        anime.malID = anime.malID ?? table?.malID ?? mapping?.malID
        anime.kitsuID = anime.kitsuID ?? table?.kitsuID ?? mapping?.kitsuID
        anime.imdbID = anime.imdbID ?? table?.imdbID ?? mapping?.imdbIDs.first
        return anime
    }

    /// The regular episodes of an entry, numbered as AniList numbers them, shown as season 1. A show
    /// still airing lists only up to its next episode (with that episode's date); ani.zip's episodes
    /// fill in titles, stills and dates where it has them.
    static func episodes(_ anime: AnimeInfo, table: AnimeEpisodeTable?, mapping: AnimeMappingEntry?,
                         languages: [String] = titleLanguages()) -> [Episode] {
        let known = table?.regular ?? []
        let airing = anime.status == "RELEASING" || anime.status == "NOT_YET_RELEASED"
        let count: Int
        if airing, let next = anime.nextEpisode {
            count = next
        } else {
            count = max(anime.episodes ?? 0, known.map(\.number).max() ?? 0)
        }
        guard count > 0 else { return [] }
        return (1...count).map { number in
            let episode = table?.episode(number)
            var released = episode?.airDate
            if released == nil, airing, number == anime.nextEpisode { released = anime.nextEpisodeAt }
            return Episode(
                id: AnimeStreams.progressID(anime, episode: number, table: table, mapping: mapping)
                    ?? "anilist:\(anime.anilistID ?? 0):\(number)",
                season: 1,
                number: number,
                title: episode?.title(languages) ?? "Episode \(number)",
                overview: episode?.overview,
                thumbnail: episode?.image,
                released: released,
                streamID: AnimeStreams.lookup(anime, episode: number, table: table, mapping: mapping)?.videoID
            )
        }
    }
}

/// Looks up AniList's labels for anime that reached a list through Cinemeta, Trakt or an addon, so
/// `ContentPolicy` can judge them. Asks in batches a second after the last request, through
/// AniList's rate limit; `onLearned` receives labels per IMDb id.
@MainActor
final class AnimeLabelLookup {
    private let fetch: @Sendable ([Int]) async throws -> [MediaItem]
    private let onLearned: ([String: AnimeInfo]) -> Void
    private var pending: [String] = []
    private var asked = Set<String>()
    private var task: Task<Void, Never>?

    init(fetch: @escaping @Sendable ([Int]) async throws -> [MediaItem] = { try await AniList.media(ids: $0) },
         onLearned: @escaping ([String: AnimeInfo]) -> Void) {
        self.fetch = fetch
        self.onLearned = onLearned
    }

    /// Queues IMDb ids the mapping says are anime; each is asked once per launch.
    func request(_ imdbIDs: [String]) {
        guard let index = AnimeMappingStore.current else { return }
        let fresh = imdbIDs.filter { !asked.contains($0) && index.isAnime(imdbID: $0) }
        guard !fresh.isEmpty else { return }
        asked.formUnion(fresh)
        pending += fresh
        guard task == nil else { return }
        task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self else { return }
            let batch = self.pending
            self.pending = []
            self.task = nil
            let learned = (try? await self.lookup(batch, index: index)) ?? [:]
            if !learned.isEmpty { self.onLearned(learned) }
        }
    }

    /// The labels for each IMDb title, from its main entry: the first season's TV entry (or the
    /// film), so a risqué OVA sharing the IMDb id never decides for the whole series.
    func lookup(_ imdbIDs: [String], index: AnimeMappingIndex) async throws -> [String: AnimeInfo] {
        var main: [String: AnimeMappingEntry] = [:]
        for imdb in imdbIDs { if let entry = Self.mainEntry(index.imdb(imdb)), entry.anilistID != nil { main[imdb] = entry } }
        guard !main.isEmpty else { return [:] }
        let found = try await fetch(main.values.compactMap(\.anilistID))
        var byAnilist: [Int: AnimeInfo] = [:]
        for item in found { if let anime = item.anime, let id = anime.anilistID { byAnilist[id] = anime } }
        var learned: [String: AnimeInfo] = [:]
        for (imdb, entry) in main {
            guard let id = entry.anilistID, var info = byAnilist[id] else { continue }
            info.imdbID = imdb
            info.kitsuID = info.kitsuID ?? entry.kitsuID
            learned[imdb] = info
        }
        return learned
    }

    nonisolated static func mainEntry(_ entries: [AnimeMappingEntry]) -> AnimeMappingEntry? {
        func key(_ entry: AnimeMappingEntry) -> (Int, Int, Int) {
            let kind = entry.type == "TV" || entry.type == "MOVIE" ? 0 : 1
            let season = entry.tvdbSeason.map { $0 <= 0 ? 99 : $0 } ?? 50
            return (kind, season, entry.tvdbEpisodeOffset)
        }
        return entries.min { key($0) < key($1) }
    }
}

/// One AniList list to browse: a sort, and optionally a season, genre or format.
struct AnimeQuery: Hashable, Sendable {
    var sort: AniList.Sort = .popularity
    var season: AniList.Season?
    var year: Int?
    var genre: String?
    var format: String?

    func page(_ filter: ContentFilter, page: Int = 1) async throws -> AniList.Page {
        try await AniList.browse(filter, page: page, sort: sort, season: season, year: year, genre: genre, format: format)
    }

    /// AniList's genres a list may offer. Ecchi and Hentai are never browsable.
    static let genres = ["Action", "Adventure", "Comedy", "Drama", "Fantasy", "Horror", "Mahou Shoujo", "Mecha", "Music",
                         "Mystery", "Psychological", "Romance", "Sci-Fi", "Slice of Life", "Sports", "Supernatural", "Thriller"]

    /// The season after the one a date falls in.
    static func nextSeason(_ date: Date = Date()) -> (season: AniList.Season, year: Int) {
        let now = AniList.Season.of(date)
        let all = AniList.Season.allCases
        let next = all[(all.firstIndex(of: now.season)! + 1) % 4]
        return (next, next == .winter ? now.year + 1 : now.year)
    }

    /// Explore's anime shelves: the lists, then one per genre.
    static func shelves(_ date: Date = Date()) -> [(title: String, query: AnimeQuery)] {
        let now = AniList.Season.of(date)
        let next = nextSeason(date)
        func name(_ season: AniList.Season, _ year: Int) -> String { "\(season.rawValue.capitalized) \(year)" }
        return [
            ("Trending Now", AnimeQuery(sort: .trending)),
            ("This Season · \(name(now.season, now.year))", AnimeQuery(sort: .popularity, season: now.season, year: now.year)),
            ("Next Season · \(name(next.season, next.year))", AnimeQuery(sort: .popularity, season: next.season, year: next.year)),
            ("Popular", AnimeQuery(sort: .popularity)),
            ("Top Rated", AnimeQuery(sort: .score)),
            ("Films", AnimeQuery(sort: .popularity, format: "MOVIE")),
        ] + genres.map { ($0, AnimeQuery(sort: .popularity, genre: $0)) }
    }
}

/// The airing timetable: a week of episodes by day, with countdowns.
enum AiringTimetable {
    struct Day: Identifiable, Sendable {
        var date: Date
        var entries: [AniList.Airing]
        var id: Date { date }
    }

    /// How long until an episode airs; all zero once it has.
    struct Countdown: Equatable, Sendable {
        var days: Int
        var hours: Int
        var minutes: Int
        var hasAired: Bool { days == 0 && hours == 0 && minutes == 0 }
    }

    /// From the start of today, a week ahead, in the calendar's time zone.
    static func week(now: Date = Date(), calendar: Calendar = .current) -> (start: Date, end: Date) {
        let start = calendar.startOfDay(for: now)
        return (start, calendar.date(byAdding: .day, value: 7, to: start) ?? start.addingTimeInterval(7 * 86_400))
    }

    /// Episodes grouped by the day they air where you are, in airing order. With `only`, just the
    /// titles whose AniList id is in it (the series in My List or being watched).
    static func days(_ entries: [AniList.Airing], calendar: Calendar = .current, only: Set<Int>? = nil) -> [Day] {
        var seen = Set<String>()
        let kept = entries
            .filter { entry in only.map { set in entry.item.anime?.anilistID.map(set.contains) ?? false } ?? true }
            .filter { seen.insert("\($0.item.id):\($0.episode)").inserted }
            .sorted { ($0.airingAt, $0.item.name) < ($1.airingAt, $1.item.name) }
        let grouped = Dictionary(grouping: kept) { calendar.startOfDay(for: $0.airingAt) }
        return grouped.keys.sorted().map { Day(date: $0, entries: grouped[$0] ?? []) }
    }

    static func countdown(from: Date, to: Date) -> Countdown {
        let seconds = to.timeIntervalSince(from)
        guard seconds > 0 else { return Countdown(days: 0, hours: 0, minutes: 0) }
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        return Countdown(days: minutes / 1440, hours: (minutes % 1440) / 60, minutes: minutes % 60)
    }
}

/// Home in Anime Mode: its own sections, order and hidden set.
enum AnimeHomeSection: String, CaseIterable, Identifiable, Sendable {
    case hero, continueWatching, airingToday, myList, trending, thisSeason, nextSeason, popular, topRated, films

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hero: return "Featured"
        case .continueWatching: return "Continue Watching"
        case .airingToday: return "Airing Today"
        case .myList: return "My List"
        case .trending: return "Trending Now"
        case .thisSeason: return "This Season"
        case .nextSeason: return "Next Season"
        case .popular: return "Popular"
        case .topRated: return "Top Rated"
        case .films: return "Films"
        }
    }

    /// What a list section shows, from AniList.
    func query(_ date: Date = Date()) -> AnimeQuery? {
        let now = AniList.Season.of(date)
        let next = AnimeQuery.nextSeason(date)
        switch self {
        case .trending, .hero: return AnimeQuery(sort: .trending)
        case .thisSeason: return AnimeQuery(sort: .popularity, season: now.season, year: now.year)
        case .nextSeason: return AnimeQuery(sort: .popularity, season: next.season, year: next.year)
        case .popular: return AnimeQuery(sort: .popularity)
        case .topRated: return AnimeQuery(sort: .score)
        case .films: return AnimeQuery(sort: .popularity, format: "MOVIE")
        default: return nil
        }
    }
}
