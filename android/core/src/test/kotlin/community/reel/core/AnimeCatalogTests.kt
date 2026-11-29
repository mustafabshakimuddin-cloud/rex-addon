package community.reel.core

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.time.Instant

/** Anime title pages, episodes, stream ids, Trakt's IMDb form and labels learned in the background. */
class AnimeCatalogTests {
    @Before fun setUp() {
        freshPlatform()
        AnimeMappingStore.current = null
        ContentBlocklist.current = ContentBlocklist()
    }

    private val aniZip = """{"mappings":{"anilist_id":104578,"mal_id":38524,"kitsu_id":41982,"imdb_id":"tt2560140"},
      "episodes":{
        "1":{"seasonNumber":3,"episodeNumber":13,"title":{"en":"The Town Where Everything Began","x-jat":"Hajimari no Machi"},"airDateUtc":"2019-04-28T15:30:00Z","image":"https://img/1.jpg","overview":"Shiganshina."},
        "2":{"seasonNumber":3,"episodeNumber":14,"title":{"en":"Thunder Spears"},"airDateUtc":"2019-05-05T15:30:00Z"}}}"""

    private val table get() = AnimeEpisodeTable.parse(parseJson(aniZip))!!

    @Test fun finishedShowEpisodesCarryProgressAndStreamIds() {
        val anime = AnimeInfo(anilistID = 104578, kitsuID = 41982, imdbID = "tt2560140", status = "FINISHED", episodes = 10)
        val episodes = AnimeCatalog.episodes(anime, table, null, listOf("en"))
        assertEquals(10, episodes.size)
        val first = episodes[0]
        assertEquals("tt2560140:3:13", first.id)          // shared with the Cinemeta page
        assertEquals("kitsu:41982:1", first.streamID)     // what Torrentio is asked
        assertEquals(1, first.season)
        assertEquals(1, first.number)
        assertEquals("The Town Where Everything Began", first.title)
        assertEquals("https://img/1.jpg", first.thumbnail)
        assertEquals(Instant.parse("2019-04-28T15:30:00Z"), first.released)
        // Past ani.zip's list: still numbered, titled generically.
        assertEquals("Episode 10", episodes[9].title)
        assertEquals("kitsu:41982:10", episodes[9].streamID)
    }

    @Test fun titlesFollowTheLanguageOrder() {
        val anime = AnimeInfo(anilistID = 104578, kitsuID = 41982, status = "FINISHED", episodes = 1)
        assertEquals("Hajimari no Machi", AnimeCatalog.episodes(anime, table, null, listOf("x-jat", "en"))[0].title)
    }

    @Test fun anAiringShowListsUpToItsNextEpisode() {
        val next = Instant.parse("2026-12-05T15:00:00Z")
        val anime = AnimeInfo(anilistID = 7, kitsuID = 70, status = "RELEASING", episodes = 24, nextEpisode = 10, nextEpisodeAt = next)
        val episodes = AnimeCatalog.episodes(anime, null, null)
        assertEquals(10, episodes.size)
        assertEquals(next, episodes.last().released)
        Clock.override = Instant.parse("2026-11-29T00:00:00Z")
        try { assertTrue(!episodes.last().hasAired) } finally { Clock.override = null }
        assertEquals("anilist:7:3", episodes[2].id)
    }

    @Test fun withoutATableTheMappingOffsetIsUsed() {
        val mapping = AnimeMappingEntry(anilistID = 104578, imdbIDs = listOf("tt2560140"), tvdbSeason = 3, tvdbEpisodeOffset = 12)
        val anime = AnimeInfo(anilistID = 104578, imdbID = "tt2560140", status = "FINISHED", episodes = 2)
        val episodes = AnimeCatalog.episodes(anime, null, mapping)
        assertEquals(listOf("tt2560140:3:13", "tt2560140:3:14"), episodes.map { it.id })
        assertEquals("tt2560140:3:14", episodes[1].streamID)
    }

    @Test fun completeTakesIdsFromAniZipAndTheMapping() {
        val anime = AnimeCatalog.complete(AnimeInfo(anilistID = 104578), table, null)
        assertEquals(41982, anime.kitsuID)
        assertEquals("tt2560140", anime.imdbID)
        assertEquals(38524, anime.malID)
    }

    @Test fun sourcesAreAskedByStreamId() {
        val item = MediaItem("anilist:104578", MediaKind.SERIES, "AoT", anime = AnimeInfo(anilistID = 104578, kitsuID = 41982))
        val episode = Episode("tt2560140:3:13", 1, 1, "E1", streamID = "kitsu:41982:1")
        assertEquals(StreamLookup(MediaKind.SERIES, "kitsu:41982:1"), PlaybackTarget(item, episode).sourceLookup)
        val film = MediaItem("anilist:21519", MediaKind.MOVIE, "Your Name", anime = AnimeInfo(anilistID = 21519, kitsuID = 11614, format = "MOVIE"))
        assertEquals(StreamLookup(MediaKind.MOVIE, "kitsu:11614"), PlaybackTarget(film).sourceLookup)
        // Everything else as before.
        val plain = MediaItem("tt0903747", MediaKind.SERIES, "Show")
        assertEquals(StreamLookup(MediaKind.SERIES, "tt0903747:1:2"), PlaybackTarget(plain, Episode("tt0903747:1:2", 1, 2, "E2")).sourceLookup)
    }

    @Test fun traktGetsTheIMDbForm() {
        val item = MediaItem("anilist:104578", MediaKind.SERIES, "AoT", anime = AnimeInfo(anilistID = 104578, imdbID = "tt2560140"))
        val form = PlaybackTarget(item, Episode("tt2560140:3:13", 1, 1, "E1")).imdbForm()!!
        assertEquals("tt2560140", form.item.id)
        assertEquals(3, form.episode!!.season)
        assertEquals(13, form.episode!!.number)
        // No IMDb episode behind it: nothing is sent.
        assertNull(PlaybackTarget(item, Episode("anilist:104578:1", 1, 1, "E1")).imdbForm())
        assertNull(PlaybackTarget(MediaItem("anilist:5", MediaKind.SERIES, "X", anime = AnimeInfo(anilistID = 5)), Episode("anilist:5:1", 1, 1, "E")).imdbForm())
        val film = MediaItem("anilist:21519", MediaKind.MOVIE, "Your Name", anime = AnimeInfo(anilistID = 21519, imdbID = "tt5311514", format = "MOVIE"))
        assertEquals("tt5311514", PlaybackTarget(film).imdbForm()!!.item.id)
        val plain = PlaybackTarget(MediaItem("tt0111161", MediaKind.MOVIE, "Film"))
        assertEquals(plain, plain.imdbForm())
        assertEquals("tt2560140", item.imdbItem()!!.id)
        assertNull(MediaItem("anilist:5", MediaKind.SERIES, "X").imdbItem())
    }

    @Test fun relationsAreFilteredLikeAnyList() {
        val json = parseJson("""{"id":1,"format":"TV","isAdult":false,"genres":["Action"],"title":{"romaji":"Main"},"duration":24,
            "startDate":{"year":2020,"month":4,"day":2},"trailer":{"id":"abc","site":"youtube"},"studios":{"nodes":[{"name":"MAPPA"}]},
            "relations":{"edges":[
              {"relationType":"SEQUEL","node":{"type":"ANIME","id":2,"format":"TV","isAdult":false,"genres":["Action"],"title":{"romaji":"Second"}}},
              {"relationType":"SIDE_STORY","node":{"type":"ANIME","id":3,"format":"OVA","isAdult":false,"genres":["Ecchi"],"title":{"romaji":"Beach OVA"}}},
              {"relationType":"SPIN_OFF","node":{"type":"ANIME","id":4,"format":"OVA","isAdult":true,"genres":["Hentai"],"title":{"romaji":"Never"}}},
              {"relationType":"ADAPTATION","node":{"type":"MANGA","id":5,"title":{"romaji":"The Manga"}}}]}}""")!!.obj()!!
        val blocked = AniList.detail(json, ContentFilter(blockNSFW = true))!!
        assertEquals(listOf("Second"), blocked.relations.map { it.item.name })
        assertEquals("Sequel", blocked.relations[0].title)
        val allowed = AniList.detail(json, ContentFilter(blockNSFW = false))!!
        assertEquals(listOf("Second", "Beach OVA"), allowed.relations.map { it.item.name })
        assertEquals(listOf("MAPPA"), allowed.studios)
        assertEquals("abc", allowed.trailerYouTubeID)
        assertEquals(24, allowed.durationMinutes)
        assertEquals(Instant.parse("2020-04-02T00:00:00Z"), allowed.startDate)
    }

    @Test fun theMainEntryDecidesForASharedIMDbId() {
        val entries = listOf(
            AnimeMappingEntry(anilistID = 30, imdbIDs = listOf("tt1"), tvdbSeason = 0, type = "OVA"),
            AnimeMappingEntry(anilistID = 20, imdbIDs = listOf("tt1"), tvdbSeason = 2, type = "TV"),
            AnimeMappingEntry(anilistID = 10, imdbIDs = listOf("tt1"), tvdbSeason = 1, type = "TV"),
        )
        assertEquals(10, AnimeLabelLookup.mainEntry(entries)?.anilistID)
    }

    @Test fun learnedLabelsRemoveTitlesInPlace() = runBlocking {
        val index = AnimeMappingIndex(listOf(
            AnimeMappingEntry(anilistID = 10, kitsuID = 100, imdbIDs = listOf("tt1"), tvdbSeason = 1, type = "TV"),
            AnimeMappingEntry(anilistID = 20, imdbIDs = listOf("tt2"), tvdbSeason = 1, type = "TV"),
        ))
        AnimeMappingStore.current = index
        val fetched = mutableListOf<List<Int>>()
        val lookup = AnimeLabelLookup(CoroutineScope(Dispatchers.Unconfined), fetch = { ids ->
            fetched += ids
            ids.map { id ->
                val genres = if (id == 10) listOf("Ecchi") else listOf("Drama")
                MediaItem("anilist:$id", MediaKind.SERIES, "A$id", anime = AnimeInfo(anilistID = id, labels = ContentLabels(anilistGenres = genres)))
            }
        }) {}
        val learned = lookup.lookup(listOf("tt1", "tt2", "tt3"), index)
        assertEquals(listOf(listOf(10, 20)), fetched)
        assertEquals(setOf("tt1", "tt2"), learned.keys)
        assertEquals("tt1", learned["tt1"]!!.imdbID)
        assertEquals(100, learned["tt1"]!!.kitsuID)

        val library = Library(File(Platform.folder, "library.json"))
        var asked: List<String>? = null
        library.onUnknownAnime = { asked = it }
        val row = listOf(MediaItem("tt1", MediaKind.SERIES, "Risqué"), MediaItem("tt2", MediaKind.SERIES, "Fine"), MediaItem("tt9", MediaKind.MOVIE, "Film"))
        // Unknown: everything shown, and the library asks about the titles.
        assertEquals(listOf("tt1", "tt2", "tt9"), library.shown(row, hidingWatched = false).map { it.id })
        assertEquals(listOf("tt1", "tt2", "tt9"), asked)
        // Known: the NSFW one leaves the list; the rest stay.
        library.learnAnime(learned)
        assertEquals(listOf("tt2", "tt9"), library.shown(row, hidingWatched = false).map { it.id })
        library.contentFilter = ContentFilter(blockNSFW = false)
        assertEquals(listOf("tt1", "tt2", "tt9"), library.shown(row, hidingWatched = false).map { it.id })
    }

    @Test fun mappingStoreKeepsItsCopyWhenADownloadFails() = runBlocking {
        val good = """[{"anilist_id":1,"imdb_id":["tt1"]}]"""
        AnimeMappingStore.prepare { good }
        assertTrue(AnimeMappingStore.current!!.isAnime("tt1"))
        // A fresh copy on disk isn't downloaded again.
        var downloads = 0
        AnimeMappingStore.current = null
        AnimeMappingStore.prepare { downloads += 1; good }
        assertEquals(0, downloads)
        assertNotNull(AnimeMappingStore.current)
        // A stale copy with a failing download stays in use.
        File(Platform.folder, "anime-list.json").setLastModified(System.currentTimeMillis() - 8L * 86_400_000)
        AnimeMappingStore.prepare { throw java.io.IOException("offline") }
        assertTrue(AnimeMappingStore.current!!.isAnime("tt1"))
        // A broken download doesn't replace it either.
        AnimeMappingStore.prepare { "not json" }
        assertTrue(AnimeMappingStore.current!!.isAnime("tt1"))
    }
}

class AnimeHomeRowTests {
    @Before fun setUp() { freshPlatform() }

    @Test fun animeRowsStartHiddenForNewInstalls() {
        val settings = AppSettings()
        assertTrue(HomeSection.TRENDING_ANIME in settings.homeHidden)
        assertTrue(HomeSection.SEASON_ANIME in settings.homeHidden)
        assertTrue(HomeSection.TRENDING_ANIME !in settings.visibleHomeSections)
    }

    @Test fun animeRowsStartHiddenForExistingInstallsAndStayAsChosen() {
        // An install from before the anime rows, with its own hidden section.
        Platform.defaults.putStrings("home.hidden", listOf("comedy"))
        val first = AppSettings()
        assertEquals(setOf(HomeSection.COMEDY, HomeSection.TRENDING_ANIME, HomeSection.SEASON_ANIME), first.homeHidden)
        // Turned on: stays on at the next launch.
        first.homeHidden = first.homeHidden - HomeSection.TRENDING_ANIME
        val second = AppSettings()
        assertTrue(HomeSection.TRENDING_ANIME !in second.homeHidden)
        assertTrue(HomeSection.SEASON_ANIME in second.homeHidden)
        // Resetting the layout hides them again.
        second.resetHomeLayout()
        assertEquals(setOf(HomeSection.TRENDING_ANIME, HomeSection.SEASON_ANIME), second.homeHidden)
    }
}
