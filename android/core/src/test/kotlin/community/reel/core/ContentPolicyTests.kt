package community.reel.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** Hentai is never shown; NSFW anime only when a profile allows it; titles not yet known are shown. */
class ContentPolicyTests {
    @Before fun setUp() { freshPlatform() }

    private val none = ContentBlocklist()

    private fun anime(id: Int, labels: ContentLabels?, genres: List<String> = emptyList()) =
        MediaItem("anilist:$id", MediaKind.SERIES, "Title $id", genres = genres,
            anime = AnimeInfo(anilistID = id, malID = id + 100_000, labels = labels))

    private fun tier(item: MediaItem, list: ContentBlocklist = none) = ContentPolicy.tier(item, list)

    // Each row: what the catalogues say, and where that leaves the title.
    @Test fun verdicts() {
        val rows = listOf(
            ContentLabels(anilistGenres = listOf("Hentai")) to ContentTier.HENTAI,
            ContentLabels(anilistGenres = listOf("hentai")) to ContentTier.HENTAI,
            ContentLabels(malGenres = listOf("Hentai")) to ContentTier.HENTAI,
            ContentLabels(malRating = "rx") to ContentTier.HENTAI,
            ContentLabels(malRating = "Rx - Hentai") to ContentTier.HENTAI,
            // Adult, R18 and NSFW flags are broader than hentai: behind the toggle, never always-blocked.
            ContentLabels(anilistAdult = true, anilistGenres = listOf("Action", "Ecchi")) to ContentTier.NSFW,
            ContentLabels(anilistAdult = true, anilistGenres = listOf("Drama", "Psychological")) to ContentTier.NSFW,
            ContentLabels(anilistGenres = listOf("Comedy", "Ecchi")) to ContentTier.NSFW,
            ContentLabels(anilistTags = listOf(RankedTag("Nudity", 50, "Cast-Traits"))) to ContentTier.NSFW,
            ContentLabels(anilistTags = listOf(RankedTag("Nudity", 49, "Cast-Traits"))) to ContentTier.SAFE,
            ContentLabels(anilistTags = listOf(RankedTag("Large Breasts", 60, "Sexual Content", isAdult = true))) to ContentTier.NSFW,
            ContentLabels(anilistTags = listOf(RankedTag("Large Breasts", 59, "Sexual Content", isAdult = true))) to ContentTier.SAFE,
            ContentLabels(anilistTags = listOf(RankedTag("Tentacles", 80, null, isAdult = true))) to ContentTier.NSFW,
            ContentLabels(malGenres = listOf("Erotica")) to ContentTier.NSFW,
            ContentLabels(malRating = "r+") to ContentTier.NSFW,
            ContentLabels(malRating = "R+ - Mild Nudity") to ContentTier.NSFW,
            ContentLabels(malRating = "R - 17+ (violence & profanity)") to ContentTier.SAFE,
            ContentLabels(kitsuNSFW = true) to ContentTier.NSFW,
            ContentLabels(anilistGenres = listOf("Adventure", "Drama", "Fantasy"), anilistAdult = false) to ContentTier.SAFE,
            ContentLabels() to ContentTier.SAFE,
        )
        rows.forEachIndexed { index, (labels, expected) ->
            assertEquals("row $index: $labels", expected, tier(anime(index + 1, labels)))
        }
    }

    // Titles AniList marks adult without the Hentai genre (checked 2026-11-29): risqué, not hentai.
    @Test fun riskyButNotHentaiStaysBehindTheToggle() {
        val titles = listOf(
            "Redo of Healer" to listOf("Action", "Adventure", "Ecchi", "Fantasy"),
            "Interspecies Reviewers" to listOf("Comedy", "Ecchi", "Fantasy"),
            "Belladonna of Sadness" to listOf("Drama", "Psychological"),
        )
        for ((index, row) in titles.withIndex()) {
            val item = anime(900 + index, ContentLabels(anilistAdult = true, anilistGenres = row.second))
            assertEquals(row.first, ContentTier.NSFW, tier(item))
            assertFalse(row.first, ContentPolicy.isShown(item, ContentFilter(blockNSFW = true), none))
            assertTrue(row.first, ContentPolicy.isShown(item, ContentFilter(blockNSFW = false), none))
        }
    }

    @Test fun hentaiIsNeverShownWhateverTheSettings() {
        val item = anime(1, ContentLabels(anilistGenres = listOf("Hentai")))
        for (kids in listOf(false, true)) for (block in listOf(false, true)) {
            assertFalse("kids=$kids block=$block", ContentPolicy.isShown(item, ContentFilter(kidsOnly = kids, blockNSFW = block), none))
        }
    }

    @Test fun unknownTitlesAreShown() {
        val unknown = anime(2, labels = null)
        assertEquals(ContentTier.UNKNOWN, tier(unknown))
        assertTrue(ContentPolicy.isShown(unknown, ContentFilter(blockNSFW = true), none))
        // A plain Cinemeta title, never matched to an anime catalogue.
        val film = MediaItem("tt0111161", MediaKind.MOVIE, "Film", genres = listOf("Drama"))
        assertEquals(ContentTier.UNKNOWN, tier(film))
        assertTrue(ContentPolicy.isShown(film, ContentFilter(), none))
    }

    @Test fun blocklistHitsAreKnownEvenWithoutLabels() {
        val list = ContentBlocklist(hentai = setOf("mal:100003", "tt9999999"), nsfw = setOf("kitsu:77"))
        assertEquals(ContentTier.HENTAI, tier(anime(3, labels = null), list))
        // Matched by the title's own id, as a Cinemeta title would be.
        assertEquals(ContentTier.HENTAI, tier(MediaItem("tt9999999", MediaKind.MOVIE, "X"), list))
        val kitsu = MediaItem("tt1", MediaKind.SERIES, "Y", anime = AnimeInfo(kitsuID = 77))
        assertEquals(ContentTier.NSFW, tier(kitsu, list))
        // A miss proves nothing: still unknown.
        assertEquals(ContentTier.UNKNOWN, tier(anime(4, labels = null), list))
    }

    @Test fun adultAnimationFromCinemetaIsNSFWNotHentai() {
        val item = MediaItem("tt5", MediaKind.MOVIE, "Z", genres = listOf("Animation", "Adult"))
        assertEquals(ContentTier.NSFW, tier(item))
        assertEquals(ContentTier.UNKNOWN, tier(item.copy(genres = listOf("Animation", "Comedy"))))
    }

    @Test fun kidsAlwaysBlockNSFW() {
        val nsfw = anime(6, ContentLabels(anilistGenres = listOf("Ecchi")))
        assertFalse(ContentPolicy.isShown(nsfw, ContentFilter(kidsOnly = true, blockNSFW = false), none))
        assertFalse(Profile("k", "Kid", "star", isKids = true, blockNSFW = false).contentFilter.let { ContentPolicy.isShown(nsfw, it, none) })
    }

    @Test fun libraryListsFollowTheProfile() {
        val library = Library(java.io.File(Platform.folder, "library.json"))
        val items = listOf(
            anime(10, ContentLabels(anilistGenres = listOf("Hentai"))),
            anime(11, ContentLabels(anilistGenres = listOf("Ecchi"))),
            anime(12, labels = null),
            anime(13, ContentLabels(anilistGenres = listOf("Drama"))),
        )
        ContentBlocklist.current = none
        library.contentFilter = ContentFilter(blockNSFW = true)
        assertEquals(listOf("anilist:12", "anilist:13"), library.shown(items, hidingWatched = false).map { it.id })
        library.contentFilter = ContentFilter(blockNSFW = false)
        assertEquals(listOf("anilist:11", "anilist:12", "anilist:13"), library.shown(items, hidingWatched = false).map { it.id })
    }

    @Test fun profilesBlockNSFWByDefaultAndOldFilesAgree() {
        assertTrue(Profile("a", "A", "star").blockNSFW)
        // Saved before the setting existed.
        val old = ReelJson.decodeFromString<List<Profile>>("""[{"id":"a","name":"A","symbol":"star","isKids":false}]""")
        assertTrue(old.single().blockNSFW)
    }

    @Test fun titlesSavedBeforeAnimeInfoStillLoad() {
        val item = ReelJson.decodeFromString<MediaItem>("""{"id":"tt1","kind":"movie","name":"Old"}""")
        assertNull(item.anime)
        val withAnime = ReelJson.decodeFromString<MediaItem>(
            """{"id":"anilist:5","kind":"series","anime":{"anilistID":5,"labels":{"anilistGenres":["Ecchi"],"future":"field"}}}""")
        assertNotNull(withAnime.anime?.labels)
        assertEquals(ContentTier.NSFW, ContentPolicy.tier(withAnime, none))
    }

    @Test fun adultTrackersAndStrayReleasesAreDropped() {
        assertTrue(ContentPolicy.isAdultTracker("https://sukebei.nyaa.si/?page=rss"))
        assertFalse(ContentPolicy.isAdultTracker("https://nyaa.si/?page=rss"))
        val stray = StreamSource("1", "Torrentio", quality = "1080p", release = "[Group] Something [Hentai] [1080p]")
        val normal = StreamSource("2", "Torrentio", quality = "1080p", release = "[SubsPlease] Frieren - 05 (1080p)")
        val sukebei = normal.copy(id = "3", provider = "Sukebei")
        assertTrue(ContentPolicy.isAdultRelease(stray))
        assertFalse(ContentPolicy.isAdultRelease(normal))
        assertTrue(ContentPolicy.isAdultRelease(sukebei))
    }

    @Test fun badBlocklistDownloadsAreIgnored() {
        assertNull(ContentBlocklist.decode("not json"))
        assertNull(ContentBlocklist.decode("""{"version":1,"hentai":[]}"""))
        assertNotNull(ContentBlocklist.decode("""{"version":1,"hentai":["anilist:1"],"nsfw":[]}"""))
    }
}

/** The lists the app ships (built by app/tools/make_content_blocklist.py). */
class BundledBlocklistTests {
    private val list = ContentBlocklist.bundled()!!

    @Test fun shipsWithTheApp() {
        assertTrue(list.hentai.size > 1000)
        assertTrue(list.nsfw.size > 1000)
        assertTrue(list.hentai.intersect(list.nsfw).isEmpty())
    }

    @Test fun riskyTitlesAreNSFWNotHentai() {
        for (id in listOf(113425, 110270, 3220)) {   // Redo of Healer, Interspecies Reviewers, Belladonna of Sadness
            assertFalse("anilist:$id" in list.hentai)
            assertTrue("anilist:$id" in list.nsfw)
        }
    }

    @Test fun mainstreamTitlesAreInNeither() {
        for (key in listOf("anilist:154587", "anilist:21", "anilist:16498", "anilist:113415", "tt0388629", "tt2560140")) {
            assertFalse(key, key in list.hentai)
            assertFalse(key, key in list.nsfw)
        }
    }
}
