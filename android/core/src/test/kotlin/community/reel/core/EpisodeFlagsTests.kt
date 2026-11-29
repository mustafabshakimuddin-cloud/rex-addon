package community.reel.core

import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import java.time.Instant
import java.util.concurrent.CopyOnWriteArrayList

/** Filler and recap flags from Jikan, and Up Next passing over them. */
class EpisodeFlagsTests {
    // Jikan's episode list shape, trimmed: Naruto (MAL 20) episodes 25–27 on two pages.
    private fun page(numbers: List<Triple<Int, Boolean, Boolean>>, more: Boolean) = """{"pagination":{"last_visible_page":2,"has_next_page":$more},
        "data":[${numbers.joinToString(",") { (n, filler, recap) -> """{"mal_id":$n,"title":"E$n","filler":$filler,"recap":$recap}""" }}]}"""

    private val server = MockWebServer()
    private val asked = CopyOnWriteArrayList<String>()
    private val original = EpisodeFlags.base

    @Before fun setUp() {
        freshPlatform()
        HTTP.mock = null
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                asked += request.target
                val body = when {
                    !request.target.contains("/anime/20/") -> return MockResponse.Builder().code(404).build()
                    request.target.endsWith("page=1") -> page(listOf(Triple(25, false, false), Triple(26, true, false)), more = true)
                    request.target.endsWith("page=2") -> page(listOf(Triple(27, false, true)), more = false)
                    else -> return MockResponse.Builder().code(404).build()
                }
                return MockResponse.Builder().body(body).build()
            }
        }
        server.start()
        EpisodeFlags.base = server.url("/v4").toString().trimEnd('/')
    }

    @After fun tearDown() {
        EpisodeFlags.base = original
        server.close()
    }

    @Test fun readsEveryPageAndRemembers() = runBlocking {
        val flags = EpisodeFlags.forAnime(20, Instant.parse("2026-11-29T00:00:00Z"))
        assertEquals(mapOf(26 to EpisodeFlag.FILLER, 27 to EpisodeFlag.RECAP), flags)
        assertEquals(2, asked.size)
        // Within a week, from the saved copy.
        assertEquals(flags, EpisodeFlags.forAnime(20, Instant.parse("2026-12-03T00:00:00Z")))
        assertEquals(2, asked.size)
    }

    @Test fun anUnknownTitleHasNone() = runBlocking {
        assertEquals(emptyMap<Int, EpisodeFlag>(), EpisodeFlags.forAnime(999))
    }

    @Test fun upNextPassesOverFillerWhenAsked() {
        val episodes = (25..28).map { Episode("anilist:20:$it", 1, it, "E$it") }
        val flags = mapOf("anilist:20:26" to EpisodeFlag.FILLER, "anilist:20:27" to EpisodeFlag.RECAP)
        assertEquals(26, EpisodeFlags.next(episodes, 0, flags, skip = false)?.number)
        assertEquals(28, EpisodeFlags.next(episodes, 0, flags, skip = true)?.number)
        assertNull(EpisodeFlags.next(episodes.take(3), 0, flags, skip = true))
    }

    @Test fun flagsReachAniListEpisodes() = runBlocking {
        val item = MediaItem("anilist:20", MediaKind.SERIES, "Naruto", anime = AnimeInfo(anilistID = 20, malID = 20))
        val episodes = (25..27).map { Episode("anilist:20:$it", 1, it, "E$it") }
        assertEquals(mapOf("anilist:20:26" to EpisodeFlag.FILLER, "anilist:20:27" to EpisodeFlag.RECAP), EpisodeFlags.forEpisodes(item, episodes))
    }
}
