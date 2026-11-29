import Foundation
import Testing
@testable import Reel

/// Kitsu: reading a library (JSON:API) in Reel's words, and what a change sends.
struct KitsuTests {
    // The shape of a real answer (2026-11-29), trimmed to two rows.
    private let libraryAnswer = """
    {"data":[
      {"id":"18344699","type":"libraryEntries","attributes":{"status":"current","progress":5,"reconsuming":false,"ratingTwenty":17},
       "relationships":{"anime":{"data":{"type":"anime","id":"46474"}}}},
      {"id":"18344700","type":"libraryEntries","attributes":{"status":"current","progress":3,"reconsuming":true,"ratingTwenty":null},
       "relationships":{"anime":{"data":{"type":"anime","id":"1376"}}}}],
     "included":[
      {"id":"46474","type":"anime","attributes":{"canonicalTitle":"Sousou no Frieren","episodeCount":28,"status":"finished","subtype":"TV","nsfw":false,
       "posterImage":{"medium":"https://media.kitsu.app/anime/46474/poster_image/medium.jpg"}}},
      {"id":"1376","type":"anime","attributes":{"canonicalTitle":"Death Note","episodeCount":37,"status":"finished","subtype":"TV","nsfw":false}}],
     "links":{"first":"x"}}
    """

    private func json(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func readsALibraryInReelsWords() throws {
        let rows = Kitsu.rows(try json(libraryAnswer))
        #expect(rows.map(\.animeID) == [46474, 1376])
        #expect(rows[0].status == "CURRENT")
        #expect(rows[0].score == 85)
        #expect(rows[0].episodes == 28)
        // Rewatching is Kitsu's "reconsuming".
        #expect(rows[1].status == "REPEATING")
        #expect(rows[1].score == 0)
    }

    @Test func statusesAndScoresBothWays() {
        for status in ["CURRENT", "PLANNING", "COMPLETED", "PAUSED", "DROPPED"] {
            #expect(Kitsu.status(Kitsu.kitsuStatus(status)) == status)
        }
        #expect(Kitsu.kitsuStatus("REPEATING") == "current")
        #expect(Kitsu.ratingTwenty(80) == 16)
        #expect(Kitsu.ratingTwenty(5) == 2)
        #expect(Kitsu.ratingTwenty(0) == nil)
        let attributes = Kitsu.attributes(status: "REPEATING", progress: 3, score: 0)
        #expect(attributes["status"] as? String == "current")
        #expect(attributes["reconsuming"] as? Bool == true)
        #expect(attributes["progress"] as? Int == 3)
        #expect(attributes["ratingTwenty"] is NSNull)
    }

    @Test func matchesKitsuTitlesToAniList() async throws {
        let index = AnimeMappingIndex([AnimeMappingEntry(anilistID: 154587, kitsuID: 46474, type: "TV")])
        let rows = Kitsu.rows(try json(libraryAnswer))
        let entries = await Kitsu.entries(rows, index: index) { ids in
            #expect(ids == [154587])
            return [MediaItem(id: "anilist:154587", kind: .series, name: "Frieren", anime: AnimeInfo(anilistID: 154587))]
        }
        // Death Note has no AniList match in this mapping, so it is left out.
        #expect(entries.map(\.mediaID) == [46474])
        #expect(entries.first?.item.id == "anilist:154587")
        #expect(entries.first?.item.anime?.kitsuID == 46474)
    }

    @Test func readsTokens() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let token = try #require(Kitsu.token(try json(#"{"access_token":"A","token_type":"bearer","expires_in":2592000,"refresh_token":"R"}"#), at: at))
        #expect(token == TrackerToken(accessToken: "A", expiresAt: at.addingTimeInterval(2_592_000), refreshToken: "R"))
        #expect(Kitsu.token(try json(#"{"error":"invalid_grant"}"#)) == nil)
    }
}
