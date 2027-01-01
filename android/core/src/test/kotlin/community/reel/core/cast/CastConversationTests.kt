package community.reel.core.cast

import community.reel.core.AppSettings
import community.reel.core.DebridLink
import community.reel.core.DebridService
import community.reel.core.DownloadStore
import community.reel.core.Episode
import community.reel.core.HTTP
import community.reel.core.Library
import community.reel.core.MediaItem
import community.reel.core.MediaKind
import community.reel.core.PlaybackCenter
import community.reel.core.PlaybackTarget
import community.reel.core.Platform
import community.reel.core.PlayerSession
import community.reel.core.SourceMemory
import community.reel.core.StreamAddon
import community.reel.core.StreamSource
import community.reel.core.Trakt
import community.reel.core.freshPlatform
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors

/** A phone and a TV on real sockets: pairing, playing, the remote, the next episode and a link that expires. */
class CastConversationTests {
    private val executor = Executors.newSingleThreadExecutor { Thread(it, "main-for-test").apply { isDaemon = true } }
    private val main = executor.asCoroutineDispatcher()
    private lateinit var scope: CoroutineScope
    private lateinit var settings: AppSettings
    private lateinit var library: Library
    private lateinit var playback: PlaybackCenter
    private lateinit var phone: CastCenter
    private lateinit var tv: CastReceiver
    private val scrobbles = CopyOnWriteArrayList<String>()
    private val played = CopyOnWriteArrayList<CastPlay>()
    private val commands = CopyOnWriteArrayList<CastMessage>()
    private var stops = 0
    /** How many times each link was made: a new one each time, as a debrid service does. */
    private val links = java.util.concurrent.atomic.AtomicInteger()
    private val key = "TORBOXKEY0123456789"

    private val show = MediaItem("tt0903747", MediaKind.SERIES, "Show")
    private fun episode(number: Int) = Episode("tt0903747:1:$number", 1, number, "Part $number")

    @Before fun setUp() {
        freshPlatform()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        Platform.main = main
        Platform.scope = scope
        HTTP.mock = okhttp3.Interceptor { chain ->
            val url = chain.request().url
            fun answer(body: String) = Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("").code(200)
                .body(body.toResponseBody("application/json".toMediaType())).build()
            fun redirect(to: String) = Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("").code(302)
                .header("Location", to).body("".toResponseBody()).build()
            when {
                url.encodedPath.startsWith("/meta/series/") -> answer(
                    """{"meta":{"id":"tt0903747","type":"series","name":"Show","videos":[${(1..3).joinToString(",") {
                        """{"id":"tt0903747:1:$it","season":1,"episode":$it,"name":"Part $it","released":"2020-01-0${it}T00:00:00.000Z"}"""
                    }}]}}""")
                url.encodedPath.contains("/stream/series/") -> {
                    val number = url.encodedPath.substringAfterLast(':').substringBefore('.')
                    answer("""{"streams":[{"name":"[TB+] Addon\n1080p","title":"Show.S01E0$number.1080p.WEB-GRP\n👤 5 💾 1 GB",
                        "url":"https://addon.example/resolve/torbox/$key/hash$number/0/Show.S01E0$number.mkv"}]}""")
                }
                url.encodedPath.startsWith("/resolve/") -> redirect("https://api.torbox.example/requestdl?token=$key&file=${url.pathSegments[3]}&redirect=true")
                url.encodedPath == "/requestdl" -> redirect("https://cdn.example/${links.incrementAndGet()}/${url.queryParameter("file")}/video.mkv")
                url.host == "cdn.example" -> answer("")
                else -> Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("").code(404).body("".toResponseBody()).build()
            }
        }
        onMain {
            settings = AppSettings().apply {
                debridAccounts = listOf(DebridLink(DebridService.TORBOX, key))
                addons = listOf(StreamAddon("addon", "Addon", "https://addon.example"))
            }
            library = Library()
            playback = PlaybackCenter(SourceMemory(), DownloadStore())
            phone = CastCenter(playback, library, settings, { action, target, _, _ -> scrobbles += "${action.name} ${target.videoID}" })
            tv = CastReceiver({ "Living room" }).also { wire(it) }
            tv.start()
        }
        eventually { tv.port != null }
    }

    private fun wire(tv: CastReceiver) {
        tv.onPlay = { played += it }
        tv.onCommand = { commands += it }
        tv.onStop = { stops++; tv.playing?.let { tv.ended(it.id) } }
    }

    @After fun tearDown() {
        onMain { phone.leave(); tv.stop() }
        scope.cancel()
        HTTP.mock = null
        Platform.main = Dispatchers.Unconfined
        Platform.scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        executor.shutdown()
    }

    private fun <T> onMain(block: suspend () -> T): T = runBlocking { withContext(main) { block() } }

    private fun eventually(seconds: Int = 10, check: () -> Boolean) = runBlocking {
        val ok = withTimeoutOrNull(seconds * 1000L) { while (!withContext(main) { check() }) delay(10); true }
        assertTrue("didn't happen in $seconds s", ok == true)
    }

    private fun place() = CastCenter.Found("x", "Living room", "127.0.0.1", tv.port!!)

    private fun pair() {
        onMain { phone.pair(place(), "Test phone") }
        eventually { phone.pairingWith != null && tv.pairing != null }
        onMain { phone.submit(tv.pairing!!.code) }
        eventually { phone.phase == CastCenter.Phase.CONNECTED && tv.phones.size == 1 }
    }

    private fun playFirst(at: Double? = null) {
        val source = StreamSource(id = "1", addon = "Addon", addonHost = "addon.example", quality = "1080p", release = "Show.S01E01.1080p.WEB-GRP",
            sizeBytes = 1e9, cached = true, debridTag = "TB+", url = "https://addon.example/resolve/torbox/$key/hash1/0/Show.S01E01.mkv")
        // As Play leaves it today: one redirect followed, and the key still in the address.
        val session = PlayerSession(PlaybackTarget(show, episode(1)), "https://api.torbox.example/requestdl?token=$key&file=hash1&redirect=true", source, at)
        onMain { playback.session = session }
        eventually { played.isNotEmpty() }
    }

    /** The TV's player reports every two seconds; here as often as the check runs. */
    private fun whilePlaying(at: Double, check: () -> Boolean) = eventually { say("playing", at, 1000.0); check() }

    private fun report(status: String, at: Double, duration: Double = 1000.0) = onMain { say(status, at, duration) }

    private fun say(status: String, at: Double, duration: Double) {
        val play = tv.playing!!
        tv.report(CastState(status, id = play.id, videoID = play.target.videoID, title = play.target.displayTitle, at = at, duration = duration,
            audio = listOf(CastTrack("0:0", "English", "en"), CastTrack("0:1", "Japanese", "ja")), audioOn = "0:0"))
    }

    @Test fun playGoesToTheTVWithoutTheKey() {
        pair()
        playFirst(at = 125.0)
        val play = played.single()
        assertEquals("https://cdn.example/1/hash1/video.mkv", play.url)
        assertFalse(CastMessage("play", play = play).encoded().decodeToString().contains(key))
        assertEquals(125.0, play.at, 0.0)
        assertNull("the player here stays closed", playback.session)
        report("playing", 130.0)
        eventually { phone.state.status == "playing" && phone.isPlaying }
        assertEquals(listOf("START tt0903747:1:1"), scrobbles.toList())
        report("playing", 200.0)
        eventually { library.progress(PlaybackTarget(show, episode(1)))?.position == 200.0 }
        assertEquals("Test phone", tv.connectedPhone)
    }

    @Test fun theRemoteControlsTheTV() {
        pair(); playFirst(); report("playing", 100.0)
        eventually { phone.isPlaying }
        onMain { phone.togglePlay(); phone.skip(-10.0); phone.selectAudio(phone.state.audio[1]); phone.selectSubtitles(null); phone.changeRate(1.5f) }
        eventually { commands.size == 5 }
        assertEquals(listOf("pause", "seek", "audio", "subtitles", "rate"), commands.map { it.what })
        assertEquals(90.0, commands[1].value!!, 1.0)
        assertEquals("0:1", commands[2].track)
        onMain { phone.stop() }
        eventually { stops == 1 && !phone.isPlaying }
        assertNull(tv.playing)
    }

    @Test fun theNextEpisodeIsSentAheadAndPlaysWithoutThePhone() {
        pair(); playFirst()
        whilePlaying(61.0) { tv.next != null }
        assertEquals("tt0903747:1:2", tv.next!!.target.videoID)
        assertFalse(tv.next!!.url.contains(key))
        eventually { phone.state.nextReady }
        report("playing", 995.0)
        eventually { phone.state.at == 995.0 }
        onMain { assertTrue(tv.playNext()) }
        eventually { phone.current?.target?.videoID == "tt0903747:1:2" }
        assertTrue(library.isWatched(episode(1)))
        assertTrue(scrobbles.contains("STOP tt0903747:1:1"))
        whilePlaying(61.0) { tv.next?.target?.videoID == "tt0903747:1:3" }
        // After the last episode there is nothing to wait for.
        onMain { tv.playNext() }
        eventually { phone.current?.target?.videoID == "tt0903747:1:3" }
        whilePlaying(61.0) { tv.isLast }
        assertFalse(onMain { tv.waitForNext() })
    }

    @Test fun anExpiredLinkIsMadeAgainByThePhone() {
        pair(); playFirst(); report("playing", 100.0)
        val fresh = onMain { tv.freshLink() }
        assertTrue(fresh.startsWith("https://cdn.example/") && fresh != played.single().url)
        assertFalse(fresh.contains(key))
    }

    @Test fun theTVWaitsForAPhoneThatIsAway() {
        pair(); playFirst(); report("playing", 100.0)
        eventually { phone.isPlaying }
        // The phone's app is closed, and the video goes on.
        phoneGoesAway()
        report("playing", 700.0)
        val waiting = scope.async(main) { tv.freshLink() }
        runBlocking { delay(200) }
        assertFalse(waiting.isCompleted)
        // Opened again: it finds the TV by itself, collects the position and answers.
        onMain { phone = CastCenter(playback, library, settings, { action, target, _, _ -> scrobbles += "${action.name} ${target.videoID}" }); phone.resume() }
        eventually { waiting.isCompleted }
        assertTrue(runBlocking { waiting.await() }.startsWith("https://cdn.example/"))
        eventually { library.progress(PlaybackTarget(show, episode(1)))?.position == 700.0 }
    }

    /** As when the system ends the app: the connection drops and nothing is said. */
    private fun phoneGoesAway() {
        val old = phone
        val field = CastCenter::class.java.getDeclaredField("connection").apply { isAccessible = true }
        val job = CastCenter::class.java.getDeclaredField("linkJob").apply { isAccessible = true }
        onMain {
            (job.get(old) as kotlinx.coroutines.Job).cancel()
            (field.get(old) as CastConnection).close()
        }
        eventually { tv.connectedPhone == null }
        runBlocking { delay(700) }  // The file with what was sent is written half a second later.
    }

    @Test fun aStrangerIsTurnedAway() {
        pair(); playFirst(); report("playing", 100.0)
        // Someone else on the Wi-Fi who knows this phone's id, but not the key.
        java.net.Socket("127.0.0.1", tv.port!!).use { socket ->
            socket.soTimeout = 3000
            val frames = CastFrames(socket.getInputStream(), socket.getOutputStream())
            val greeting = CastHandshake.greet(frames, tv.phones.single().id, "", CastCrypto.random(32))
            val seen = runCatching { greeting.channel.receive() }
            assertTrue(seen.isFailure)
            runCatching { greeting.channel.send(CastMessage("play", play = played.single().copy(id = "evil"))) }
        }
        java.net.Socket("127.0.0.1", tv.port!!).use { socket ->
            socket.soTimeout = 3000
            val frames = CastFrames(socket.getInputStream(), socket.getOutputStream())
            val error = runCatching { CastHandshake.greet(frames, "someone-else", "", CastCrypto.random(32)) }.exceptionOrNull() as CastException
            assertEquals(CastException.Why.UNKNOWN_PHONE, error.why)
        }
        runBlocking { delay(200) }
        assertEquals(1, played.size)
        assertEquals(CastCenter.Phase.CONNECTED, phone.phase)
    }

    @Test fun wrongCodesStopNewPhonesForAWhile() {
        repeat(5) {
            onMain { phone.pair(place(), "Test phone") }
            eventually { phone.pairingWith != null && tv.pairing != null }
            onMain { phone.submit(if (tv.pairing!!.code == "000000") "000001" else "000000") }
            eventually { phone.problem != null && tv.pairing == null }
            assertTrue(phone.problem!!.contains("isn't the code"))
        }
        onMain { phone.pair(place(), "Test phone") }
        eventually { phone.problem?.contains("10 minutes") == true }
        assertTrue(tv.phones.isEmpty())
    }

    @Test fun cancelledOnTheTV() {
        onMain { phone.pair(place(), "Test phone") }
        eventually { phone.pairingWith != null && tv.pairing != null }
        onMain { tv.cancelPairing() }
        onMain { phone.submit("123456") }
        eventually { phone.problem != null }
        assertTrue(tv.phones.isEmpty() && phone.pairedTVs.isEmpty())
    }

    @Test fun removingThePhoneOnTheTVEndsIt() {
        pair()
        onMain { tv.remove(tv.phones.single()) }
        eventually { phone.tv == null && phone.pairedTVs.isEmpty() }
    }

    @Test fun backToThisPhoneAtTheSamePlace() {
        pair(); playFirst(); report("playing", 300.0)
        eventually { phone.state.at == 300.0 }
        onMain { phone.leave(playHere = true) }
        eventually { stops == 1 && playback.session != null }
        assertEquals(300.0, playback.session!!.startAt!!, 1.0)
        assertEquals("tt0903747:1:1", playback.session!!.target.videoID)
        assertNull(phone.tv)
    }

    @Test fun aReleaseTheTVCannotOpenGivesWayToTheNext() {
        pair(); playFirst()
        onMain { tv.report(CastState("failed", id = tv.playing!!.id, error = "No decoder")) }
        // A hand-picked release has no stand-in: the list opens with the reason.
        eventually { playback.choosingSource != null }
        assertEquals("No decoder", playback.listNotice)
    }

    @Test fun turnedOffOnTheTV() {
        pair()
        onMain { tv.isOn = false }
        eventually { phone.problem?.contains("turned off") == true }
    }
}
