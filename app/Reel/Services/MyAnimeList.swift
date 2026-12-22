import Foundation

/// MyAnimeList's API v2. Sign-in is OAuth with PKCE on MAL's own page (the registered client has
/// no secret; MAL allows only the `plain` challenge), coming back to `reel://mal?code=…`. Tokens
/// last a month and are refreshed.
enum MyAnimeList {
    /// Your own registered client (Settings): type "other", redirect `reel://mal`. Reel ships none.
    static var clientID: String { ServiceKeys.malClientID }
    static let redirect = "reel://mal"
    static let redirectScheme = "reel"
    nonisolated(unsafe) static var authBase = "https://myanimelist.net/v1/oauth2"
    nonisolated(unsafe) static var apiBase = "https://api.myanimelist.net/v2"
    nonisolated(unsafe) static var defaults = UserDefaults.standard
    private static let pendingKey = "mal.pendingSignIn"
    private static let verifierCharacters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    struct Failure: LocalizedError, Equatable {
        var message: String
        var errorDescription: String? { message }
    }

    /// A sign-in under way: kept until MAL sends the browser back.
    struct PendingSignIn: Codable, Equatable {
        var verifier: String
        var state: String
    }

    /// Starts a sign-in: the page to open.
    static func startSignIn() throws -> URL {
        guard !clientID.isEmpty else { throw Failure(message: "Enter your MyAnimeList client ID first.") }
        func token(_ length: Int) -> String {
            var generator = SystemRandomNumberGenerator()
            return String((0..<length).map { _ in verifierCharacters.randomElement(using: &generator)! })
        }
        let pending = PendingSignIn(verifier: token(96), state: token(24))
        defaults.set(try? JSONEncoder().encode(pending), forKey: pendingKey)
        return authorizeURL(pending)
    }

    static func authorizeURL(_ pending: PendingSignIn) -> URL {
        URL(string: "\(authBase)/authorize?response_type=code&client_id=\(form(clientID))&code_challenge=\(pending.verifier)" +
            "&code_challenge_method=plain&state=\(pending.state)&redirect_uri=\(form(redirect))")!
    }

    /// The code and state in the address MAL sent back, or `nil` when it carries none (a refusal).
    static func code(_ redirect: String) -> (code: String, state: String?)? {
        guard let items = URLComponents(string: redirect)?.queryItems,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else { return nil }
        return (code, items.first { $0.name == "state" }?.value)
    }

    /// Finishes a sign-in from the address MAL sent back.
    static func finishSignIn(_ redirect: String) async throws -> TrackerToken {
        guard let pending = defaults.data(forKey: pendingKey).flatMap({ try? JSONDecoder().decode(PendingSignIn.self, from: $0) }) else {
            throw Failure(message: "That MyAnimeList sign-in has ended. Connect again.")
        }
        guard let (code, state) = code(redirect) else { throw Failure(message: "MyAnimeList didn't sign you in. Try again.") }
        guard state == pending.state else { throw Failure(message: "That MyAnimeList sign-in has ended. Connect again.") }
        defaults.removeObject(forKey: pendingKey)
        guard let token = try await tokenRequest("grant_type=authorization_code&code=\(form(code))&code_verifier=\(pending.verifier)&redirect_uri=\(form(self.redirect))") else {
            throw Failure(message: "MyAnimeList didn't accept the sign-in. Try again.")
        }
        return token
    }

    static func refresh(_ token: TrackerToken) async throws -> TrackerToken? {
        guard let refresh = token.refreshToken else { return nil }
        guard let fresh = try await tokenRequest("grant_type=refresh_token&refresh_token=\(form(refresh))") else {
            throw TrackerSignedOut(tracker: .mal)
        }
        return fresh
    }

    private static func tokenRequest(_ body: String) async throws -> TrackerToken? {
        var request = URLRequest(url: try HTTP.url(authBase + "/token"))
        request.httpMethod = "POST"
        request.httpBody = Data("client_id=\(form(clientID))&\(body)".utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await HTTP.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 400 || status == 401 { return nil }
        guard (200..<300).contains(status) else { throw HTTPError.status(status, request.url!) }
        return token((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
    }

    /// A token answer: an access token, its lifetime (31 days today) and a refresh token.
    static func token(_ json: [String: Any]?, at date: Date = Date()) -> TrackerToken? {
        guard let access = json?["access_token"] as? String, !access.isEmpty else { return nil }
        let seconds = JSONValue.int(json?["expires_in"]).map(TimeInterval.init) ?? 2_678_400
        return TrackerToken(accessToken: access, expiresAt: date.addingTimeInterval(seconds), refreshToken: json?["refresh_token"] as? String)
    }

    private static func form(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
    }

    private static func call(_ url: String, token: String, method: String = "GET", body: String? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: try HTTP.url(url))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await HTTP.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw TrackerSignedOut(tracker: .mal) }
        guard (200..<300).contains(status) else { throw HTTPError.status(status, request.url!) }
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
    }

    static func viewer(token: String) async throws -> TrackerViewer {
        let json = try await call("\(apiBase)/users/@me?fields=id,name,picture", token: token)
        guard let id = JSONValue.int(json["id"]) else { throw Failure(message: "MyAnimeList didn't say who signed in.") }
        return TrackerViewer(id: id, name: (json["name"] as? String) ?? "", avatar: (json["picture"] as? String).flatMap(URL.init(string:)))
    }

    /// One row of a MAL list, before it is matched to a title.
    struct LibraryRow: Equatable, Sendable {
        var malID: Int
        var status: String
        var progress: Int
        var score: Int
        var title: String?
        var poster: URL?
        var episodes: Int?
        var format: String?
        var finished: Bool
        var genres: [String]
        var rating: String?
    }

    /// The whole list, 1,000 rows a page, NSFW titles included so the content rules can judge them.
    static func library(token: String) async throws -> [LibraryRow] {
        var rows: [LibraryRow] = []
        var next: String? = "\(apiBase)/users/@me/animelist?fields=list_status,num_episodes,status,media_type,genres,rating&limit=1000&nsfw=true"
        var pages = 0
        while let url = next, pages < 30 {
            let json = try await call(url, token: token)
            rows += self.rows(json)
            // The token goes only to MyAnimeList's own API, whatever the next page's address says.
            next = ((json["paging"] as? [String: Any])?["next"] as? String).flatMap { link in
                URL(string: link).flatMap { $0.scheme == "https" && $0.host == URL(string: apiBase)?.host ? link : nil }
            }
            pages += 1
        }
        return rows
    }

    static func rows(_ json: [String: Any]) -> [LibraryRow] {
        ((json["data"] as? [Any]) ?? []).compactMap { raw -> LibraryRow? in
            guard let row = raw as? [String: Any], let node = row["node"] as? [String: Any], let id = JSONValue.int(node["id"]) else { return nil }
            let list = row["list_status"] as? [String: Any] ?? [:]
            let picture = node["main_picture"] as? [String: Any]
            return LibraryRow(
                malID: id,
                status: status(list["status"] as? String, rewatching: list["is_rewatching"] as? Bool ?? false),
                progress: JSONValue.int(list["num_episodes_watched"]) ?? 0,
                score: (JSONValue.int(list["score"]) ?? 0) * 10,
                title: node["title"] as? String,
                poster: ((picture?["large"] ?? picture?["medium"]) as? String).flatMap(URL.init(string:)),
                episodes: JSONValue.int(node["num_episodes"]).flatMap { $0 > 0 ? $0 : nil },
                format: node["media_type"] as? String,
                finished: node["status"] as? String == "finished_airing",
                genres: ((node["genres"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any])?["name"] as? String },
                rating: node["rating"] as? String)
        }
    }

    /// MAL's statuses in AniList's words, which Reel uses for every service. MAL keeps a rewatch Completed.
    static func status(_ mal: String?, rewatching: Bool = false) -> String {
        if rewatching { return "REPEATING" }
        switch mal {
        case "watching": return "CURRENT"
        case "completed": return "COMPLETED"
        case "on_hold": return "PAUSED"
        case "dropped": return "DROPPED"
        default: return "PLANNING"
        }
    }

    static func malStatus(_ status: String) -> String {
        switch status {
        case "CURRENT": return "watching"
        case "COMPLETED", "REPEATING": return "completed"
        case "PAUSED": return "on_hold"
        case "DROPPED": return "dropped"
        default: return "plan_to_watch"
        }
    }

    /// The form a change sends: only the fields set. Scores are MAL's 0–10.
    static func form(status: String?, progress: Int?, score: Int?) -> String {
        var fields: [String] = []
        if let status {
            fields.append("status=\(malStatus(status))")
            fields.append("is_rewatching=\(status == "REPEATING")")
        }
        if let progress { fields.append("num_watched_episodes=\(progress)") }
        if let score { fields.append("score=\(min(max(Int((Double(score) / 10).rounded()), 0), 10))") }
        return fields.joined(separator: "&")
    }

    static func save(token: String, malID: Int, status: String?, progress: Int?, score: Int?) async throws {
        let body = form(status: status, progress: progress, score: score)
        guard !body.isEmpty else { return }
        _ = try await call("\(apiBase)/anime/\(malID)/my_list_status", token: token, method: "PATCH", body: body)
    }

    /// The list as titles Reel can open: each MAL id is matched to its AniList title through the
    /// mapping, and AniList fills in the details; MAL's own labels are kept for the content rules.
    /// A title with no AniList match is left out.
    static func entries(_ rows: [LibraryRow], index: AnimeMappingIndex?,
                        lookup: ([Int]) async throws -> [MediaItem]) async -> [TrackerEntry] {
        guard let index else { return [] }
        let matched = rows.compactMap { row in index.mal(row.malID)?.anilistID.map { (row, $0) } }
        let found = (try? await lookup(matched.map(\.1))) ?? []
        var items: [Int: MediaItem] = [:]
        for item in found { if let id = AnimeCatalog.anilistID(item) { items[id] = item } }
        var seen = Set<Int>()
        return matched.compactMap { row, anilist -> TrackerEntry? in
            guard seen.insert(row.malID).inserted else { return nil }
            var item: MediaItem
            if var known = items[anilist], var anime = known.anime {
                anime.malID = row.malID
                var labels = anime.labels ?? ContentLabels()
                labels.malGenres = row.genres
                labels.malRating = row.rating
                anime.labels = labels
                known.anime = anime
                item = known
            } else {
                var anime = AnimeInfo(anilistID: anilist)
                anime.malID = row.malID
                anime.episodes = row.episodes
                anime.status = row.finished ? "FINISHED" : nil
                anime.labels = ContentLabels(malGenres: row.genres, malRating: row.rating)
                item = MediaItem(id: "anilist:\(anilist)", kind: row.format == "movie" ? .movie : .series,
                                 name: row.title ?? "MyAnimeList \(row.malID)", poster: row.poster, anime: anime)
            }
            return TrackerEntry(mediaID: row.malID, status: row.status, progress: row.progress, score: row.score, item: item)
        }
    }
}

struct MALAccount: TrackerAccount {
    var tracker: Tracker { .mal }
    func viewer(token: String) async throws -> TrackerViewer { try await MyAnimeList.viewer(token: token) }
    func list(token: String, userID: Int) async throws -> [TrackerEntry] {
        let rows = try await MyAnimeList.library(token: token)
        if AnimeMappingStore.current == nil { await AnimeMappingStore.shared.prepare() }
        return await MyAnimeList.entries(rows, index: AnimeMappingStore.current) { try await AniList.media(ids: $0) }
    }
    func save(token: String, userID: Int, mediaID: Int, status: String?, progress: Int?, score: Int?) async throws {
        try await MyAnimeList.save(token: token, malID: mediaID, status: status, progress: progress, score: score)
    }
    func refresh(_ token: TrackerToken) async throws -> TrackerToken? { try await MyAnimeList.refresh(token) }
}
