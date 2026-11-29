package community.reel.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.time.Instant

/** Joining catalogue ids, and turning an anime episode into what Torrentio is asked for. */
class AnimeMappingTests {
    @Before fun setUp() { freshPlatform() }

    // Real rows from the dataset (2026-11-29): One Piece, Attack on Titan, and its Season 3 Part 2,
    // which TVDB counts as season 3 from episode 13. The last two rows are malformed on purpose.
    private val dataset = """[
      {"type":"TV","anidb_id":69,"anilist_id":21,"imdb_id":["tt0388629"],"kitsu_id":12,"mal_id":21,"themoviedb_id":{"tv":37854},"tvdb_id":81797},
      {"type":"TV","anidb_id":9541,"anilist_id":16498,"imdb_id":["tt2560140"],"kitsu_id":7442,"mal_id":16498,"tvdb_id":267440,"season":{"tvdb":1,"tmdb":1}},
      {"type":"TV","anidb_id":14444,"anilist_id":104578,"imdb_id":["tt2560140"],"kitsu_id":41982,"mal_id":38524,"tvdb_id":267440,"season":{"tvdb":3,"tmdb":3},"episode_offset":{"tvdb":12,"tmdb":12}},
      {"type":"MOVIE","anilist_id":21519,"imdb_id":"tt5311514","kitsu_id":11614,"mal_id":32281},
      {"type":"TV","anidb_id":1},
      "not an entry"
    ]"""

    // ani.zip for Attack on Titan Season 3 Part 2, trimmed (2026-11-29).
    private val aniZip = """{"mappings":{"anilist_id":104578,"mal_id":38524,"kitsu_id":41982,"imdb_id":"tt2560140"},
      "episodes":{
        "1":{"seasonNumber":3,"episodeNumber":13,"absoluteEpisodeNumber":50,"title":{"en":"The Town Where Everything Began","ja":"はじまりの街","x-jat":"Hajimari no Machi"},"airDateUtc":"2019-04-28T15:30:00Z","airdate":"2019-04-29","runtime":24,"overview":"The operation to retake Wall Maria commences in Shiganshina,","image":"https://artworks.thetvdb.com/banners/episodes/267440/6667873.jpg"},
        "2":{"seasonNumber":3,"episodeNumber":14,"absoluteEpisodeNumber":51,"title":{"en":"Thunder Spears","ja":"雷槍","x-jat":"Raisou"},"airDateUtc":"2019-05-05T15:30:00Z","airdate":"2019-05-06","runtime":24},
        "S1":{"seasonNumber":0,"episodeNumber":28,"title":{"en":"Chimi Chara Theater 5"},"airdate":"2019-07-24","runtime":2}}}"""

    private val index get() = AnimeMappingIndex.parse(dataset)!!
    private val table get() = AnimeEpisodeTable.parse(parseJson(aniZip))!!

    @Test fun datasetJoinsIdsAndSkipsBadRows() {
        val index = index
        assertEquals(4, index.size)
        assertEquals(41982, index.anilist(104578)?.kitsuID)
        assertEquals(104578, index.mal(38524)?.anilistID)
        assertEquals(104578, index.kitsu(41982)?.anilistID)
        // An older file wrote a single IMDb id instead of a list.
        assertEquals(listOf("tt5311514"), index.anilist(21519)?.imdbIDs)
        assertEquals(2, index.imdb("tt2560140").size)
    }

    @Test fun cinemetaTitlesAreAnimeWhenTheDatasetKnowsThem() {
        assertTrue(index.isAnime("tt0388629"))
        assertFalse(index.isAnime("tt0111161"))
        assertNull(AnimeMappingIndex.parse("{}"))
    }

    @Test fun cinemetaEpisodesFindTheirAniListEntry() {
        val index = index
        // S03E13 is the first episode of Season 3 Part 2 on AniList.
        val (entry, episode) = index.entryFor("tt2560140", 3, 13)!!
        assertEquals(104578, entry.anilistID)
        assertEquals(1, episode)
        // Season 1 has no offset.
        assertEquals(16498 to 5, index.entryFor("tt2560140", 1, 5)!!.let { it.first.anilistID to it.second })
        // A season the dataset doesn't cover here.
        assertNull(index.entryFor("tt2560140", 2, 1))
    }

    @Test fun completeFillsMissingIds() {
        val info = index.complete(AnimeInfo(anilistID = 104578))
        assertEquals(38524, info.malID)
        assertEquals(41982, info.kitsuID)
        assertEquals("tt2560140", info.imdbID)
    }

    @Test fun aniZipEpisodes() {
        val table = table
        assertEquals(41982, table.kitsuID)
        assertEquals(listOf(1, 2), table.regular.map { it.number })
        val first = table.episode(1)!!
        assertEquals(3, first.tvdbSeason)
        assertEquals(13, first.tvdbEpisode)
        assertEquals(50, first.absolute)
        assertEquals("Hajimari no Machi", first.title(listOf("x-jat", "en")))
        assertEquals("The Town Where Everything Began", first.title(listOf("de", "en")))
        assertEquals(Instant.parse("2019-04-28T15:30:00Z"), first.airDate)
        assertTrue(table.episodes.last().isSpecial)
        // A day-only date when there's no exact time.
        assertNotNull(table.episodes.last().airDate)
    }

    @Test fun streamsAskForKitsuFirst() {
        val anime = AnimeInfo(anilistID = 104578, kitsuID = 41982, imdbID = "tt2560140")
        assertEquals(StreamLookup(MediaKind.SERIES, "kitsu:41982:1"), AnimeStreams.lookup(anime, 1, table))
        val film = AnimeInfo(anilistID = 21519, kitsuID = 11614, format = "MOVIE")
        assertEquals(StreamLookup(MediaKind.MOVIE, "kitsu:11614"), AnimeStreams.lookup(film, null))
    }

    @Test fun withoutKitsuTheIMDbEpisodeComesFromTheTable() {
        val anime = AnimeInfo(anilistID = 104578, imdbID = "tt2560140")
        val noKitsu = table.copy(kitsuID = null)
        // Episode 1 of this entry is S03E13: the per-episode table, not "season 1".
        assertEquals(StreamLookup(MediaKind.SERIES, "tt2560140:3:13"), AnimeStreams.lookup(anime, 1, noKitsu))
        // No table: the dataset's season and offset.
        assertEquals(StreamLookup(MediaKind.SERIES, "tt2560140:3:14"), AnimeStreams.lookup(anime, 2, null, index.anilist(104578)!!.copy(kitsuID = null)))
        // A Kitsu id anywhere wins.
        assertEquals(StreamLookup(MediaKind.SERIES, "kitsu:41982:1"), AnimeStreams.lookup(anime, 1, table))
        // Nothing to go on: no lookup rather than the wrong season's releases.
        assertNull(AnimeStreams.lookup(anime, 2))
        assertNull(AnimeStreams.lookup(AnimeInfo(anilistID = 1), 1))
    }

    @Test fun progressIsSavedUnderTheIMDbEpisodeWhenThereIsOne() {
        val anime = AnimeInfo(anilistID = 104578, kitsuID = 41982, imdbID = "tt2560140")
        assertEquals("tt2560140:3:13", AnimeStreams.progressID(anime, 1, table))
        assertEquals("anilist:999:4", AnimeStreams.progressID(AnimeInfo(anilistID = 999), 4))
        assertEquals("anilist:999", AnimeStreams.progressID(AnimeInfo(anilistID = 999, format = "MOVIE"), null))
    }
}
