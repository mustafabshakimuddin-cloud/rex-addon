import Foundation
import Testing
@testable import Reel

/// Release feeds: reading RSS and telling a show's title from a release name.
struct ReleaseFeedParserTests {
    private func rss(_ titles: [String]) -> Data {
        let items = titles.enumerated().map { index, title in
            "<item><title>\(title)</title><link>https://nyaa.si/download/\(index).torrent</link><guid>g-\(index)</guid><nyaa:infoHash>ABCDEF</nyaa:infoHash></item>"
        }.joined()
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?><rss version="2.0" xmlns:nyaa="https://nyaa.si/xmlns/nyaa"><channel><title>Feed</title>\(items)</channel></rss>
        """.utf8)
    }

    @Test func readsRss() throws {
        let items = try #require(ReleaseFeedParser.parse(rss(["[SubsPlease] Sousou no Frieren - 29 (1080p) [8E3F8FA5].mkv"])))
        #expect(items.count == 1)
        #expect(items.first?.infoHash == "abcdef")
        #expect(items.first?.guid == "g-0")
        #expect(ReleaseFeedParser.parse(Data("not xml".utf8)) == nil)
    }

    @Test func showTitlesFromReleaseNames() {
        #expect(ReleaseFeedParser.showKey("[SubsPlease] Sousou no Frieren - 29 (1080p) [8E3F8FA5].mkv") == "sousou no frieren")
        #expect(ReleaseFeedParser.showKey("[Erai-raws] One Piece - 1150 [1080p][Multiple Subtitle][ABCD1234]") == "one piece")
        #expect(ReleaseFeedParser.showKey("Dandadan S02E05 1080p WEB H264-VARYG") == "dandadan")
    }
}

@MainActor
struct ReleaseFeedsTests {
    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var body = Data()
        func serve(_ data: Data) { lock.withLock { body = data } }
        func data() -> Data { lock.withLock { body } }
    }

    private func rss(_ titles: [String]) -> Data {
        let items = titles.enumerated().map { "<item><title>\($1)</title><guid>\($1)</guid></item>" }.joined()
        return Data("<rss><channel>\(items)</channel></rss>".utf8)
    }

    @Test func saysWhatsNewOnceAndNeverFloods() async {
        let server = Server()
        let feeds = ReleaseFeeds(defaults: UserDefaults(suiteName: "feeds-\(UUID().uuidString)")!, load: { _ in server.data() })
        feeds.add("https://feed.example/rss")
        var anime = AnimeInfo(anilistID: 154587)
        anime.titleRomaji = "Sousou no Frieren"
        let frieren = MediaItem(id: "anilist:154587", kind: .series, name: "Frieren: Beyond Journey's End", anime: anime)
        server.serve(rss(["[SubsPlease] Sousou no Frieren - 28 (1080p) [AAAA1111].mkv"]))
        #expect(await feeds.check(following: [frieren]).isEmpty)
        server.serve(rss(["[SubsPlease] Sousou no Frieren - 28 (1080p) [AAAA1111].mkv", "[SubsPlease] Sousou no Frieren - 29 (1080p) [BBBB2222].mkv",
                          "[Judas] Sousou no Frieren (Season 1) [Batch]", "[SubsPlease] Other Show - 03 (1080p) [CCCC3333].mkv"]))
        let found = await feeds.check(following: [frieren])
        #expect(found.map(\.episode) == [29])
        #expect(found.first?.group == "SubsPlease")
        #expect(await feeds.check(following: [frieren]).isEmpty)
    }
}
