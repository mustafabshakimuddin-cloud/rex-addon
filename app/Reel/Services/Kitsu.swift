import Foundation

/// Kitsu's API: sign-in with the account's email and password (Kitsu has no web sign-in for apps),
/// then JSON:API reads and writes of the library. `kitsu.io` answers apps directly; `kitsu.app`
/// puts sign-in and writes behind a browser check.
enum Kitsu {
    nonisolated(unsafe) static var base = "https://kitsu.io/api"
    /// Kitsu's published client for apps.
    private static let clientID = "dd031b32d2f56c990b1425efe6c42ad847e7fe3ab46bf1299f05ecd856bdb7dd"
    private static let clientSecret = "54d7307928f63414defd96399fc31ba847961ceaecef3a5fd93144e960c0e151"
    private static let jsonAPI = "application/vnd.api+json"

    struct Failure: LocalizedError, Equatable {
        var message: String
        var errorDescription: String? { message }
    }

    /// Signs in; the password is sent to Kitsu once and never kept.
    static func signIn(email: String, password: String) async throws -> TrackerToken {
        let body = "grant_type=password&username=\(form(email.trimmingCharacters(in: .whitespacesAndNewlines)))&password=\(form(password))"
        guard let token = try await tokenRequest(body) else { throw Failure(message: "Kitsu didn't accept that email and password.") }
        return token
    }

    static func refresh(_ token: TrackerToken) async throws -> TrackerToken? {
        guard let refresh = token.refreshToken else { return nil }
        guard let fresh = try await tokenRequest("grant_type=refresh_token&refresh_token=\(form(refresh))") else {
            throw TrackerSignedOut(tracker: .kitsu)
        }
        return fresh
    }

    private static func tokenRequest(_ body: String) async throws -> TrackerToken? {
        var request = URLRequest(url: try HTTP.url(base + "/oauth/token"))
        request.httpMethod = "POST"
        request.httpBody = Data("\(body)&client_id=\(clientID)&client_secret=\(clientSecret)".utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, status) = try await send(request)
        if status == 400 || status == 401 { return nil }
        try check(status, data)
        return token((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
    }

    /// A token answer: an access token, its lifetime (30 days today) and a refresh token.
    static func token(_ json: [String: Any]?, at date: Date = Date()) -> TrackerToken? {
        guard let access = json?["access_token"] as? String, !access.isEmpty else { return nil }
        let seconds = JSONValue.int(json?["expires_in"]).map(TimeInterval.init) ?? 2_592_000
        return TrackerToken(accessToken: access, expiresAt: date.addingTimeInterval(seconds), refreshToken: json?["refresh_token"] as? String)
    }

    private static func form(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
    }

    private static func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await HTTP.session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func check(_ status: Int, _ data: Data) throws {
        guard !(200..<300).contains(status) else { return }
        if status == 403, String(decoding: data.prefix(64), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
            throw Failure(message: "Kitsu asked for a browser check. Try again later.")
        }
        throw HTTPError.status(status, URL(string: base) ?? URL(string: "https://kitsu.io")!)
    }

    private static func call(_ method: String, _ path: String, token: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: try HTTP.url(base + path))
        request.httpMethod = method
        request.setValue(jsonAPI, forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue(jsonAPI, forHTTPHeaderField: "Content-Type")
        }
        let (data, status) = try await send(request)
        if status == 401 { throw TrackerSignedOut(tracker: .kitsu) }
        try check(status, data)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
    }

    /// Who's signed in. Kitsu answers a refused token with nobody rather than an error.
    static func viewer(token: String) async throws -> TrackerViewer {
        let json = try await call("GET", "/edge/users?filter%5Bself%5D=true&fields%5Busers%5D=name,avatar", token: token)
        guard let user = (json["data"] as? [Any])?.first as? [String: Any], let id = JSONValue.int(user["id"]) else {
            throw TrackerSignedOut(tracker: .kitsu)
        }
        let attributes = user["attributes"] as? [String: Any]
        return TrackerViewer(id: id, name: (attributes?["name"] as? String) ?? "",
                             avatar: ((attributes?["avatar"] as? [String: Any])?["small"] as? String).flatMap(URL.init(string:)))
    }

    /// One row of a Kitsu library, before it is matched to a title.
    struct LibraryRow: Equatable, Sendable {
        var entryID: String
        var animeID: Int
        var status: String
        var progress: Int
        var score: Int
        var title: String?
        var poster: URL?
        var episodes: Int?
        var format: String?
        var finished: Bool
        var nsfw: Bool
    }

    /// Every anime in a library, 500 rows a page.
    static func library(token: String, userID: Int) async throws -> [LibraryRow] {
        var rows: [LibraryRow] = []
        var offset = 0
        while offset <= 20_000 {
            let json = try await call("GET", "/edge/library-entries?filter%5BuserId%5D=\(userID)&filter%5Bkind%5D=anime&include=anime" +
                "&fields%5Banime%5D=canonicalTitle,episodeCount,status,subtype,nsfw,posterImage&page%5Blimit%5D=500&page%5Boffset%5D=\(offset)",
                token: token)
            let page = self.rows(json)
            rows += page
            if page.isEmpty || (json["links"] as? [String: Any])?["next"] as? String == nil { break }
            offset += 500
        }
        return rows
    }

    static func rows(_ json: [String: Any]) -> [LibraryRow] {
        var anime: [String: [String: Any]] = [:]
        for case let item as [String: Any] in (json["included"] as? [Any]) ?? [] where item["type"] as? String == "anime" {
            if let id = JSONValue.string(item["id"]) { anime[id] = item["attributes"] as? [String: Any] ?? [:] }
        }
        return ((json["data"] as? [Any]) ?? []).compactMap { raw -> LibraryRow? in
            guard let entry = raw as? [String: Any], let entryID = JSONValue.string(entry["id"]),
                  let animeRef = ((entry["relationships"] as? [String: Any])?["anime"] as? [String: Any])?["data"] as? [String: Any],
                  let animeKey = JSONValue.string(animeRef["id"]), let animeID = Int(animeKey) else { return nil }
            let attributes = entry["attributes"] as? [String: Any] ?? [:]
            let info = anime[animeKey] ?? [:]
            let poster = info["posterImage"] as? [String: Any]
            return LibraryRow(entryID: entryID, animeID: animeID,
                              status: status(attributes["status"] as? String, reconsuming: attributes["reconsuming"] as? Bool ?? false),
                              progress: JSONValue.int(attributes["progress"]) ?? 0,
                              score: (JSONValue.int(attributes["ratingTwenty"]) ?? 0) * 5,
                              title: info["canonicalTitle"] as? String,
                              poster: ((poster?["medium"] ?? poster?["original"]) as? String).flatMap(URL.init(string:)),
                              episodes: JSONValue.int(info["episodeCount"]), format: info["subtype"] as? String,
                              finished: info["status"] as? String == "finished", nsfw: info["nsfw"] as? Bool ?? false)
        }
    }

    /// Kitsu's statuses in AniList's words, which Reel uses for every service.
    static func status(_ kitsu: String?, reconsuming: Bool = false) -> String {
        switch kitsu {
        case "current": return reconsuming ? "REPEATING" : "CURRENT"
        case "planned": return "PLANNING"
        case "completed": return "COMPLETED"
        case "on_hold": return "PAUSED"
        case "dropped": return "DROPPED"
        default: return "PLANNING"
        }
    }

    static func kitsuStatus(_ status: String) -> String {
        switch status {
        case "CURRENT", "REPEATING": return "current"
        case "COMPLETED": return "completed"
        case "PAUSED": return "on_hold"
        case "DROPPED": return "dropped"
        default: return "planned"
        }
    }

    /// A 0–100 score as Kitsu's 2–20; 0 clears it.
    static func ratingTwenty(_ score: Int) -> Int? {
        score <= 0 ? nil : min(max(Int((Double(score) / 5).rounded()), 2), 20)
    }

    /// The attributes a change sets.
    static func attributes(status: String?, progress: Int?, score: Int?) -> [String: Any] {
        var attributes: [String: Any] = [:]
        if let status {
            attributes["status"] = kitsuStatus(status)
            attributes["reconsuming"] = status == "REPEATING"
        }
        if let progress { attributes["progress"] = progress }
        if let score { attributes["ratingTwenty"] = ratingTwenty(score).map { $0 as Any } ?? NSNull() }
        return attributes
    }

    static func entryID(token: String, userID: Int, animeID: Int) async throws -> String? {
        let json = try await call("GET", "/edge/library-entries?filter%5BuserId%5D=\(userID)&filter%5BanimeId%5D=\(animeID)&fields%5BlibraryEntries%5D=status",
                                  token: token)
        return ((json["data"] as? [Any])?.first as? [String: Any]).flatMap { JSONValue.string($0["id"]) }
    }

    static func update(token: String, entryID: String, status: String?, progress: Int?, score: Int?) async throws {
        _ = try await call("PATCH", "/edge/library-entries/\(entryID)", token: token, body: [
            "data": ["type": "libraryEntries", "id": entryID, "attributes": attributes(status: status, progress: progress, score: score)],
        ])
    }

    static func create(token: String, userID: Int, animeID: Int, status: String?, progress: Int?, score: Int?) async throws -> String? {
        let json = try await call("POST", "/edge/library-entries", token: token, body: [
            "data": [
                "type": "libraryEntries",
                "attributes": attributes(status: status ?? "PLANNING", progress: progress, score: score),
                "relationships": [
                    "user": ["data": ["type": "users", "id": String(userID)]],
                    "anime": ["data": ["type": "anime", "id": String(animeID)]],
                ],
            ] as [String: Any],
        ])
        return (json["data"] as? [String: Any]).flatMap { JSONValue.string($0["id"]) }
    }

    /// The library as titles Reel can open: each Kitsu id is matched to its AniList title through
    /// the mapping, and AniList fills in the details and content labels. A title with no AniList
    /// match is left out.
    static func entries(_ rows: [LibraryRow], index: AnimeMappingIndex?,
                        lookup: ([Int]) async throws -> [MediaItem]) async -> [TrackerEntry] {
        guard let index else { return [] }
        let matched = rows.compactMap { row in index.kitsu(row.animeID)?.anilistID.map { (row, $0) } }
        let found = (try? await lookup(matched.map(\.1))) ?? []
        var items: [Int: MediaItem] = [:]
        for item in found { if let id = AnimeCatalog.anilistID(item) { items[id] = item } }
        var seen = Set<Int>()
        return matched.compactMap { row, anilist -> TrackerEntry? in
            guard seen.insert(row.animeID).inserted else { return nil }
            var item: MediaItem
            if var known = items[anilist] {
                known.anime?.kitsuID = row.animeID
                item = known
            } else {
                var anime = AnimeInfo(anilistID: anilist)
                anime.kitsuID = row.animeID
                anime.episodes = row.episodes
                anime.status = row.finished ? "FINISHED" : nil
                anime.labels = ContentLabels(kitsuNSFW: row.nsfw)
                item = MediaItem(id: "anilist:\(anilist)", kind: row.format == "movie" ? .movie : .series,
                                 name: row.title ?? "Kitsu \(row.animeID)", poster: row.poster, anime: anime)
            }
            return TrackerEntry(mediaID: row.animeID, status: row.status, progress: row.progress, score: row.score, item: item)
        }
    }
}

/// Kitsu for `TrackerStore`. Library entry ids are remembered from the last list so most saves are one request.
final class KitsuAccount: TrackerAccount, @unchecked Sendable {
    var tracker: Tracker { .kitsu }
    private let lock = NSLock()
    private var entryIDs: [Int: String] = [:]

    func viewer(token: String) async throws -> TrackerViewer { try await Kitsu.viewer(token: token) }

    func list(token: String, userID: Int) async throws -> [TrackerEntry] {
        let rows = try await Kitsu.library(token: token, userID: userID)
        let ids = Dictionary(rows.map { ($0.animeID, $0.entryID) }, uniquingKeysWith: { first, _ in first })
        lock.withLock { entryIDs = ids }
        if AnimeMappingStore.current == nil { await AnimeMappingStore.shared.prepare() }
        return await Kitsu.entries(rows, index: AnimeMappingStore.current) { try await AniList.media(ids: $0) }
    }

    func save(token: String, userID: Int, mediaID: Int, status: String?, progress: Int?, score: Int?) async throws {
        let known = lock.withLock { entryIDs[mediaID] }
        let entryID: String?
        if let known { entryID = known } else { entryID = try await Kitsu.entryID(token: token, userID: userID, animeID: mediaID) }
        if let entryID {
            try await Kitsu.update(token: token, entryID: entryID, status: status, progress: progress, score: score)
        } else if let created = try await Kitsu.create(token: token, userID: userID, animeID: mediaID, status: status, progress: progress, score: score) {
            lock.withLock { entryIDs[mediaID] = created }
        }
    }

    func refresh(_ token: TrackerToken) async throws -> TrackerToken? { try await Kitsu.refresh(token) }
}
