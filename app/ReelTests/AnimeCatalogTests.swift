import Foundation
import Testing
@testable import Reel

/// Anime title pages, episodes, stream ids, Trakt's IMDb form and labels learned in the background.
struct AnimeCatalogTests {
    private let aniZip = #"""
    {"mappings":{"anilist_id":104578,"mal_id":38524,"kitsu_id":41982,"imdb_id":"tt2560140"},
     "episodes":{
       "1":{"seasonNumber":3,"episodeNumber":13,"title":{"en":"The Town Where Everything Began","x-jat":"Hajimari no Machi"},"airDateUtc":"2019-04-28T15:30:00Z","image":"https://img/1.jpg","overview":"Shiganshina."},
       "2":{"seasonNumber":3,"episodeNumber":14,"title":{"en":"Thunder Spears"},"airDateUtc":"2019-05-05T15:30:00Z"}}}
    """#

    private var table: AnimeEpisodeTable { AnimeEpisodeTable.parse(Data(aniZip.utf8))! }

    @Test func finishedShowEpisodesCarryProgressAndStreamIds() {
        let anime = AnimeInfo(anilistID: 104578, kitsuID: 41982, imdbID: "tt2560140", status: "FINISHED", episodes: 10)
        let episodes = AnimeCatalog.episodes(anime, table: table, mapping: nil, languages: ["en"])
        #expect(episodes.count == 10)
        let first = episodes[0]
        #expect(first.id == "tt2560140:3:13")          // shared with the Cinemeta page
        #expect(first.streamID == "kitsu:41982:1")     // what Torrentio is asked
        #expect(first.season == 1 && first.number == 1)
        #expect(first.title == "The Town Where Everything Began")
        #expect(first.thumbnail == URL(string: "https://img/1.jpg"))
        #expect(first.released == ISO8601DateFormatter().date(from: "2019-04-28T15:30:00Z"))
        #expect(episodes[9].title == "Episode 10")
        #expect(episodes[9].streamID == "kitsu:41982:10")
    }

    @Test func titlesFollowTheLanguageOrder() {
        let anime = AnimeInfo(anilistID: 104578, kitsuID: 41982, status: "FINISHED", episodes: 1)
        #expect(AnimeCatalog.episodes(anime, table: table, mapping: nil, languages: ["x-jat", "en"])[0].title == "Hajimari no Machi")
    }

    @Test func anAiringShowListsUpToItsNextEpisode() {
        let next = Date().addingTimeInterval(6 * 86_400)
        let anime = AnimeInfo(anilistID: 7, kitsuID: 70, status: "RELEASING", episodes: 24, nextEpisode: 10, nextEpisodeAt: next)
        let episodes = AnimeCatalog.episodes(anime, table: nil, mapping: nil)
        #expect(episodes.count == 10)
        #expect(episodes.last?.released == next)
        #expect(episodes.last?.hasAired == false)
        #expect(episodes[2].id == "anilist:7:3")
    }

    @Test func withoutATableTheMappingOffsetIsUsed() {
        let mapping = AnimeMappingEntry(anilistID: 104578, imdbIDs: ["tt2560140"], tvdbSeason: 3, tvdbEpisodeOffset: 12)
        let anime = AnimeInfo(anilistID: 104578, imdbID: "tt2560140", status: "FINISHED", episodes: 2)
        let episodes = AnimeCatalog.episodes(anime, table: nil, mapping: mapping)
        #expect(episodes.map(\.id) == ["tt2560140:3:13", "tt2560140:3:14"])
        #expect(episodes[1].streamID == "tt2560140:3:14")
    }

    @Test func completeTakesIdsFromAniZipAndTheMapping() {
        let anime = AnimeCatalog.complete(AnimeInfo(anilistID: 104578), table: table, mapping: nil)
        #expect(anime.kitsuID == 41982)
        #expect(anime.imdbID == "tt2560140")
        #expect(anime.malID == 38524)
    }

    @Test func sourcesAreAskedByStreamId() {
        let item = MediaItem(id: "anilist:104578", kind: .series, name: "AoT", anime: AnimeInfo(anilistID: 104578, kitsuID: 41982))
        let episode = Episode(id: "tt2560140:3:13", season: 1, number: 1, title: "E1", streamID: "kitsu:41982:1")
        #expect(PlaybackTarget(item: item, episode: episode).sourceLookup == StreamLookup(kind: .series, videoID: "kitsu:41982:1"))
        let film = MediaItem(id: "anilist:21519", kind: .movie, name: "Your Name", anime: AnimeInfo(anilistID: 21519, kitsuID: 11614, format: "MOVIE"))
        #expect(PlaybackTarget(item: film).sourceLookup == StreamLookup(kind: .movie, videoID: "kitsu:11614"))
        let plain = MediaItem(id: "tt0903747", kind: .series, name: "Show")
        let plainEpisode = Episode(id: "tt0903747:1:2", season: 1, number: 2, title: "E2")
        #expect(PlaybackTarget(item: plain, episode: plainEpisode).sourceLookup == StreamLookup(kind: .series, videoID: "tt0903747:1:2"))
    }

    @Test func traktGetsTheIMDbForm() throws {
        let item = MediaItem(id: "anilist:104578", kind: .series, name: "AoT", anime: AnimeInfo(anilistID: 104578, imdbID: "tt2560140"))
        let form = try #require(PlaybackTarget(item: item, episode: Episode(id: "tt2560140:3:13", season: 1, number: 1, title: "E1")).imdbForm())
        #expect(form.item.id == "tt2560140")
        #expect(form.episode?.season == 3 && form.episode?.number == 13)
        #expect(PlaybackTarget(item: item, episode: Episode(id: "anilist:104578:1", season: 1, number: 1, title: "E1")).imdbForm() == nil)
        let film = MediaItem(id: "anilist:21519", kind: .movie, name: "Your Name",
                             anime: AnimeInfo(anilistID: 21519, imdbID: "tt5311514", format: "MOVIE"))
        #expect(PlaybackTarget(item: film).imdbForm()?.item.id == "tt5311514")
        let plain = PlaybackTarget(item: MediaItem(id: "tt0111161", kind: .movie, name: "Film"))
        #expect(plain.imdbForm() == plain)
        #expect(item.imdbItem()?.id == "tt2560140")
        #expect(MediaItem(id: "anilist:5", kind: .series, name: "X").imdbItem() == nil)
    }

    @Test func relationsAreFilteredLikeAnyList() throws {
        let json = #"""
        {"id":1,"format":"TV","isAdult":false,"genres":["Action"],"title":{"romaji":"Main"},"duration":24,
         "startDate":{"year":2020,"month":4,"day":2},"trailer":{"id":"abc\t","site":"youtube"},"studios":{"nodes":[{"name":"MAPPA"}]},
         "relations":{"edges":[
           {"relationType":"SEQUEL","node":{"type":"ANIME","id":2,"format":"TV","isAdult":false,"genres":["Action"],"title":{"romaji":"Second"}}},
           {"relationType":"SIDE_STORY","node":{"type":"ANIME","id":3,"format":"OVA","isAdult":false,"genres":["Ecchi"],"title":{"romaji":"Beach OVA"}}},
           {"relationType":"SPIN_OFF","node":{"type":"ANIME","id":4,"format":"OVA","isAdult":true,"genres":["Hentai"],"title":{"romaji":"Never"}}},
           {"relationType":"ADAPTATION","node":{"type":"MANGA","id":5,"title":{"romaji":"The Manga"}}}]}}
        """#
        let media = try #require((try JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any])
        let saved = ContentBlocklist.current
        ContentBlocklist.current = ContentBlocklist()
        defer { ContentBlocklist.current = saved }
        let blocked = try #require(AniList.detail(media, filter: ContentFilter(blockNSFW: true)))
        #expect(blocked.relations.map(\.item.name) == ["Second"])
        #expect(blocked.relations.first?.title == "Sequel")
        let allowed = try #require(AniList.detail(media, filter: ContentFilter(blockNSFW: false)))
        #expect(allowed.relations.map(\.item.name) == ["Second", "Beach OVA"])
        #expect(allowed.studios == ["MAPPA"])
        #expect(allowed.trailerYouTubeID == "abc")
        #expect(allowed.durationMinutes == 24)
        #expect(allowed.startDate == ISO8601DateFormatter().date(from: "2020-04-02T00:00:00Z"))
    }

    @Test func theMainEntryDecidesForASharedIMDbId() {
        let entries = [
            AnimeMappingEntry(anilistID: 30, imdbIDs: ["tt1"], tvdbSeason: 0, type: "OVA"),
            AnimeMappingEntry(anilistID: 20, imdbIDs: ["tt1"], tvdbSeason: 2, type: "TV"),
            AnimeMappingEntry(anilistID: 10, imdbIDs: ["tt1"], tvdbSeason: 1, type: "TV"),
        ]
        #expect(AnimeLabelLookup.mainEntry(entries)?.anilistID == 10)
    }

    @MainActor @Test func labelsAreLookedUpByMainEntry() async throws {
        let index = AnimeMappingIndex([
            AnimeMappingEntry(anilistID: 10, kitsuID: 100, imdbIDs: ["tt1"], tvdbSeason: 1, type: "TV"),
            AnimeMappingEntry(anilistID: 20, imdbIDs: ["tt2"], tvdbSeason: 1, type: "TV"),
        ])
        let lookup = AnimeLabelLookup(fetch: { ids in
            ids.map { id in
                MediaItem(id: "anilist:\(id)", kind: .series, name: "A\(id)",
                          anime: AnimeInfo(anilistID: id, labels: ContentLabels(anilistGenres: id == 10 ? ["Ecchi"] : ["Drama"])))
            }
        }) { _ in }
        let learned = try await lookup.lookup(["tt1", "tt2", "tt3"], index: index)
        #expect(Set(learned.keys) == ["tt1", "tt2"])
        #expect(learned["tt1"]?.imdbID == "tt1")
        #expect(learned["tt1"]?.kitsuID == 100)
    }

    @Test func mappingStoreKeepsItsCopyWhenADownloadFails() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("anime-list-\(UUID().uuidString).json")
        let store = AnimeMappingStore(file: file)
        let good = Data(#"[{"anilist_id":1,"imdb_id":["tt1"]}]"#.utf8)
        AnimeMappingStore.current = nil
        await store.prepare { good }
        #expect(AnimeMappingStore.current?.isAnime(imdbID: "tt1") == true)
        // A stale copy with a failing download stays in use; so does a broken download.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 86_400)], ofItemAtPath: file.path)
        await store.prepare { throw URLError(.notConnectedToInternet) }
        #expect(AnimeMappingStore.current?.isAnime(imdbID: "tt1") == true)
        await store.prepare { Data("not json".utf8) }
        #expect(AnimeMappingStore.current?.isAnime(imdbID: "tt1") == true)
        AnimeMappingStore.current = nil
    }
}
