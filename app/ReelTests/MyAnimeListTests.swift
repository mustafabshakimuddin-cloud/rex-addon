import Foundation
import Testing
@testable import Reel

/// MyAnimeList: PKCE sign-in, reading a list in Reel's words, and what a change sends.
@Suite(.serialized)
struct MyAnimeListTests {
    // A real answer (2026-11-29) from a public list, trimmed to two rows; the second is labelled hentai.
    private let listAnswer = """
    {"data":[
      {"node":{"id":48,"title":".hack//Sign","main_picture":{"medium":"https://cdn.myanimelist.net/images/anime/1443/94665.jpg","large":"https://cdn.myanimelist.net/images/anime/1443/94665l.jpg"},
       "num_episodes":26,"status":"finished_airing","media_type":"tv","nsfw":"white","genres":[{"id":2,"name":"Adventure"},{"id":10,"name":"Fantasy"}],"rating":"pg_13"},
       "list_status":{"status":"completed","score":7,"num_episodes_watched":26,"is_rewatching":false}},
      {"node":{"id":320,"title":"A Kite","num_episodes":2,"status":"finished_airing","media_type":"ova","nsfw":"gray",
       "genres":[{"id":1,"name":"Action"},{"id":12,"name":"Hentai"}],"rating":"rx"},
       "list_status":{"status":"completed","score":5,"num_episodes_watched":2,"is_rewatching":true}}],
     "paging":{}}
    """

    private func json(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func readsAListInReelsWords() throws {
        let rows = MyAnimeList.rows(try json(listAnswer))
        #expect(rows.map(\.malID) == [48, 320])
        #expect(rows[0].status == "COMPLETED")
        #expect(rows[0].score == 70)
        #expect(rows[0].progress == 26)
        // MAL keeps a rewatch Completed, with a flag.
        #expect(rows[1].status == "REPEATING")
        #expect(rows[1].genres == ["Action", "Hentai"])
        #expect(rows[1].rating == "rx")
    }

    @Test func statusesAndScoresBothWays() {
        for status in ["CURRENT", "PLANNING", "COMPLETED", "PAUSED", "DROPPED"] {
            #expect(MyAnimeList.status(MyAnimeList.malStatus(status)) == status)
        }
        #expect(MyAnimeList.form(status: "REPEATING", progress: 3, score: 80) == "status=completed&is_rewatching=true&num_watched_episodes=3&score=8")
        #expect(MyAnimeList.form(status: nil, progress: nil, score: 0) == "score=0")
    }

    @Test func matchedTitlesKeepMalsLabels() async throws {
        let index = AnimeMappingIndex([AnimeMappingEntry(anilistID: 48, malID: 48, type: "TV"),
                                       AnimeMappingEntry(anilistID: 320, malID: 320, type: "OVA")])
        let entries = await MyAnimeList.entries(MyAnimeList.rows(try json(listAnswer)), index: index) { ids in
            ids.map { MediaItem(id: "anilist:\($0)", kind: .series, name: "A\($0)", anime: AnimeInfo(anilistID: $0)) }
        }
        #expect(entries.map(\.mediaID) == [48, 320])
        #expect(entries[1].item.anime?.malID == 320)
        // MAL's own label is enough to block it, whatever AniList said.
        #expect(!ContentPolicy.isShown(entries[1].item, filter: ContentFilter(blockNSFW: false), blocklist: ContentBlocklist()))
        #expect(ContentPolicy.isShown(entries[0].item, filter: ContentFilter(), blocklist: ContentBlocklist()))
    }

    /// Keys kept in memory, not the Keychain, with the client a user registered.
    private func useOwnClient(_ id: String) {
        let box = Box()
        ServiceKeys.read = { box.values[$0] }
        ServiceKeys.write = { box.values[$1] = $0 }
        ServiceKeys.malClientID = id
    }

    private final class Box: @unchecked Sendable { var values: [String: String] = [:] }

    @Test func signInNeedsYourOwnClient() {
        useOwnClient("")
        #expect(throws: MyAnimeList.Failure.self) { try MyAnimeList.startSignIn() }
    }

    @Test func signInStartsWithPkceAndChecksState() async throws {
        useOwnClient("my-own-client")
        MyAnimeList.defaults = UserDefaults(suiteName: "mal-\(UUID().uuidString)")!
        defer { MyAnimeList.defaults = .standard }
        let url = try MyAnimeList.startSignIn().absoluteString
        #expect(url.hasPrefix("\(MyAnimeList.authBase)/authorize?response_type=code&client_id=\(MyAnimeList.clientID)&code_challenge="))
        #expect(url.contains("code_challenge_method=plain") && url.contains("redirect_uri=reel%3A%2F%2Fmal"))
        let verifier = url.components(separatedBy: "code_challenge=")[1].components(separatedBy: "&")[0]
        #expect((43...128).contains(verifier.count))
        // A redirect for another sign-in is refused before anything is sent.
        await #expect(throws: MyAnimeList.Failure.self) { try await MyAnimeList.finishSignIn("reel://mal?code=C&state=other") }
        #expect(MyAnimeList.code("reel://mal?code=abc&state=s")?.code == "abc")
        #expect(MyAnimeList.code("reel://mal?error=access_denied&state=s") == nil)
    }

    @Test func readsTokens() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let token = try #require(MyAnimeList.token(try json(#"{"access_token":"A","expires_in":2678400,"refresh_token":"R"}"#), at: at))
        #expect(token == TrackerToken(accessToken: "A", expiresAt: at.addingTimeInterval(2_678_400), refreshToken: "R"))
    }
}
