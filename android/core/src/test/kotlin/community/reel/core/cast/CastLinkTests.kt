package community.reel.core.cast

import community.reel.core.AppSettings
import community.reel.core.DebridLink
import community.reel.core.DebridService
import community.reel.core.HTTP
import community.reel.core.MediaItem
import community.reel.core.MediaKind
import community.reel.core.PlaybackTarget
import community.reel.core.ResolveException
import community.reel.core.StreamAddon
import community.reel.core.StreamSource
import community.reel.core.freshPlatform
import kotlinx.coroutines.runBlocking
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.Base64

/** What may leave the phone: a video's own address, for every debrid service alike, and never a key. */
class CastLinkTests {
    private val services = DebridService.entries.filter { it != DebridService.NONE }
    private fun key(service: DebridService) = "KEY${service.raw.uppercase()}0123456789"
    private lateinit var settings: AppSettings

    /** Address to where it redirects; anything else answers 200. */
    private val redirects = mutableMapOf<String, String>()
    private val asked = mutableListOf<String>()

    @Before fun setUp() {
        freshPlatform()
        redirects.clear(); asked.clear()
        HTTP.mock = okhttp3.Interceptor { chain ->
            val url = chain.request().url.toString()
            synchronized(asked) { asked += url }
            val to = redirects[url]
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("")
                .code(if (to != null) 302 else if (url.contains("/gone/")) 404 else 200)
                .apply { to?.let { header("Location", it) } }
                .body("".toResponseBody("video/x-matroska".toMediaType())).build()
        }
        // Every service at once, which is how some people use Reel.
        settings = AppSettings().apply { debridAccounts = services.map { DebridLink(it, key(it)) } }
    }

    @After fun tearDown() { HTTP.mock = null }

    private fun source(tag: String? = "RD+", host: String? = "addon.example") =
        StreamSource(id = "x", addon = "Addon", addonHost = host, quality = "1080p", release = "Film", sizeBytes = 0.0, cached = true, debridTag = tag)

    private fun send(url: String, source: StreamSource = source()) = runBlocking { CastLink.forTV(url, source, settings) }

    private fun refused(url: String, source: StreamSource = source()) {
        val error = assertThrows(CastException::class.java) { send(url, source) }
        assertEquals(CastException.Why.KEY_IN_LINK, error.why)
        services.forEach { assertFalse(error.message!!.contains(key(it))) }
    }

    @Test fun everyServiceEndsAtTheVideoWithNoKey() {
        for (service in services) {
            val key = key(service)
            val first = "https://addon.example/resolve/${service.raw}/$key/hash/null/0/Film.mkv"
            // Some services' own API takes the key again on the way to the file.
            val second = "https://api.${service.raw}.example/v1/requestdl?token=$key&file_id=1&redirect=true"
            val file = "https://cdn.${service.raw}.example/dl/abc123/Film.mkv?token=signed-for-this-file"
            redirects[first] = second
            redirects[second] = file
            assertEquals(file, send(first))
            // The same when the phone had already followed the first step.
            assertEquals(file, send(second))
        }
    }

    @Test fun aLinkThatKeepsTheKeyIsNeverSentWhicheverServiceItBelongsTo() {
        for (service in services) {
            val key = key(service)
            refused("https://api.${service.raw}.example/file?token=$key")
            refused("https://cdn.example/$key/Film.mkv")
            refused("https://cdn.example/dl?u=${key.map { "%%%02X".format(it.code) }.joinToString("")}")
            refused("https://cdn.example/p/${Base64.getUrlEncoder().withoutPadding().encodeToString("""{"service":"${service.raw}","apiKey":"$key"}""".toByteArray())}/Film.mkv")
            refused("https://cdn.example/dl?d=${Base64.getEncoder().encodeToString("id:$key".toByteArray()).replace("=", "%3D")}")
        }
    }

    @Test fun aKeyInAnAddonsAddressCountsToo() {
        // An account that is only in the addon's own address, not in Reel's settings.
        settings.debridAccounts = emptyList()
        val comet = Base64.getEncoder().encodeToString("""{"debridService":"torbox","debridApiKey":"ONLYINCOMET999"}""".toByteArray())
        settings.addons = listOf(
            StreamAddon("com.stremio.torrentio.addon", base = "https://torrentio.example/sort=size%7Crealdebrid=ONLYINTORRENTIO1"),
            StreamAddon("comet", base = "https://comet.example/$comet", enabled = false),
            StreamAddon("other", base = "https://other.example/stremio/0f1e2d3c4b5a69788796a5b4c3d2e1f0/manifest"),
        )
        refused("https://cdn.example/f?k=ONLYINTORRENTIO1")
        refused("https://cdn.example/f?k=ONLYINCOMET999")
        refused("https://cdn.example/0f1e2d3c4b5a69788796a5b4c3d2e1f0/Film.mkv")
        assertEquals("https://cdn.example/f/Film.mkv", send("https://cdn.example/f/Film.mkv"))
    }

    @Test fun aDebridReleaseThatNeverLeavesTheAddonIsNotSent() {
        settings.addons = listOf(StreamAddon("proxy", base = "https://addon.example"))
        // The address looks harmless, but the addon plays it through your account.
        refused("https://addon.example/playback/opaque")
        // A plain file from an addon with no account behind it is fine.
        assertEquals("https://addon.example/files/Film.mp4", send("https://addon.example/files/Film.mp4", source(tag = null)))
    }

    @Test fun otherSignsOfAnAccountStopItToo() {
        refused("https://user:password@files.example/Film.mkv")
        refused("https://api.example/files/1/download?oauth_token=SOMEONEELSES")
        refused("https://api.example/f?apikey=x")
    }

    @Test fun whatCannotPlayOnTheTVSaysWhy() {
        assertThrows(CastException::class.java) { send("http://127.0.0.1:8080/Film.mkv") }
        redirects["https://addon.example/resolve/realdebrid/x"] = "https://addon.example/videos/downloading_v2.mp4"
        assertThrows(ResolveException::class.java) { send("https://addon.example/resolve/realdebrid/x") }
        assertThrows(community.reel.core.HttpStatusException::class.java) { send("https://cdn.example/gone/Film.mkv") }
        redirects["https://cdn.example/a"] = "https://cdn.example/b"
        redirects["https://cdn.example/b"] = "https://cdn.example/a"
        assertThrows(ResolveException::class.java) { send("https://cdn.example/a") }
    }

    @Test fun theTitleSentHasNoPictureWithAKeyInIt() {
        val item = MediaItem("tt1", MediaKind.MOVIE, "Film", poster = "https://posters.example/${key(DebridService.TORBOX)}/tt1.jpg", background = "https://images.example/b.jpg")
        val sent = PlaybackTarget(item).forTV(CastLink.secrets(settings))
        assertNull(sent.item.poster)
        assertEquals("https://images.example/b.jpg", sent.item.background)
        assertTrue(CastLink.secrets(settings).size >= services.size)
    }
}
