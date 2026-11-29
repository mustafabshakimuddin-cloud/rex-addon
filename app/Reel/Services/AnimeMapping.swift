import Foundation

/// One anime entry in the mapping dataset (Fribb's anime-lists): the same title's ids across
/// catalogues, and where its episodes sit in the TVDB/IMDb numbering.
struct AnimeMappingEntry: Hashable, Sendable {
    var anilistID: Int?
    var malID: Int?
    var kitsuID: Int?
    var anidbID: Int?
    var imdbIDs: [String] = []
    var tvdbID: Int?
    /// The TVDB (and so Cinemeta) season this entry's episodes are in.
    var tvdbSeason: Int?
    /// How many episodes of that season come before this entry's first.
    var tvdbEpisodeOffset = 0
    /// TV, MOVIE, OVA, ONA, SPECIAL… as the dataset writes it.
    var type: String?
}

/// The mapping dataset, indexed. Answers "is this IMDb title anime?" with one lookup, and joins
/// AniList, MAL, Kitsu and IMDb ids without a request.
struct AnimeMappingIndex: Sendable {
    let entries: [AnimeMappingEntry]
    private let byAnilist: [Int: AnimeMappingEntry]
    private let byMal: [Int: AnimeMappingEntry]
    private let byKitsu: [Int: AnimeMappingEntry]
    private let byImdb: [String: [AnimeMappingEntry]]

    /// Where the app downloads the dataset (about 7.5 MB, ~40,000 entries), refreshed weekly.
    static let sourceURL = URL(string: "https://raw.githubusercontent.com/Fribb/anime-lists/master/anime-list-full.json")!

    init(_ entries: [AnimeMappingEntry]) {
        self.entries = entries
        func index(_ key: (AnimeMappingEntry) -> Int?) -> [Int: AnimeMappingEntry] {
            var map: [Int: AnimeMappingEntry] = [:]
            for entry in entries { if let id = key(entry), map[id] == nil { map[id] = entry } }
            return map
        }
        byAnilist = index(\.anilistID)
        byMal = index(\.malID)
        byKitsu = index(\.kitsuID)
        var imdb: [String: [AnimeMappingEntry]] = [:]
        for entry in entries { for id in entry.imdbIDs { imdb[id, default: []].append(entry) } }
        byImdb = imdb
    }

    var count: Int { entries.count }

    func anilist(_ id: Int) -> AnimeMappingEntry? { byAnilist[id] }
    func mal(_ id: Int) -> AnimeMappingEntry? { byMal[id] }
    func kitsu(_ id: Int) -> AnimeMappingEntry? { byKitsu[id] }
    /// Every entry sharing an IMDb id: one per season or cour of a long series.
    func imdb(_ id: String) -> [AnimeMappingEntry] { byImdb[id] ?? [] }

    /// Whether a Cinemeta title is anime: its IMDb id is in the dataset.
    func isAnime(imdbID: String) -> Bool { byImdb[imdbID] != nil }

    /// The AniList entry and its own episode number for a Cinemeta episode (`tt…`, season, episode):
    /// the entry in that season with the largest offset still before the episode.
    func entry(imdbID: String, season: Int, episode: Int) -> (entry: AnimeMappingEntry, episode: Int)? {
        let candidates = imdb(imdbID).filter { $0.tvdbSeason == season && $0.tvdbEpisodeOffset < episode }
        guard let entry = candidates.max(by: { $0.tvdbEpisodeOffset < $1.tvdbEpisodeOffset }) else { return nil }
        return (entry, episode - entry.tvdbEpisodeOffset)
    }

    /// Fills in the ids an `AnimeInfo` lacks from the dataset.
    func complete(_ info: AnimeInfo) -> AnimeInfo {
        guard let entry = info.anilistID.flatMap(anilist) ?? info.malID.flatMap(mal) ?? info.kitsuID.flatMap(kitsu) else { return info }
        var info = info
        info.anilistID = info.anilistID ?? entry.anilistID
        info.malID = info.malID ?? entry.malID
        info.kitsuID = info.kitsuID ?? entry.kitsuID
        info.imdbID = info.imdbID ?? entry.imdbIDs.first
        return info
    }

    /// Reads the dataset leniently: a malformed entry costs that entry, not the file.
    static func parse(_ data: Data) -> AnimeMappingIndex? {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        return AnimeMappingIndex(array.compactMap { ($0 as? [String: Any]).flatMap(entry) })
    }

    static func entry(_ json: [String: Any]) -> AnimeMappingEntry? {
        let imdb: [String]
        switch json["imdb_id"] {
        case let list as [Any]: imdb = list.compactMap { $0 as? String }
        case let single as String: imdb = [single]   // older files wrote one id
        default: imdb = []
        }
        let entry = AnimeMappingEntry(
            anilistID: JSONValue.int(json["anilist_id"]),
            malID: JSONValue.int(json["mal_id"]),
            kitsuID: JSONValue.int(json["kitsu_id"]),
            anidbID: JSONValue.int(json["anidb_id"]),
            imdbIDs: imdb.filter { $0.hasPrefix("tt") },
            tvdbID: JSONValue.int(json["tvdb_id"]) ?? JSONValue.int(json["thetvdb_id"]),
            tvdbSeason: JSONValue.int((json["season"] as? [String: Any])?["tvdb"]) ?? JSONValue.int(json["season"]),
            tvdbEpisodeOffset: JSONValue.int((json["episode_offset"] as? [String: Any])?["tvdb"]) ?? JSONValue.int(json["episode_offset"]) ?? 0,
            type: json["type"] as? String
        )
        return entry.anilistID != nil || entry.malID != nil || entry.kitsuID != nil ? entry : nil
    }
}

/// One episode of an anime entry, as ani.zip lists it.
struct AnimeEpisode: Hashable, Sendable {
    /// The entry's own number ("1"), or "S1" for a special.
    var key: String
    var number: Int
    var isSpecial: Bool
    var tvdbSeason: Int?
    var tvdbEpisode: Int?
    var absolute: Int?
    /// Titles by language: `en`, `ja`, `x-jat` (romaji), `de`, `fr`…
    var titles: [String: String] = [:]
    var overview: String?
    var image: URL?
    var airDate: Date?
    var runtimeMinutes: Int?

    /// The title in the first of these languages that has one.
    func title(_ languages: [String]) -> String? {
        languages.lazy.compactMap { self.titles[$0] }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
}

/// An entry's episodes from ani.zip, with its ids.
struct AnimeEpisodeTable: Hashable, Sendable {
    var anilistID: Int?
    var malID: Int?
    var kitsuID: Int?
    var imdbID: String?
    var episodes: [AnimeEpisode] = []

    static let base = "https://api.ani.zip/mappings"
    static func url(anilistID: Int) -> URL { URL(string: "\(base)?anilist_id=\(anilistID)")! }

    var regular: [AnimeEpisode] { episodes.filter { !$0.isSpecial }.sorted { $0.number < $1.number } }
    func episode(_ number: Int) -> AnimeEpisode? { episodes.first { !$0.isSpecial && $0.number == number } }

    static func parse(_ data: Data) -> AnimeEpisodeTable? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let mappings = root["mappings"] as? [String: Any] ?? [:]
        let episodes = ((root["episodes"] as? [String: Any]) ?? [:]).compactMap { key, value in
            episode(key, value as? [String: Any])
        }
        return AnimeEpisodeTable(
            anilistID: JSONValue.int(mappings["anilist_id"]),
            malID: JSONValue.int(mappings["mal_id"]),
            kitsuID: JSONValue.int(mappings["kitsu_id"]),
            imdbID: (mappings["imdb_id"] as? String).flatMap { $0.hasPrefix("tt") ? $0 : nil },
            episodes: episodes.sorted { ($0.isSpecial ? 1 : 0, $0.number) < ($1.isSpecial ? 1 : 0, $1.number) }
        )
    }

    private static func episode(_ key: String, _ json: [String: Any]?) -> AnimeEpisode? {
        guard let json else { return nil }
        let special = key.uppercased().hasPrefix("S")
        guard let number = Int(special ? String(key.dropFirst()) : key) else { return nil }
        var titles: [String: String] = [:]
        for (lang, text) in (json["title"] as? [String: Any]) ?? [:] { if let text = text as? String { titles[lang] = text } }
        let overview = ((json["overview"] as? String) ?? (json["summary"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AnimeEpisode(
            key: key, number: number, isSpecial: special,
            tvdbSeason: JSONValue.int(json["seasonNumber"]),
            tvdbEpisode: JSONValue.int(json["episodeNumber"]),
            absolute: JSONValue.int(json["absoluteEpisodeNumber"]),
            titles: titles,
            overview: overview?.isEmpty == false ? overview : nil,
            image: (json["image"] as? String).flatMap(URL.init(string:)),
            airDate: (json["airDateUtc"] as? String).flatMap(DateParsing.parse) ?? (json["airdate"] as? String).flatMap(DateParsing.parseDay),
            runtimeMinutes: JSONValue.int(json["runtime"]) ?? JSONValue.int(json["length"])
        )
    }
}

/// What to ask Torrentio and the addons for.
struct StreamLookup: Hashable, Sendable {
    var kind: MediaKind
    var videoID: String
}

enum AnimeStreams {
    /// The stream id for an anime title or one of its episodes: Kitsu first, which Torrentio takes
    /// natively and numbers per entry as AniList does; otherwise the IMDb season and episode, from
    /// ani.zip's per-episode table, or else the dataset's offset. `nil` when nothing maps: better
    /// "no sources yet" than another season's releases.
    static func lookup(_ anime: AnimeInfo, episode: Int?, table: AnimeEpisodeTable? = nil,
                       mapping: AnimeMappingEntry? = nil) -> StreamLookup? {
        let kitsu = anime.kitsuID ?? table?.kitsuID ?? mapping?.kitsuID
        let imdb = anime.imdbID ?? table?.imdbID ?? mapping?.imdbIDs.first
        guard let episode, !anime.isFilm else {
            if let kitsu { return StreamLookup(kind: .movie, videoID: "kitsu:\(kitsu)") }
            if let imdb { return StreamLookup(kind: .movie, videoID: imdb) }
            return nil
        }
        if let kitsu { return StreamLookup(kind: .series, videoID: "kitsu:\(kitsu):\(episode)") }
        guard let imdb else { return nil }
        if let found = table?.episode(episode), let season = found.tvdbSeason, let number = found.tvdbEpisode {
            return StreamLookup(kind: .series, videoID: "\(imdb):\(season):\(number)")
        }
        if let mapping, let season = mapping.tvdbSeason {
            return StreamLookup(kind: .series, videoID: "\(imdb):\(season):\(episode + mapping.tvdbEpisodeOffset)")
        }
        return nil
    }

    /// The id progress is saved under: the IMDb episode when one is known, so an episode watched from
    /// Cinemeta and from AniList is the same episode; `anilist:ID:EP` otherwise.
    static func progressID(_ anime: AnimeInfo, episode: Int?, table: AnimeEpisodeTable? = nil,
                           mapping: AnimeMappingEntry? = nil) -> String? {
        let imdb = anime.imdbID ?? table?.imdbID ?? mapping?.imdbIDs.first
        guard let episode, !anime.isFilm else { return imdb ?? anime.anilistID.map { "anilist:\($0)" } }
        if let imdb {
            if let found = table?.episode(episode), let season = found.tvdbSeason, let number = found.tvdbEpisode {
                return "\(imdb):\(season):\(number)"
            }
            if let mapping, let season = mapping.tvdbSeason { return "\(imdb):\(season):\(episode + mapping.tvdbEpisodeOffset)" }
        }
        return anime.anilistID.map { "anilist:\($0):\(episode)" }
    }
}

/// Readers for loosely typed JSON from `JSONSerialization`: numbers written as text and the reverse.
enum JSONValue {
    static func int(_ value: Any?) -> Int? {
        switch value {
        case let number as Int: return number
        case let number as Double: return number.isFinite && abs(number) < Double(Int.max) ? Int(number) : nil
        case let number as NSNumber: return number.intValue
        case let text as String: return Int(text.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func string(_ value: Any?) -> String? {
        switch value {
        case let text as String: return text
        case let number as Int: return String(number)
        case let number as NSNumber: return number.stringValue
        default: return nil
        }
    }
}
