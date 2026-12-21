package community.reel.core

import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** Release feeds: reading RSS, telling a show's title from a release name, and saying what's new once. */
class ReleaseFeedsTests {
    private fun rss(vararg titles: String) = """<?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:nyaa="https://nyaa.si/xmlns/nyaa"><channel><title>Feed</title>
        ${titles.joinToString("") { "<item><title>$it</title><link>https://nyaa.si/download/${it.hashCode()}.torrent</link><guid>g-${it.hashCode()}</guid><nyaa:infoHash>ABCDEF</nyaa:infoHash></item>" }}
        </channel></rss>"""

    private val server = MockWebServer()
    @Volatile private var body = rss()

    @Before fun setUp() {
        freshPlatform()
        HTTP.mock = null
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest) = MockResponse.Builder().body(body).build()
        }
        server.start()
    }

    @After fun tearDown() { server.close() }

    @Test fun readsRss() {
        val items = ReleaseFeeds.parse(rss("[SubsPlease] Sousou no Frieren - 29 (1080p) [8E3F8FA5].mkv"))
        assertEquals(1, items.size)
        assertEquals("abcdef", items[0].infoHash)
        assertTrue(items[0].guid.startsWith("g-"))
    }

    @Test fun showTitlesFromReleaseNames() {
        assertEquals("sousou no frieren", ReleaseFeeds.showKey("[SubsPlease] Sousou no Frieren - 29 (1080p) [8E3F8FA5].mkv"))
        assertEquals("one piece", ReleaseFeeds.showKey("[Erai-raws] One Piece - 1150 [1080p][Multiple Subtitle][ABCD1234]"))
        assertEquals("kusuriya no hitorigoto", ReleaseFeeds.showKey("[ASW] Kusuriya no Hitorigoto - 30 [1080p HEVC x265 10Bit][AAC]"))
        assertEquals("dandadan", ReleaseFeeds.showKey("Dandadan S02E05 1080p WEB H264-VARYG"))
    }

    @Test fun feedsAddedTogetherAreAllLearnedOnTheFirstRead() = runBlocking {
        val feeds = ReleaseFeeds()
        feeds.add(server.url("/a").toString())
        feeds.add(server.url("/b").toString())
        val frieren = MediaItem("anilist:154587", MediaKind.SERIES, "Frieren: Beyond Journey's End",
            anime = AnimeInfo(anilistID = 154587, titleRomaji = "Sousou no Frieren"))
        body = rss("[SubsPlease] Sousou no Frieren - 28 (1080p) [AAAA1111].mkv")
        assertTrue(feeds.check(listOf(frieren)).isEmpty())
        // Both feeds were read once already, so a new episode on them is news.
        body = rss("[SubsPlease] Sousou no Frieren - 28 (1080p) [AAAA1111].mkv", "[SubsPlease] Sousou no Frieren - 29 (1080p) [BBBB2222].mkv")
        assertEquals(listOf(29), feeds.check(listOf(frieren)).map { it.episode })
    }

    @Test fun saysWhatsNewOnceAndNeverFloods() = runBlocking {
        val feeds = ReleaseFeeds()
        feeds.add(server.url("/rss").toString())
        val frieren = MediaItem("anilist:154587", MediaKind.SERIES, "Frieren: Beyond Journey's End",
            anime = AnimeInfo(anilistID = 154587, titleRomaji = "Sousou no Frieren"))
        // The first read only learns what's there.
        body = rss("[SubsPlease] Sousou no Frieren - 28 (1080p) [AAAA1111].mkv")
        assertTrue(feeds.check(listOf(frieren)).isEmpty())
        // A new episode, a batch, and something you don't follow.
        body = rss("[SubsPlease] Sousou no Frieren - 28 (1080p) [AAAA1111].mkv", "[SubsPlease] Sousou no Frieren - 29 (1080p) [BBBB2222].mkv",
            "[Judas] Sousou no Frieren (Season 1) [Batch]", "[SubsPlease] Other Show - 03 (1080p) [CCCC3333].mkv")
        val found = feeds.check(listOf(frieren))
        assertEquals(1, found.size)
        assertEquals(29, found[0].episode)
        assertEquals("SubsPlease", found[0].group)
        // Not again.
        assertTrue(feeds.check(listOf(frieren)).isEmpty())
    }

    @Test fun aBrokenFeedIsReported() = runBlocking {
        val feeds = ReleaseFeeds()
        feeds.add(server.url("/rss").toString())
        body = "not xml"
        assertTrue(feeds.check(emptyList()).isEmpty())
        assertTrue(feeds.lastError != null)
    }
}
