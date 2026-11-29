import Foundation
import Testing
@testable import Reel

/// Filler and recap flags from Jikan, and Up Next passing over them.
struct EpisodeFlagsTests {
    @Test func readsAPage() throws {
        let text = """
        {"pagination":{"last_visible_page":2,"has_next_page":true},"data":[
          {"mal_id":25,"title":"E25","filler":false,"recap":false},
          {"mal_id":26,"title":"E26","filler":true,"recap":false},
          {"mal_id":27,"title":"E27","filler":false,"recap":true}]}
        """
        let json = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let (flags, more) = EpisodeFlags.parse(json)
        #expect(flags == [26: .filler, 27: .recap])
        #expect(more)
    }

    @Test func upNextPassesOverFillerWhenAsked() {
        let episodes = (25...28).map { Episode(id: "anilist:20:\($0)", season: 1, number: $0, title: "E\($0)") }
        let flags: [String: EpisodeFlag] = ["anilist:20:26": .filler, "anilist:20:27": .recap]
        #expect(EpisodeFlags.next(episodes, after: 0, flags: flags, skip: false)?.number == 26)
        #expect(EpisodeFlags.next(episodes, after: 0, flags: flags, skip: true)?.number == 28)
        #expect(EpisodeFlags.next(Array(episodes.prefix(3)), after: 0, flags: flags, skip: true) == nil)
    }
}
