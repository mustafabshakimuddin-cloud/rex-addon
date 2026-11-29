import Foundation
import Testing
@testable import Reel

/// Joining catalogue ids, and turning an anime episode into what Torrentio is asked for.
struct AnimeMappingTests {
    // Real rows from the dataset (2026-11-29): One Piece, Attack on Titan, and its Season 3 Part 2,
    // which TVDB counts as season 3 from episode 13. The last two rows are malformed on purpose.
    private let dataset = #"""
    [
      {"type":"TV","anidb_id":69,"anilist_id":21,"imdb_id":["tt0388629"],"kitsu_id":12,"mal_id":21,"themoviedb_id":{"tv":37854},"tvdb_id":81797},
      {"type":"TV","anidb_id":9541,"anilist_id":16498,"imdb_id":["tt2560140"],"kitsu_id":7442,"mal_id":16498,"tvdb_id":267440,"season":{"tvdb":1,"tmdb":1}},
      {"type":"TV","anidb_id":14444,"anilist_id":104578,"imdb_id":["tt2560140"],"kitsu_id":41982,"mal_id":38524,"tvdb_id":267440,"season":{"tvdb":3,"tmdb":3},"episode_offset":{"tvdb":12,"tmdb":12}},
      {"type":"MOVIE","anilist_id":21519,"imdb_id":"tt5311514","kitsu_id":11614,"mal_id":32281},
      {"type":"TV","anidb_id":1},
      "not an entry"
    ]
    """#

    // ani.zip for Attack on Titan Season 3 Part 2, trimmed (2026-11-29).
    private let aniZip = #"""
    {"mappings":{"anilist_id":104578,"mal_id":38524,"kitsu_id":41982,"imdb_id":"tt2560140"},
     "episodes":{
       "1":{"seasonNumber":3,"episodeNumber":13,"absoluteEpisodeNumber":50,"title":{"en":"The Town Where Everything Began","ja":"はじまりの街","x-jat":"Hajimari no Machi"},"airDateUtc":"2019-04-28T15:30:00Z","airdate":"2019-04-29","runtime":24,"overview":"The operation to retake Wall Maria commences in Shiganshina,","image":"https://artworks.thetvdb.com/banners/episodes/267440/6667873.jpg"},
       "2":{"seasonNumber":3,"episodeNumber":14,"absoluteEpisodeNumber":51,"title":{"en":"Thunder Spears","ja":"雷槍","x-jat":"Raisou"},"airDateUtc":"2019-05-05T15:30:00Z","airdate":"2019-05-06","runtime":24},
       "S1":{"seasonNumber":0,"episodeNumber":28,"title":{"en":"Chimi Chara Theater 5"},"airdate":"2019-07-24","runtime":2}}}
    """#

    private var index: AnimeMappingIndex { AnimeMappingIndex.parse(Data(dataset.utf8))! }
    private var table: AnimeEpisodeTable { AnimeEpisodeTable.parse(Data(aniZip.utf8))! }

    @Test func datasetJoinsIdsAndSkipsBadRows() {
        let index = index
        #expect(index.count == 4)
        #expect(index.anilist(104578)?.kitsuID == 41982)
        #expect(index.mal(38524)?.anilistID == 104578)
        #expect(index.kitsu(41982)?.anilistID == 104578)
        // An older file wrote a single IMDb id instead of a list.
        #expect(index.anilist(21519)?.imdbIDs == ["tt5311514"])
        #expect(index.imdb("tt2560140").count == 2)
    }

    @Test func cinemetaTitlesAreAnimeWhenTheDatasetKnowsThem() {
        #expect(index.isAnime(imdbID: "tt0388629"))
        #expect(!index.isAnime(imdbID: "tt0111161"))
        #expect(AnimeMappingIndex.parse(Data("{}".utf8)) == nil)
    }

    @Test func cinemetaEpisodesFindTheirAniListEntry() {
        let index = index
        // S03E13 is the first episode of Season 3 Part 2 on AniList.
        let found = index.entry(imdbID: "tt2560140", season: 3, episode: 13)
        #expect(found?.entry.anilistID == 104578)
        #expect(found?.episode == 1)
        // Season 1 has no offset.
        let first = index.entry(imdbID: "tt2560140", season: 1, episode: 5)
        #expect(first?.entry.anilistID == 16498 && first?.episode == 5)
        // A season the dataset doesn't cover here.
        #expect(index.entry(imdbID: "tt2560140", season: 2, episode: 1) == nil)
    }

    @Test func completeFillsMissingIds() {
        let info = index.complete(AnimeInfo(anilistID: 104578))
        #expect(info.malID == 38524)
        #expect(info.kitsuID == 41982)
        #expect(info.imdbID == "tt2560140")
    }

    @Test func aniZipEpisodes() throws {
        let table = table
        #expect(table.kitsuID == 41982)
        #expect(table.regular.map(\.number) == [1, 2])
        let first = try #require(table.episode(1))
        #expect(first.tvdbSeason == 3)
        #expect(first.tvdbEpisode == 13)
        #expect(first.absolute == 50)
        #expect(first.title(["x-jat", "en"]) == "Hajimari no Machi")
        #expect(first.title(["de", "en"]) == "The Town Where Everything Began")
        #expect(first.airDate == ISO8601DateFormatter().date(from: "2019-04-28T15:30:00Z"))
        #expect(table.episodes.last?.isSpecial == true)
        // A day-only date when there's no exact time.
        #expect(table.episodes.last?.airDate != nil)
    }

    @Test func streamsAskForKitsuFirst() {
        let anime = AnimeInfo(anilistID: 104578, kitsuID: 41982, imdbID: "tt2560140")
        #expect(AnimeStreams.lookup(anime, episode: 1, table: table) == StreamLookup(kind: .series, videoID: "kitsu:41982:1"))
        let film = AnimeInfo(anilistID: 21519, kitsuID: 11614, format: "MOVIE")
        #expect(AnimeStreams.lookup(film, episode: nil) == StreamLookup(kind: .movie, videoID: "kitsu:11614"))
    }

    @Test func withoutKitsuTheIMDbEpisodeComesFromTheTable() {
        let anime = AnimeInfo(anilistID: 104578, imdbID: "tt2560140")
        var noKitsu = table
        noKitsu.kitsuID = nil
        // Episode 1 of this entry is S03E13: the per-episode table, not "season 1".
        #expect(AnimeStreams.lookup(anime, episode: 1, table: noKitsu) == StreamLookup(kind: .series, videoID: "tt2560140:3:13"))
        // No table: the dataset's season and offset.
        var mapping = index.anilist(104578)!
        mapping.kitsuID = nil
        #expect(AnimeStreams.lookup(anime, episode: 2, mapping: mapping) == StreamLookup(kind: .series, videoID: "tt2560140:3:14"))
        // A Kitsu id anywhere wins.
        #expect(AnimeStreams.lookup(anime, episode: 1, table: table) == StreamLookup(kind: .series, videoID: "kitsu:41982:1"))
        // Nothing to go on: no lookup rather than the wrong season's releases.
        #expect(AnimeStreams.lookup(anime, episode: 2) == nil)
        #expect(AnimeStreams.lookup(AnimeInfo(anilistID: 1), episode: 1) == nil)
    }

    @Test func progressIsSavedUnderTheIMDbEpisodeWhenThereIsOne() {
        let anime = AnimeInfo(anilistID: 104578, kitsuID: 41982, imdbID: "tt2560140")
        #expect(AnimeStreams.progressID(anime, episode: 1, table: table) == "tt2560140:3:13")
        #expect(AnimeStreams.progressID(AnimeInfo(anilistID: 999), episode: 4) == "anilist:999:4")
        #expect(AnimeStreams.progressID(AnimeInfo(anilistID: 999, format: "MOVIE"), episode: nil) == "anilist:999")
    }
}
