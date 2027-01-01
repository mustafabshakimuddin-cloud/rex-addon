package community.reel.core.cast

import community.reel.core.AppLog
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
import community.reel.core.freshPlatform
import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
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
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.io.RandomAccessFile
import java.net.InetSocketAddress
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * This phone's whole side against Reel really running on an Android TV emulator: it reads the code
 * off the TV's screen, pairs, and has the TV's own player play a file. Only run by
 * tools/cast-check.sh, which starts the app and makes the video; skipped everywhere else.
 */
class TVEndToEndTests {
    private val video = System.getenv("REEL_TV_VIDEO")?.let(::File)
    private val executor = Executors.newSingleThreadExecutor { Thread(it, "main-for-test").apply { isDaemon = true } }
    private val main = executor.asCoroutineDispatcher()
    private lateinit var scope: CoroutineScope
    private lateinit var playback: PlaybackCenter
    private lateinit var phone: CastCenter
    private lateinit var library: Library
    private val server = HttpServer.create()
    private val remote = TVRemote(remotePort = System.getenv("REEL_TV_REMOTE_PORT")?.toIntOrNull() ?: 6466)
    private val asked = CopyOnWriteArrayList<String>()
    private val links = AtomicInteger()
    /** Links up to this one have expired. */
    @Volatile private var expired = 0
    private val key = "TORBOXKEY0123456789"
    private val show = MediaItem("tt0903747", MediaKind.SERIES, "Show")
    private fun episode(number: Int) = Episode("tt0903747:1:$number", 1, number, "Part $number")

    @Before fun setUp() {
        assumeTrue(video?.exists() == true)
        freshPlatform()
        server.executor = Executors.newCachedThreadPool { Thread(it).apply { isDaemon = true } }
        server.createContext("/") { request ->
            val path = request.requestURI.path
            asked += path
            request.use { if ((path.split('/')[1].toIntOrNull() ?: 0) <= expired) it.sendResponseHeaders(403, -1) else runCatching { file(it) } }
        }
        server.bind(InetSocketAddress(0), 0)
        server.start()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        Platform.main = main
        Platform.scope = scope
        HTTP.mock = okhttp3.Interceptor { chain ->
            val url = chain.request().url
            fun answer(code: Int, body: String = "", to: String? = null) = Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("").code(code)
                .apply { to?.let { header("Location", it) } }.body(body.toResponseBody("application/json".toMediaType())).build()
            when {
                url.encodedPath.startsWith("/meta/series/") -> answer(200,
                    """{"meta":{"id":"tt0903747","type":"series","name":"Show","videos":[${(1..2).joinToString(",") {
                        """{"id":"tt0903747:1:$it","season":1,"episode":$it,"name":"Part $it","released":"2020-01-0${it}T00:00:00.000Z"}"""
                    }}]}}""")
                url.encodedPath.contains("/stream/series/") -> {
                    val number = url.encodedPath.substringAfterLast(':').substringBefore('.')
                    answer(200, """{"streams":[{"name":"[TB+] Addon\n1080p","title":"Show.S01E0$number.1080p.WEB-GRP\n👤 5 💾 1 GB",
                        "url":"https://addon.example/resolve/torbox/$key/hash$number/0/Show.S01E0$number.mkv"}]}""")
                }
                url.encodedPath.startsWith("/resolve/") -> answer(302, to = "https://api.torbox.example/requestdl?token=$key&file=${url.pathSegments[3]}&redirect=true")
                // 10.0.2.2 is this computer, as the emulator sees it.
                url.encodedPath == "/requestdl" -> answer(302, to = "http://10.0.2.2:${server.address.port}/${links.incrementAndGet()}/${url.queryParameter("file")}/video.mkv")
                url.host == "10.0.2.2" -> answer(200)
                else -> answer(404)
            }
        }
        onMain {
            val settings = AppSettings().apply {
                debridAccounts = listOf(DebridLink(DebridService.TORBOX, key))
                addons = listOf(StreamAddon("addon", "Addon", "https://addon.example"))
            }
            library = Library()
            playback = PlaybackCenter(SourceMemory(), DownloadStore())
            phone = CastCenter(playback, library, settings, remote = remote)
        }
    }

    @After fun tearDown() {
        if (!::phone.isInitialized) return
        onMain { phone.leave() }
        runBlocking { delay(500) }
        scope.cancel()
        server.stop(0)
        HTTP.mock = null
        Platform.main = Dispatchers.Unconfined
        Platform.scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        executor.shutdown()
    }

    /** The video, or the part asked for, as a debrid service's server answers. */
    private fun file(request: HttpExchange) {
        val whole = video!!.length()
        val from = Regex("bytes=(\\d+)-").find(request.requestHeaders.getFirst("Range").orEmpty())?.groupValues?.get(1)?.toLong() ?: 0
        request.responseHeaders.apply {
            set("Accept-Ranges", "bytes")
            set("Content-Type", "video/x-matroska")
            if (from > 0) set("Content-Range", "bytes $from-${whole - 1}/$whole")
        }
        request.sendResponseHeaders(if (from > 0) 206 else 200, whole - from)
        RandomAccessFile(video, "r").use { it.seek(from); java.io.FileInputStream(it.fd).copyTo(request.responseBody) }
    }

    private fun <T> onMain(block: suspend () -> T): T = runBlocking { withContext(main) { block() } }

    private fun eventually(what: String, seconds: Int = 40, check: () -> Boolean) = runBlocking {
        val ok = withTimeoutOrNull(seconds * 1000L) { while (!withContext(main) { check() }) delay(100); true }
        if (ok == true) println("TV check: $what") else {
            shot("failed")
            throw AssertionError("$what: didn't happen in $seconds s. Phase ${phone.phase}, problem ${phone.problem}, state ${phone.state}, asked $asked, " +
                "log ${AppLog.entries.map { it.area + ": " + it.message }}")
        }
    }

    private fun adb(vararg command: String): String {
        val process = ProcessBuilder("adb", *command).redirectErrorStream(true).start()
        val text = process.inputStream.bufferedReader().readText()
        process.waitFor(60, TimeUnit.SECONDS)
        return text
    }

    private fun shot(name: String) {
        val folder = System.getenv("REEL_TV_SHOTS") ?: return
        ProcessBuilder("adb", "exec-out", "screencap", "-p").redirectOutput(File(folder, "tv-cast-$name.png")).start().waitFor(60, TimeUnit.SECONDS)
    }

    /** What the TV's screen says, for the code on it. */
    private fun onScreen(pattern: Regex, seconds: Int = 60): String? {
        val end = System.currentTimeMillis() + seconds * 1000
        while (System.currentTimeMillis() < end) {
            adb("shell", "uiautomator", "dump", "/sdcard/screen.xml")
            pattern.find(adb("shell", "cat", "/sdcard/screen.xml"))?.let { return it.groupValues[1] }
            Thread.sleep(1000)
        }
        return null
    }

    private fun pair() {
        onMain { phone.pair(CastCenter.Found("x", "TV", "127.0.0.1", CastReceiver.PORT), "Test phone") }
        eventually("the TV answered and shows a code") { phone.pairingWith != null }
        val code = onScreen(Regex("text=\"(\\d{3} \\d{3})\""))
        shot("code")
        assertTrue("no code on the TV's screen", code != null)
        onMain { phone.submit(code!!) }
        eventually("paired with the code on its screen") { phone.phase == CastCenter.Phase.CONNECTED }
    }

    private fun play(number: Int) {
        val source = StreamSource(id = "$number", addon = "Addon", addonHost = "addon.example", quality = "1080p", release = "Show.S01E0$number.1080p.WEB-GRP",
            sizeBytes = 1e9, cached = true, debridTag = "TB+", url = "https://addon.example/resolve/torbox/$key/hash$number/0/Show.S01E0$number.mkv")
        onMain { playback.session = PlayerSession(PlaybackTarget(show, episode(number)), "https://api.torbox.example/requestdl?token=$key&file=hash$number&redirect=true", source, null) }
    }

    @Test fun theTVPlaysWhatThePhoneSendsAndObeysIt() {
        pair()
        play(1)
        eventually("the TV's own player plays the file", 90) { phone.state.status == "playing" && phone.state.at > 3 && phone.state.duration > 100 }
        shot("playing")
        eventually("its audio and subtitle tracks are listed on the phone") { phone.state.audio.size == 2 && phone.state.subtitles.isNotEmpty() }
        onMain { phone.togglePlay() }
        eventually("paused from the phone") { phone.state.status == "paused" }
        Thread.sleep(2500)
        val stopped = onMain { phone.state.at }
        Thread.sleep(2500)
        assertTrue("it stays paused", phone.state.status == "paused" && kotlin.math.abs(phone.state.at - stopped) < 0.5)
        val other = onMain { phone.state.audio.first { it.id != phone.state.audioOn } }
        onMain { phone.togglePlay(); phone.seek(70.0); phone.selectAudio(other); phone.selectSubtitles(phone.state.subtitles.first()) }
        // Waits past the remote's own guess: only the TV's reports count.
        Thread.sleep(3000)
        eventually("it jumped, and switched audio and subtitles") {
            phone.state.status == "playing" && phone.state.at > 70 && phone.state.audioOn == other.id && phone.state.subtitleOn == phone.state.subtitles.first().id
        }
        eventually("the phone keeps the place") { (library.progress(PlaybackTarget(show, episode(1)))?.position ?: 0.0) > 70 }
        eventually("the next episode is there before it's needed", 60) { phone.state.nextReady }
        // Every link so far stops working, as debrid links do after a while.
        expired = links.get()
        onMain { phone.playNext() }
        eventually("the next episode plays after the phone renewed its expired link", 90) {
            phone.current?.target?.videoID == "tt0903747:1:2" && phone.state.status == "playing" && phone.state.at > 2
        }
        shot("next")
        assertFalse("no address the TV opened has the key", asked.any { it.contains(key) })
        val log = adb("logcat", "-d")
        assertFalse("the TV never saw the key", log.contains(key))
        onMain { phone.stop() }
        eventually("stopped from the phone") { !phone.isPlaying }
    }

    /** Not every TV has Google's remote service; where the emulator does, this turns it on for real. */
    @Test fun theTVTurnsOnAndOpensReel() {
        val ports = adb("shell", "ss -ltn || netstat -ltn")
        if (!ports.contains("6466")) { println("TV check: this emulator has no remote service, so turning on wasn't tried\n$ports"); return }
        pair()
        val peer = onMain { phone.tv!! }
        onMain { phone.setUpWaking(peer, "Test phone") }
        eventually("the TV's remote service shows its own code", 30) { phone.wakingSetUp != null }
        Thread.sleep(1500)
        shot("turn-on-code")
        adb("shell", "uiautomator", "dump", "/sdcard/screen.xml")
        val screen = adb("shell", "cat", "/sdcard/screen.xml")
        val texts = Regex("text=\"([^\"]+)\"").findAll(screen).map { it.groupValues[1] }.toList()
        val code = texts.map { it.replace(" ", "") }.firstOrNull { Regex("[0-9A-Fa-f]{6}").matches(it) }
            ?: texts.filter { Regex("[0-9A-Fa-f]").matches(it) }.joinToString("").takeIf { it.length == 6 }
        assertTrue("no code found in $texts", code != null)
        onMain { phone.submitWakeCode(code!!) }
        eventually("set up for turning on") { phone.pairedTVs.single().remote != null }
        onMain { phone.leave() }
        // On, with Reel closed: it only has to be opened.
        adb("shell", "am", "force-stop", "community.reel.app")
        val pinned = onMain { phone.pairedTVs.single().remote!! }
        val awake = runCatching { runBlocking { remote.open("127.0.0.1", pinned) } }
        println("TV check: opening Reel on a TV that's on: ${awake.exceptionOrNull()?.stackTraceToString()?.take(1500) ?: "done"}")
        Thread.sleep(4000)
        println("TV check: in front: " + adb("shell", "dumpsys activity activities | grep -m1 topResumedActivity").trim())
        shot("opened")
        adb("shell", "am", "force-stop", "community.reel.app")
        adb("shell", "input", "keyevent", "KEYCODE_SLEEP")
        Thread.sleep(4000)
        println("TV check: asleep: " + adb("shell", "dumpsys power | grep mWakefulness=").trim())
        onMain { phone.choose(phone.pairedTVs.single()) }
        eventually("turned on, Reel opened and connected", 90) { phone.phase == CastCenter.Phase.CONNECTED }
        println("TV check: awake: " + adb("shell", "dumpsys power | grep mWakefulness=").trim())
        shot("turned-on")
    }
}
