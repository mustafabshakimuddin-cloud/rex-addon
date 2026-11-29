package community.reel.core

import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.time.Instant
import java.util.concurrent.CopyOnWriteArrayList

/** Kitsu: sign-in, reading a library (JSON:API) and writing changes back. */
class KitsuTests {
    // The shape of a real answer (2026-11-29), trimmed to two rows.
    private val libraryAnswer = """{"data":[
      {"id":"18344699","type":"libraryEntries","attributes":{"status":"current","progress":5,"reconsuming":false,"ratingTwenty":17},
       "relationships":{"anime":{"data":{"type":"anime","id":"46474"}}}},
      {"id":"18344700","type":"libraryEntries","attributes":{"status":"current","progress":3,"reconsuming":true,"ratingTwenty":null},
       "relationships":{"anime":{"data":{"type":"anime","id":"1376"}}}}],
     "included":[
      {"id":"46474","type":"anime","attributes":{"canonicalTitle":"Sousou no Frieren","episodeCount":28,"status":"finished","subtype":"TV","nsfw":false,
       "posterImage":{"medium":"https://media.kitsu.app/anime/46474/poster_image/medium.jpg"}}},
      {"id":"1376","type":"anime","attributes":{"canonicalTitle":"Death Note","episodeCount":37,"status":"finished","subtype":"TV","nsfw":false}}],
     "links":{"first":"x"}}"""

    private val server = MockWebServer()
    private val requests = CopyOnWriteArrayList<Pair<String, String>>()
    private var responses = ArrayDeque<MockResponse>()
    private val original = Kitsu.base

    @Before fun setUp() {
        freshPlatform()
        HTTP.mock = null
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                requests += "${request.method} ${request.target}" to (request.body?.utf8() ?: "")
                return synchronized(responses) { responses.removeFirstOrNull() } ?: MockResponse.Builder().code(404).build()
            }
        }
        server.start()
        Kitsu.base = server.url("/api").toString().trimEnd('/')
    }

    @After fun tearDown() {
        Kitsu.base = original
        server.close()
    }

    private fun answer(body: String, code: Int = 200) = synchronized(responses) { responses.addLast(MockResponse.Builder().code(code).body(body).build()) }

    @Test fun readsALibraryInReelsWords() {
        val rows = Kitsu.rows(parseJson(libraryAnswer)!!)
        assertEquals(listOf(46474, 1376), rows.map { it.animeID })
        assertEquals("CURRENT", rows[0].status)
        assertEquals(85, rows[0].score)
        assertEquals(28, rows[0].episodes)
        // Rewatching is Kitsu's "reconsuming".
        assertEquals("REPEATING", rows[1].status)
        assertEquals(0, rows[1].score)
    }

    @Test fun statusesAndScoresBothWays() {
        for (status in listOf("CURRENT", "PLANNING", "COMPLETED", "PAUSED", "DROPPED")) {
            assertEquals(status, Kitsu.status(Kitsu.kitsuStatus(status)))
        }
        assertEquals("current", Kitsu.kitsuStatus("REPEATING"))
        assertEquals(16, Kitsu.ratingTwenty(80))
        assertEquals(2, Kitsu.ratingTwenty(5))
        assertNull(Kitsu.ratingTwenty(0))
        val attributes = Kitsu.attributes("REPEATING", 3, 0).toString()
        assertEquals("""{"status":"current","reconsuming":true,"progress":3,"ratingTwenty":null}""", attributes)
    }

    @Test fun matchesKitsuTitlesToAniList() = runBlocking {
        AnimeMappingStore.current = AnimeMappingIndex(listOf(AnimeMappingEntry(anilistID = 154587, kitsuID = 46474, type = "TV")))
        val rows = Kitsu.rows(parseJson(libraryAnswer)!!)
        var asked = emptyList<Int>()
        val entries = Kitsu.entries(rows) { ids ->
            asked = ids
            listOf(MediaItem("anilist:154587", MediaKind.SERIES, "Frieren", anime = AnimeInfo(anilistID = 154587)))
        }
        // Death Note has no AniList match in this mapping, so it is left out.
        assertEquals(listOf(154587), asked)
        assertEquals(listOf(46474), entries.map { it.mediaID })
        assertEquals("anilist:154587", entries[0].item.id)
        assertEquals(46474, entries[0].item.anime?.kitsuID)
        AnimeMappingStore.current = null
    }

    @Test fun signInAndRefresh() = runBlocking {
        val at = Instant.parse("2026-11-29T00:00:00Z")
        val token = Kitsu.token(parseJson("""{"access_token":"A","token_type":"bearer","expires_in":2592000,"refresh_token":"R","created_at":1}"""), at)!!
        assertEquals(TrackerToken("A", at.plusSeconds(2_592_000), "R"), token)
        answer("""{"access_token":"B","expires_in":2592000,"refresh_token":"R2"}""")
        assertEquals("B", Kitsu.signIn("me@example.com", "p&ss").accessToken)
        val (line, body) = requests.last()
        assertTrue(line.startsWith("POST /api/oauth/token"))
        assertTrue("username=me%40example.com" in body && "password=p%26ss" in body && "grant_type=password" in body)
        // No app key is sent: Kitsu needs none.
        assertTrue("client_id" !in body && "client_secret" !in body)
        answer("""{"error":"invalid_grant"}""", 400)
        try { Kitsu.signIn("me@example.com", "wrong"); fail("signed in") } catch (e: java.io.IOException) {
            assertEquals("Kitsu didn't accept that email and password.", e.message)
        }
        // A refused refresh signs out.
        answer("""{"error":"invalid_grant"}""", 400)
        try { Kitsu.refresh(token); fail("refreshed") } catch (_: TrackerSignedOut) {}
    }

    @Test fun aTokenKitsuDoesntKnowIsSignedOut() = runBlocking {
        answer("""{"data":[],"meta":{"count":0}}""")
        try { Kitsu.viewer("bad"); fail("found a viewer") } catch (_: TrackerSignedOut) {}
        answer("""{"data":[{"id":"7","type":"users","attributes":{"name":"Ren","avatar":{"small":"https://a/s.png"}}}]}""")
        assertEquals(TrackerViewer(7, "Ren", "https://a/s.png"), Kitsu.viewer("good"))
    }

    @Test fun savesUpdateKnownEntriesAndCreateNewOnes() = runBlocking {
        // Not in the library: looked up, then created.
        answer("""{"data":[]}""")
        answer("""{"data":{"id":"900","type":"libraryEntries"}}""", 201)
        KitsuAccount.save("T", 7, 46474, "PLANNING", null, null)
        val create = requests.last()
        assertTrue(create.first.startsWith("POST /api/edge/library-entries"))
        assertTrue(""""anime":{"data":{"type":"anime","id":"46474"}}""" in create.second)
        assertTrue(""""status":"planned"""" in create.second)
        // Now known: one PATCH.
        val before = requests.size
        answer("""{"data":{"id":"900","type":"libraryEntries"}}""")
        KitsuAccount.save("T", 7, 46474, "CURRENT", 2, null)
        assertEquals(before + 1, requests.size)
        assertTrue(requests.last().first.startsWith("PATCH /api/edge/library-entries/900"))
        assertTrue(""""progress":2""" in requests.last().second)
    }

    @Test fun aBrowserCheckSaysSo() = runBlocking {
        answer("<!DOCTYPE html><title>Just a moment...</title>", 403)
        try { Kitsu.signIn("me@example.com", "p"); fail("signed in") } catch (e: java.io.IOException) {
            assertEquals("Kitsu asked for a browser check. Try again later.", e.message)
        }
    }
}
