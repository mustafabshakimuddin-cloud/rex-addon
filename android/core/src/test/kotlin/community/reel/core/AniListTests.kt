package community.reel.core

import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.time.Instant
import java.util.concurrent.CopyOnWriteArrayList

/** AniList: what is asked for, what comes back, and keeping inside its rate limit. */
class AniListTests {
    // A real answer (2026-11-29), trimmed: Redo of Healer (adult, not hentai) and Frieren.
    private val mediaAnswer = """{"data":{"Page":{"pageInfo":{"hasNextPage":false},"media":[
      {"id":113425,"idMal":40750,"format":"TV","status":"FINISHED","season":"WINTER","seasonYear":2021,"episodes":12,"isAdult":true,
       "genres":["Action","Adventure","Ecchi","Fantasy"],"title":{"romaji":"Kaifuku Jutsushi no Yarinaoshi","english":"Redo of Healer","native":"回復術士のやり直し"},
       "coverImage":{"extraLarge":"https://s4.anilist.co/file/anilistcdn/media/anime/cover/large/bx113425-tYGRUa5pgZje.jpg","color":"#1a78d6"},
       "bannerImage":"https://s4.anilist.co/file/anilistcdn/media/anime/banner/113425-hcwuSZsuYMtt.jpg","description":"In a dark world of monsters,<br>adventurers &amp; mages","averageScore":57,
       "startDate":{"year":2021},"nextAiringEpisode":null,"tags":[{"name":"Revenge","rank":94,"category":"Theme-Drama","isAdult":false},{"name":"Threesome","rank":92,"category":"Sexual Content","isAdult":true}]},
      {"id":154587,"idMal":52991,"format":"TV","status":"FINISHED","season":"FALL","seasonYear":2023,"episodes":28,"isAdult":false,
       "genres":["Adventure","Drama","Fantasy"],"title":{"romaji":"Sousou no Frieren","english":"Frieren: Beyond Journey’s End","native":"葬送のフリーレン"},
       "coverImage":{"extraLarge":"https://s4.anilist.co/file/anilistcdn/media/anime/cover/large/bx154587-qQTzQnEJJ3oB.jpg","color":"#bbf1a1"},
       "bannerImage":null,"description":"The adventure is over <i>but</i> life goes on","averageScore":90,"startDate":{"year":2023},
       "nextAiringEpisode":{"episode":29,"airingAt":1800000000},"tags":[{"name":"Travel","rank":96,"category":"Theme-Other","isAdult":false}]}
    ]}}}"""

    private val server = MockWebServer()
    private val bodies = CopyOnWriteArrayList<String>()
    private var responses = ArrayDeque<MockResponse>()

    @Before fun setUp() {
        freshPlatform()
        HTTP.mock = null
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                bodies += request.body?.utf8() ?: ""
                return synchronized(responses) { responses.removeFirstOrNull() } ?: MockResponse.Builder().body(mediaAnswer).build()
            }
        }
        server.start()
        AniList.endpoint = server.url("/").toString()
    }

    @After fun tearDown() { server.close() }

    @Test fun titlesComeBackWithLabelsAndIds() {
        val frieren = AniList.item(parseJson(mediaAnswer)["data", "Page", "media"].objects()[1])!!
        assertEquals("anilist:154587", frieren.id)
        assertEquals(MediaKind.SERIES, frieren.kind)
        assertEquals("Frieren: Beyond Journey’s End", frieren.name)
        assertEquals("9.0", frieren.rating)
        assertEquals("2023", frieren.year)
        assertEquals("The adventure is over but life goes on", frieren.overview)
        val anime = frieren.anime!!
        assertEquals(52991, anime.malID)
        assertEquals("Sousou no Frieren", anime.titleRomaji)
        assertEquals(29, anime.nextEpisode)
        assertEquals(Instant.ofEpochSecond(1800000000), anime.nextEpisodeAt)
        assertEquals(false, anime.labels?.anilistAdult)
        assertEquals(ContentTier.SAFE, ContentPolicy.tier(frieren, ContentBlocklist()))
        val redo = AniList.item(parseJson(mediaAnswer)["data", "Page", "media"].objects()[0])!!
        assertEquals("In a dark world of monsters,\nadventurers & mages", redo.overview)
        assertEquals(ContentTier.NSFW, ContentPolicy.tier(redo, ContentBlocklist()))
    }

    @Test fun hentaiIsAlwaysLeftOutAndNSFWOnlyWhenBlocked() {
        val blocking = AniList.contentVariables(ContentFilter(blockNSFW = true))
        assertEquals(listOf("Hentai", "Ecchi"), (blocking["genreNotIn"] as JsonArray).map { (it as JsonPrimitive).content })
        assertEquals("false", blocking["isAdult"].toString())
        val allowing = AniList.contentVariables(ContentFilter(blockNSFW = false))
        assertEquals(listOf("Hentai"), (allowing["genreNotIn"] as JsonArray).map { (it as JsonPrimitive).content })
        assertNull(allowing["isAdult"])
        // Kids always block NSFW.
        assertEquals("false", AniList.contentVariables(ContentFilter(kidsOnly = true, blockNSFW = false))["isAdult"].toString())
    }

    @Test fun resultsAreFilteredAgainInTheApp() = runBlocking {
        // Even if AniList let an NSFW title through, a blocking profile doesn't see it.
        ContentBlocklist.current = ContentBlocklist()
        val blocked = AniList.trending(ContentFilter(blockNSFW = true))
        assertEquals(listOf("anilist:154587"), blocked.items.map { it.id })
        val allowed = AniList.trending(ContentFilter(blockNSFW = false))
        assertEquals(listOf("anilist:113425", "anilist:154587"), allowed.items.map { it.id })
        assertTrue(bodies.first().contains("\"genreNotIn\":[\"Hentai\",\"Ecchi\"]"))
        assertTrue(bodies.first().contains("TRENDING_DESC"))
    }

    @Test fun labelLookupsAreNotFiltered() = runBlocking {
        // The caller needs blocked titles' labels to hide them.
        val found = AniList.media(listOf(113425, 154587, 113425))
        assertEquals(2, found.size)
        assertEquals(1, bodies.size)
        assertTrue(bodies.first().contains("\"ids\":[113425,154587]"))
    }

    @Test fun aTooManyRequestsAnswerWaitsAndRetriesOnce() = runBlocking {
        val waits = mutableListOf<Long>()
        var clock = Instant.parse("2026-11-29T00:00:00Z")
        val limiter = AniList.RateLimiter(clock = { clock }, sleep = { waits += it; clock = clock.plusMillis(it) })
        limiter.record(429, 0, null, 7)
        limiter.awaitTurn()
        assertEquals(listOf(7000L), waits)
        // After the wait, requests go straight through.
        limiter.record(200, 28, null, null)
        limiter.awaitTurn()
        assertEquals(1, waits.size)
    }

    @Test fun runningOutWaitsForTheReset() = runBlocking {
        val waits = mutableListOf<Long>()
        val start = Instant.parse("2026-11-29T00:00:00Z")
        val limiter = AniList.RateLimiter(clock = { start }, sleep = { waits += it })
        limiter.record(200, 0, start.epochSecond + 20, null)
        limiter.awaitTurn()
        assertEquals(listOf(20_000L), waits)
        assertEquals(0, limiter.remaining)
    }

    @Test fun the429PathThroughTheClient() = runBlocking {
        responses.addLast(MockResponse.Builder().code(429).addHeader("Retry-After", "0").addHeader("X-RateLimit-Remaining", "0").build())
        val page = AniList.trending(ContentFilter(blockNSFW = false))
        assertEquals(2, page.items.size)
        assertEquals(2, bodies.size)
        assertFalse(page.hasNext)
    }

    @Test fun seasonsFollowTheCalendar() {
        assertEquals(AniList.Season.FALL to 2026, AniList.Season.of(Instant.parse("2026-11-29T00:00:00Z")))
        assertEquals(AniList.Season.WINTER to 2027, AniList.Season.of(Instant.parse("2027-01-02T00:00:00Z")))
    }
}
