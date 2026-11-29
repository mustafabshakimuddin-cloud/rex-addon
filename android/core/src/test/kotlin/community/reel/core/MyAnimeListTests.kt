package community.reel.core

import kotlinx.coroutines.runBlocking
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.time.Instant
import java.util.concurrent.CopyOnWriteArrayList

/** MyAnimeList: PKCE sign-in, reading a list and writing changes back. */
class MyAnimeListTests {
    // A real answer (2026-11-29) from a public list, trimmed to two rows; the second is labelled hentai.
    private val listAnswer = """{"data":[
      {"node":{"id":48,"title":".hack//Sign","main_picture":{"medium":"https://cdn.myanimelist.net/images/anime/1443/94665.jpg","large":"https://cdn.myanimelist.net/images/anime/1443/94665l.jpg"},
       "num_episodes":26,"status":"finished_airing","media_type":"tv","nsfw":"white","genres":[{"id":2,"name":"Adventure"},{"id":10,"name":"Fantasy"}],"rating":"pg_13"},
       "list_status":{"status":"completed","score":7,"num_episodes_watched":26,"is_rewatching":false}},
      {"node":{"id":320,"title":"A Kite","num_episodes":2,"status":"finished_airing","media_type":"ova","nsfw":"gray",
       "genres":[{"id":1,"name":"Action"},{"id":12,"name":"Hentai"}],"rating":"rx"},
       "list_status":{"status":"completed","score":5,"num_episodes_watched":2,"is_rewatching":true}}],
     "paging":{}}"""

    private val server = MockWebServer()
    private val requests = CopyOnWriteArrayList<Pair<String, String>>()
    private var responses = ArrayDeque<MockResponse>()
    private val auth = MyAnimeList.authBase
    private val api = MyAnimeList.apiBase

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
        MyAnimeList.authBase = server.url("/oauth").toString().trimEnd('/')
        MyAnimeList.apiBase = server.url("/v2").toString().trimEnd('/')
        // Reel ships no client: each user registers their own.
        ServiceKeys.malClientID = "my-own-client"
    }

    @After fun tearDown() {
        MyAnimeList.authBase = auth
        MyAnimeList.apiBase = api
        server.close()
    }

    private fun answer(body: String, code: Int = 200) = synchronized(responses) { responses.addLast(MockResponse.Builder().code(code).body(body).build()) }

    @Test fun readsAListInReelsWords() {
        val rows = MyAnimeList.rows(parseJson(listAnswer))
        assertEquals(listOf(48, 320), rows.map { it.malID })
        assertEquals("COMPLETED", rows[0].status)
        assertEquals(70, rows[0].score)
        assertEquals(26, rows[0].progress)
        // MAL keeps a rewatch Completed, with a flag.
        assertEquals("REPEATING", rows[1].status)
        assertEquals(listOf("Action", "Hentai"), rows[1].genres)
        assertEquals("rx", rows[1].rating)
    }

    @Test fun statusesAndScoresBothWays() {
        for (status in listOf("CURRENT", "PLANNING", "COMPLETED", "PAUSED", "DROPPED")) {
            assertEquals(status, MyAnimeList.status(MyAnimeList.malStatus(status)))
        }
        assertEquals("status=completed&is_rewatching=true&num_watched_episodes=3&score=8", MyAnimeList.form("REPEATING", 3, 80))
        assertEquals("score=0", MyAnimeList.form(null, null, 0))
        assertEquals("num_watched_episodes=5", MyAnimeList.form(null, 5, null))
    }

    @Test fun matchedTitlesKeepMalsLabels() = runBlocking {
        AnimeMappingStore.current = AnimeMappingIndex(listOf(
            AnimeMappingEntry(anilistID = 48, malID = 48, type = "TV"),
            AnimeMappingEntry(anilistID = 320, malID = 320, type = "OVA"),
        ))
        val entries = MyAnimeList.entries(MyAnimeList.rows(parseJson(listAnswer))) { ids ->
            ids.map { MediaItem("anilist:$it", MediaKind.SERIES, "A$it", anime = AnimeInfo(anilistID = it)) }
        }
        assertEquals(listOf(48, 320), entries.map { it.mediaID })
        assertEquals(320, entries[1].item.anime?.malID)
        // MAL's own label is enough to block it, whatever AniList said.
        ContentBlocklist.current = ContentBlocklist()
        assertFalse(ContentPolicy.isShown(entries[1].item, ContentFilter(blockNSFW = false)))
        assertTrue(ContentPolicy.isShown(entries[0].item, ContentFilter()))
        AnimeMappingStore.current = null
    }

    @Test fun signInWithPkce() = runBlocking {
        val url = MyAnimeList.startSignIn(java.util.Random(1))
        assertTrue(url.startsWith("${MyAnimeList.authBase}/authorize?response_type=code&client_id=${MyAnimeList.clientID}&code_challenge="))
        assertTrue("code_challenge_method=plain" in url && "redirect_uri=reel%3A%2F%2Fmal" in url)
        val verifier = url.substringAfter("code_challenge=").substringBefore('&')
        val state = url.substringAfter("state=").substringBefore('&')
        assertTrue(verifier.length in 43..128)
        // A redirect for another sign-in is refused, and this one still waits.
        try { MyAnimeList.finishSignIn("reel://mal?code=C&state=other"); fail("accepted") } catch (_: java.io.IOException) {}
        answer("""{"token_type":"Bearer","expires_in":2678400,"access_token":"A","refresh_token":"R"}""")
        val token = MyAnimeList.finishSignIn("reel://mal?code=C%2B1&state=$state")
        assertEquals("A", token.accessToken)
        assertEquals("R", token.refreshToken)
        val (line, body) = requests.last()
        assertTrue(line.startsWith("POST /oauth/token"))
        assertTrue("client_id=${MyAnimeList.clientID}" in body && "code=C%2B1" in body && "code_verifier=$verifier" in body && "grant_type=authorization_code" in body)
        // Used once.
        try { MyAnimeList.finishSignIn("reel://mal?code=C&state=$state"); fail("reused") } catch (_: java.io.IOException) {}
    }

    @Test fun signInNeedsYourOwnClient() {
        ServiceKeys.malClientID = ""
        try { MyAnimeList.startSignIn(); fail("signed in without a client") } catch (e: java.io.IOException) {
            assertEquals("Enter your MyAnimeList client ID first.", e.message)
        }
    }

    @Test fun readsTheCodeOrItsAbsence() {
        assertEquals("abc" to "s", MyAnimeList.code("reel://mal?code=abc&state=s"))
        assertNull(MyAnimeList.code("reel://mal?error=access_denied&state=s"))
        val at = Instant.parse("2026-11-29T00:00:00Z")
        assertEquals(TrackerToken("A", at.plusSeconds(2_678_400), "R"),
            MyAnimeList.token(parseJson("""{"access_token":"A","expires_in":2678400,"refresh_token":"R"}"""), at))
    }

    @Test fun savesPatchTheListStatus() = runBlocking {
        answer("""{"status":"watching","num_episodes_watched":4}""")
        MALAccount.save("T", 0, 52991, "CURRENT", 4, null)
        val (line, body) = requests.last()
        assertTrue(line.startsWith("PATCH /v2/anime/52991/my_list_status"))
        assertEquals("status=watching&is_rewatching=false&num_watched_episodes=4", body)
    }

    @Test fun aRefusedTokenSignsOut() = runBlocking {
        answer("""{"error":"invalid_token"}""", 401)
        try { MyAnimeList.viewer("bad"); fail("found a viewer") } catch (_: TrackerSignedOut) {}
        answer("""{"id":7,"name":"Ren","picture":"https://a/p.png"}""")
        assertEquals(TrackerViewer(7, "Ren", "https://a/p.png"), MyAnimeList.viewer("good"))
        answer("""{"error":"invalid_grant"}""", 400)
        try { MyAnimeList.refresh(TrackerToken("A", now(), "R")); fail("refreshed") } catch (_: TrackerSignedOut) {}
    }
}
