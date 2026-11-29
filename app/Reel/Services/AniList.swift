import Foundation

/// AniList's GraphQL API, read-only here: trending, seasons, search, titles, the airing schedule
/// and content labels for titles found elsewhere, needing no key; and, signed in, an account's list.
enum AniList {
    nonisolated(unsafe) static var endpoint = URL(string: "https://graphql.anilist.co")!
    /// The registered client (redirect `reel://anilist`). The implicit grant needs no secret.
    static let clientID = 58438

    static let limiter = RateLimiter()

    enum Season: String, CaseIterable, Sendable {
        case winter = "WINTER", spring = "SPRING", summer = "SUMMER", fall = "FALL"

        /// The anime season a date falls in: Jan–Mar winter, Apr–Jun spring, and so on.
        static func of(_ date: Date = Date()) -> (season: Season, year: Int) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            let parts = calendar.dateComponents([.year, .month], from: date)
            return (allCases[((parts.month ?? 1) - 1) / 3], parts.year ?? 2000)
        }
    }

    enum Sort: String, Sendable {
        case trending = "TRENDING_DESC", popularity = "POPULARITY_DESC", score = "SCORE_DESC", newest = "START_DATE_DESC"
    }

    /// One page of titles, and whether there's another.
    struct Page: Sendable {
        var items: [MediaItem]
        var hasNext: Bool
    }

    /// An episode on the airing schedule.
    struct Airing: Sendable {
        var item: MediaItem
        var episode: Int
        var airingAt: Date
    }

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { "AniList: \(message)" }
    }

    /// The fields every query asks for: what lists, title pages and `ContentPolicy` need.
    static let mediaFields = "id idMal format status season seasonYear episodes isAdult genres " +
        "title { romaji english native } coverImage { extraLarge color } bannerImage description(asHtml: false) " +
        "averageScore startDate { year } nextAiringEpisode { episode airingAt } tags { name rank category isAdult }"

    private static let contentParams = "$genreNotIn: [String], $isAdult: Boolean"
    private static let contentArgs = "genre_not_in: $genreNotIn, isAdult: $isAdult"

    /// What AniList is asked to leave out, as a first line: hentai always; with NSFW blocked, adult
    /// titles and ecchi too. Every result is checked again in the app (`ContentPolicy`).
    static func contentVariables(_ filter: ContentFilter) -> [String: Any] {
        var variables: [String: Any] = ["genreNotIn": filter.blocksNSFW ? ["Hentai", "Ecchi"] : ["Hentai"]]
        if filter.blocksNSFW { variables["isAdult"] = false }
        return variables
    }

    static func trending(_ filter: ContentFilter, page: Int = 1) async throws -> Page {
        try await browse(filter, page: page, sort: .trending)
    }

    static func seasonal(_ season: Season, year: Int, filter: ContentFilter, page: Int = 1, sort: Sort = .popularity) async throws -> Page {
        try await browse(filter, page: page, sort: sort, season: season, year: year)
    }

    /// A page of a list: by season, genre or format, in an order.
    static func browse(_ filter: ContentFilter, page: Int = 1, sort: Sort = .popularity, season: Season? = nil,
                       year: Int? = nil, genre: String? = nil, format: String? = nil) async throws -> Page {
        let query = "query ($page: Int, $sort: [MediaSort], $season: MediaSeason, $year: Int, $genre: String, $format: MediaFormat, \(contentParams)) { " +
            "Page(page: $page, perPage: 50) { pageInfo { hasNextPage } media(type: ANIME, sort: $sort, season: $season, seasonYear: $year, " +
            "genre: $genre, format: $format, \(contentArgs)) { \(mediaFields) } } }"
        var variables: [String: Any] = ["page": page, "sort": [sort.rawValue]]
        if let season { variables["season"] = season.rawValue }
        if let year { variables["year"] = year }
        if let genre { variables["genre"] = genre }
        if let format { variables["format"] = format }
        variables.merge(contentVariables(filter)) { $1 }
        return pageOf(try await post(query, variables), filter: filter)
    }

    /// Matches romaji, English, native and synonym titles.
    static func search(_ text: String, filter: ContentFilter, page: Int = 1) async throws -> Page {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Page(items: [], hasNext: false) }
        let query = "query ($search: String, $page: Int, \(contentParams)) { Page(page: $page, perPage: 50) { pageInfo { hasNextPage } " +
            "media(type: ANIME, search: $search, sort: SEARCH_MATCH, \(contentArgs)) { \(mediaFields) } } }"
        var variables: [String: Any] = ["search": trimmed, "page": page]
        variables.merge(contentVariables(filter)) { $1 }
        return pageOf(try await post(query, variables), filter: filter)
    }

    /// Titles by AniList id, up to 50 at once: content labels for anime found through Cinemeta, Trakt
    /// or an addon. Not filtered: the caller needs the labels of blocked titles to hide them.
    static func media(ids: [Int]) async throws -> [MediaItem] {
        var seen = Set<Int>()
        let unique = ids.filter { seen.insert($0).inserted }
        var results: [MediaItem] = []
        for start in stride(from: 0, to: unique.count, by: 50) {
            let chunk = Array(unique[start..<min(start + 50, unique.count)])
            let query = "query ($ids: [Int]) { Page(perPage: 50) { media(id_in: $ids, type: ANIME) { \(mediaFields) } } }"
            let json = try await post(query, ["ids": chunk])
            results += media(in: json).compactMap(item)
        }
        return results
    }

    /// Everything a title page needs beyond `item`: relations, studios, trailer, runtime.
    struct Detail: Sendable {
        var item: MediaItem
        var relations: [AnimeRelation] = []
        var studios: [String] = []
        var trailerYouTubeID: String?
        var durationMinutes: Int?
        var startDate: Date?
    }

    /// One title in full. Its relations are filtered like any list: a sequel known to be hentai, or
    /// NSFW for a profile that blocks it, isn't offered.
    static func detail(id: Int, filter: ContentFilter) async throws -> Detail? {
        let query = "query ($id: Int) { Media(id: $id, type: ANIME) { \(mediaFields) duration startDate { year month day } " +
            "trailer { id site } studios(isMain: true) { nodes { name } } " +
            "relations { edges { relationType node { type \(mediaFields) } } } } }"
        let json = try await post(query, ["id": id])
        guard let media = (json["data"] as? [String: Any])?["Media"] as? [String: Any] else { return nil }
        return detail(media, filter: filter)
    }

    static func detail(_ media: [String: Any], filter: ContentFilter) -> Detail? {
        guard let item = item(media) else { return nil }
        let edges = ((media["relations"] as? [String: Any])?["edges"] as? [Any]) ?? []
        let relations = edges.compactMap { raw -> AnimeRelation? in
            guard let edge = raw as? [String: Any], let node = edge["node"] as? [String: Any] else { return nil }
            if let type = node["type"] as? String, type != "ANIME" { return nil }
            guard let related = self.item(node) else { return nil }
            return AnimeRelation(type: (edge["relationType"] as? String) ?? "OTHER", item: related)
        }.filter { ContentPolicy.isShown($0.item, filter: filter) }
        let trailer = media["trailer"] as? [String: Any]
        let trailerID = (trailer?["site"] as? String) == "youtube"
            ? (trailer?["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        var start: Date?
        if let date = media["startDate"] as? [String: Any], let year = JSONValue.int(date["year"]) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            start = calendar.date(from: DateComponents(year: year, month: JSONValue.int(date["month"]) ?? 1, day: JSONValue.int(date["day"]) ?? 1))
        }
        let studios = (((media["studios"] as? [String: Any])?["nodes"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any])?["name"] as? String }
        return Detail(item: item, relations: relations, studios: studios,
                      trailerYouTubeID: trailerID?.isEmpty == false ? trailerID : nil,
                      durationMinutes: JSONValue.int(media["duration"]), startDate: start)
    }

    /// Episodes airing between two moments, for the timetable and New Episodes. AniList can't filter
    /// this list by genre, so the app's own check is what keeps hentai out of it.
    static func airing(from: Date, to: Date, filter: ContentFilter, page: Int = 1) async throws -> (entries: [Airing], hasNext: Bool) {
        let query = "query ($from: Int, $to: Int, $page: Int) { Page(page: $page, perPage: 50) { pageInfo { hasNextPage } " +
            "airingSchedules(airingAt_greater: $from, airingAt_lesser: $to, sort: TIME) { episode airingAt media { \(mediaFields) } } } }"
        let json = try await post(query, ["from": Int(from.timeIntervalSince1970), "to": Int(to.timeIntervalSince1970), "page": page])
        let pageJSON = ((json["data"] as? [String: Any])?["Page"] as? [String: Any]) ?? [:]
        let entries = ((pageJSON["airingSchedules"] as? [Any]) ?? []).compactMap { raw -> Airing? in
            guard let entry = raw as? [String: Any], let media = entry["media"] as? [String: Any], let item = item(media),
                  let episode = JSONValue.int(entry["episode"]), let at = JSONValue.int(entry["airingAt"]) else { return nil }
            return Airing(item: item, episode: episode, airingAt: Date(timeIntervalSince1970: TimeInterval(at)))
        }.filter { ContentPolicy.isShown($0.item, filter: filter) }
        let hasNext = ((pageJSON["pageInfo"] as? [String: Any])?["hasNextPage"] as? Bool) ?? false
        return (entries, hasNext)
    }

    private static func media(in json: [String: Any]) -> [[String: Any]] {
        ((((json["data"] as? [String: Any])?["Page"] as? [String: Any])?["media"] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }
    }

    static func pageOf(_ json: [String: Any], filter: ContentFilter) -> Page {
        let items = media(in: json).compactMap(item)
        let info = (((json["data"] as? [String: Any])?["Page"] as? [String: Any])?["pageInfo"] as? [String: Any]) ?? [:]
        return Page(items: ContentPolicy.shown(items, filter: filter), hasNext: (info["hasNextPage"] as? Bool) ?? false)
    }

    /// A title as the app shows it, from AniList's fields. Its id is `anilist:N` until mapped.
    static func item(_ json: [String: Any]) -> MediaItem? {
        guard let id = JSONValue.int(json["id"]) else { return nil }
        let title = json["title"] as? [String: Any] ?? [:]
        let romaji = title["romaji"] as? String
        let english = title["english"] as? String
        let native = title["native"] as? String
        guard let name = [english, romaji, native].compactMap({ $0 }).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        else { return nil }
        let format = json["format"] as? String
        let genres = (json["genres"] as? [Any])?.compactMap { $0 as? String } ?? []
        let tags = ((json["tags"] as? [Any]) ?? []).compactMap { raw -> RankedTag? in
            guard let tag = raw as? [String: Any], let tagName = tag["name"] as? String else { return nil }
            return RankedTag(tagName, rank: JSONValue.int(tag["rank"]) ?? 0, category: tag["category"] as? String,
                             isAdult: (tag["isAdult"] as? Bool) ?? false)
        }
        let next = json["nextAiringEpisode"] as? [String: Any]
        let year = JSONValue.int(json["seasonYear"]) ?? JSONValue.int((json["startDate"] as? [String: Any])?["year"])
        let score = JSONValue.int(json["averageScore"])
        return MediaItem(
            id: "anilist:\(id)",
            kind: format == "MOVIE" ? .movie : .series,
            name: name,
            poster: ((json["coverImage"] as? [String: Any])?["extraLarge"] as? String).flatMap(URL.init(string:)),
            background: (json["bannerImage"] as? String).flatMap(URL.init(string:)),
            logo: nil,
            year: year.map(String.init),
            // AniList scores out of 100; the app shows ratings out of 10.
            rating: score.map { String(format: "%.1f", Double($0) / 10) },
            genres: genres,
            overview: (json["description"] as? String).map(plainText),
            anime: AnimeInfo(
                anilistID: id,
                malID: JSONValue.int(json["idMal"]),
                format: format,
                status: json["status"] as? String,
                season: json["season"] as? String,
                seasonYear: JSONValue.int(json["seasonYear"]),
                episodes: JSONValue.int(json["episodes"]),
                titleRomaji: romaji, titleEnglish: english, titleNative: native,
                nextEpisode: JSONValue.int(next?["episode"]),
                nextEpisodeAt: JSONValue.int(next?["airingAt"]).map { Date(timeIntervalSince1970: TimeInterval($0)) },
                labels: ContentLabels(anilistGenres: genres, anilistTags: tags, anilistAdult: json["isAdult"] as? Bool)
            )
        )
    }

    /// AniList descriptions carry a little HTML even when asked for none.
    static func plainText(_ html: String) -> String {
        var text = html.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        for (entity, character) in [("&amp;", "&"), ("&quot;", "\""), ("&#039;", "'"), ("&lt;", "<"), ("&gt;", ">")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        text = text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One GraphQL request through the limiter; a 429 waits as long as AniList says, once.
    static func post(_ query: String, _ variables: [String: Any], token: String? = nil) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        var attempt = 0
        while true {
            await limiter.awaitTurn()
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(HTTP.userAgent, forHTTPHeaderField: "User-Agent")
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let (data, response) = try await HTTP.session.data(for: request)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            func header(_ name: String) -> String? { http?.value(forHTTPHeaderField: name) }
            await limiter.record(status: status, remaining: header("X-RateLimit-Remaining").flatMap { Int($0) },
                                 reset: header("X-RateLimit-Reset").flatMap { TimeInterval($0) }.map { Date(timeIntervalSince1970: $0) },
                                 retryAfter: header("Retry-After").flatMap { TimeInterval($0) })
            if status == 429, attempt == 0 { attempt += 1; continue }
            if status == 401 || (status == 400 && token != nil && String(decoding: data, as: UTF8.self).contains("Invalid token")) {
                throw SignedOut()
            }
            guard (200..<300).contains(status) else { throw HTTPError.status(status, endpoint) }
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw Failure(message: "the answer couldn't be read")
            }
            if json["data"] == nil || json["data"] is NSNull,
               let error = (json["errors"] as? [Any])?.first as? [String: Any] {
                throw Failure(message: (error["message"] as? String) ?? "error")
            }
            return json
        }
    }

    // MARK: Accounts

    /// AniList refused the token: signed out, or it expired.
    struct SignedOut: LocalizedError {
        var errorDescription: String? { "AniList signed this app out. Connect again in Settings." }
    }

    /// A signed-in account's token. The implicit grant gives one valid for a year, with no refresh.
    struct Token: Codable, Equatable, Sendable {
        var accessToken: String
        var expiresAt: Date

        func expiresWithin(days: Int, at date: Date = Date()) -> Bool {
            expiresAt < date.addingTimeInterval(TimeInterval(days) * 86_400)
        }
    }

    /// Where sign-in starts: AniList's page, which comes back to `reel://anilist#access_token=…`.
    static var authorizeURL: URL {
        URL(string: "https://anilist.co/api/v2/oauth/authorize?client_id=\(clientID)&response_type=token")!
    }
    static let redirectScheme = "reel"
    static let redirect = "reel://anilist"

    /// The token in the address AniList sent back, or `nil` when it carries none.
    static func token(_ redirect: String, at date: Date = Date()) -> Token? {
        var fragment = redirect.components(separatedBy: "#").dropFirst().joined(separator: "#")
        if fragment.isEmpty { fragment = redirect.components(separatedBy: "?").dropFirst().joined(separator: "?") }
        var values: [String: String] = [:]
        for part in fragment.components(separatedBy: "&") {
            let pieces = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pieces.count == 2 else { continue }
            values[pieces[0]] = (pieces[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding) ?? pieces[1]
        }
        guard let access = values["access_token"], !access.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let seconds = values["expires_in"].flatMap(TimeInterval.init) ?? 31_536_000
        return Token(accessToken: access, expiresAt: date.addingTimeInterval(seconds))
    }

    struct Viewer: Codable, Equatable, Sendable {
        var id: Int
        var name: String
        var avatar: URL?
    }

    static func viewer(token: String) async throws -> Viewer {
        let json = try await post("query { Viewer { id name avatar { medium } } }", [:], token: token)
        guard let viewer = (json["data"] as? [String: Any])?["Viewer"] as? [String: Any] else {
            throw Failure(message: "it didn't say who signed in")
        }
        return Viewer(id: JSONValue.int(viewer["id"]) ?? 0, name: (viewer["name"] as? String) ?? "",
                      avatar: ((viewer["avatar"] as? [String: Any])?["medium"] as? String).flatMap(URL.init(string:)))
    }

    /// One title on someone's AniList list.
    struct ListEntry: Codable, Equatable, Sendable {
        var mediaID: Int
        /// CURRENT, PLANNING, COMPLETED, DROPPED, PAUSED, REPEATING.
        var status: String
        var progress: Int = 0
        /// 0–100, whatever scale the account shows scores in.
        var score: Int = 0
        var item: MediaItem
    }

    /// Every anime on an account's list.
    static func list(token: String, userID: Int) async throws -> [ListEntry] {
        let query = "query ($user: Int) { MediaListCollection(userId: $user, type: ANIME) { lists { entries { mediaId status progress " +
            "score(format: POINT_100) media { \(mediaFields) } } } } }"
        return entries(try await post(query, ["user": userID], token: token))
    }

    static func entries(_ json: [String: Any]) -> [ListEntry] {
        let lists = (((json["data"] as? [String: Any])?["MediaListCollection"] as? [String: Any])?["lists"] as? [Any]) ?? []
        var seen = Set<Int>()
        var found: [ListEntry] = []
        for list in lists {
            for raw in ((list as? [String: Any])?["entries"] as? [Any]) ?? [] {
                guard let entry = raw as? [String: Any], let id = JSONValue.int(entry["mediaId"]),
                      let media = entry["media"] as? [String: Any], let item = item(media), seen.insert(id).inserted else { continue }
                found.append(ListEntry(mediaID: id, status: (entry["status"] as? String) ?? "PLANNING",
                                       progress: JSONValue.int(entry["progress"]) ?? 0,
                                       score: (entry["score"] as? Double).map { Int($0) } ?? JSONValue.int(entry["score"]) ?? 0,
                                       item: item))
            }
        }
        return found
    }

    /// Saves a title's place on the list; only the fields given change.
    static func save(token: String, mediaID: Int, status: String? = nil, progress: Int? = nil, score: Int? = nil) async throws {
        let query = "mutation ($id: Int, $status: MediaListStatus, $progress: Int, $score: Int) { " +
            "SaveMediaListEntry(mediaId: $id, status: $status, progress: $progress, scoreRaw: $score) { id status progress } }"
        var variables: [String: Any] = ["id": mediaID]
        if let status { variables["status"] = status }
        if let progress { variables["progress"] = progress }
        if let score { variables["score"] = score }
        _ = try await post(query, variables, token: token)
    }

    /// Keeps requests inside AniList's limit, read from its own headers rather than hard-coded: the
    /// limit was 90 a minute and is 30 today. When none are left, or after a 429, requests wait for
    /// the reset.
    actor RateLimiter {
        private let clock: @Sendable () -> Date
        private let sleep: @Sendable (TimeInterval) async -> Void
        private(set) var remaining: Int?
        private(set) var resumeAt: Date?

        init(clock: @escaping @Sendable () -> Date = { Date() },
             sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) }) {
            self.clock = clock
            self.sleep = sleep
        }

        func awaitTurn() async {
            guard let until = resumeAt else { return }
            let wait = until.timeIntervalSince(clock())
            resumeAt = nil
            if wait > 0 { await sleep(wait) }
        }

        /// What a response said: its status, and the limit headers when present.
        func record(status: Int, remaining: Int?, reset: Date?, retryAfter: TimeInterval?) {
            if let remaining { self.remaining = remaining }
            if status == 429 {
                resumeAt = retryAfter.map { clock().addingTimeInterval($0) } ?? reset ?? clock().addingTimeInterval(60)
            } else if let remaining, remaining <= 0 {
                resumeAt = reset ?? clock().addingTimeInterval(60)
            } else {
                resumeAt = nil
            }
        }
    }
}
