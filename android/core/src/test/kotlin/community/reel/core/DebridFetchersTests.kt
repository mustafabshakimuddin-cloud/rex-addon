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
import org.junit.Before
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList

/**
 * TorBox, AllDebrid and Premiumize: adding a release, watching it, and getting the episode's link,
 * against answers shaped like the services' own; the cache checks; and the account list.
 */
class DebridFetchersTests {
    private val server = MockWebServer()
    private val requests = CopyOnWriteArrayList<Pair<String, String>>()
    /** Path prefix → answers, used in turn (the last one repeats). */
    private val answers = mutableMapOf<String, MutableList<String>>()
    private val hash = "0123456789abcdef0123456789abcdef01234567"
    private val originals = listOf(TorBoxFetcher.base, AllDebridFetcher.base, PremiumizeFetcher.base, DebridCache.torboxBase, DebridCache.premiumizeBase)

    @Before fun setUp() {
        freshPlatform()
        HTTP.mock = null
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val target = request.target
                requests += "${request.method} $target" to (request.body?.utf8() ?: "")
                val path = target.substringBefore('?')
                val queue = synchronized(answers) { answers.entries.firstOrNull { path.endsWith(it.key) }?.value } ?: return MockResponse.Builder().code(404).build()
                val body = synchronized(queue) { if (queue.size > 1) queue.removeAt(0) else queue.first() }
                return MockResponse.Builder().code(200).body(body).build()
            }
        }
        server.start()
        val base = server.url("/").toString().trimEnd('/')
        TorBoxFetcher.base = base
        AllDebridFetcher.base = base
        PremiumizeFetcher.base = base
        DebridCache.torboxBase = base
        DebridCache.premiumizeBase = base
    }

    @After fun tearDown() {
        TorBoxFetcher.base = originals[0]
        AllDebridFetcher.base = originals[1]
        PremiumizeFetcher.base = originals[2]
        DebridCache.torboxBase = originals[3]
        DebridCache.premiumizeBase = originals[4]
        server.close()
    }

    private fun answer(path: String, vararg bodies: String) = synchronized(answers) { answers[path] = bodies.toMutableList() }
    private fun source(file: String? = "Show - 02.mkv") =
        StreamSource("s", "Addon", quality = "1080p", release = "[Group] Show (01-02)", file = file, infoHash = hash, cached = false)
    private fun fetch(fetcher: TorrentFetcher) = runBlocking { DebridFetch(fetcher, source(), sleep = {}).run() }

    @Test fun torbox() {
        answer("/torrents/mylist", """{"success":true,"data":[]}""",
            """{"success":true,"data":{"id":77,"hash":"$hash","download_state":"metaDL","progress":0}}""",
            """{"success":true,"data":{"id":77,"hash":"$hash","download_state":"downloading","progress":0.4,"download_speed":900000,"seeds":4}}""",
            """{"success":true,"data":{"id":77,"hash":"$hash","download_state":"completed","progress":1,"download_finished":true,"download_present":true,
               "files":[{"id":0,"name":"Pack/Show - 01.mkv","size":400},{"id":1,"name":"Pack/Show - 02.mkv","size":410}]}}""")
        answer("/torrents/createtorrent", """{"success":true,"detail":"Added","data":{"torrent_id":77,"hash":"$hash"}}""")
        answer("/torrents/requestdl", """{"success":true,"data":"https://store.torbox.example/77/1"}""")
        assertEquals("https://store.torbox.example/77/1", fetch(TorBoxFetcher("TB")))
        assertTrue(requests.any { it.first.startsWith("POST /torrents/createtorrent") && "magnet:?xt=urn:btih:$hash" in it.second })
        // The second file, by TorBox's own id.
        assertTrue(requests.any { it.first.contains("requestdl") && "torrent_id=77" in it.first && "file_id=1" in it.first })
        assertTrue(AddedTorrents.contains("torbox:77"))
    }

    @Test fun alldebrid() {
        answer("/v4.1/magnet/status", """{"status":"success","data":{"magnets":[]}}""",
            """{"status":"success","data":{"magnets":{"id":5,"hash":"$hash","status":"Downloading","statusCode":1,"size":1000,"downloaded":500,"downloadSpeed":2000,"seeders":3}}}""",
            """{"status":"success","data":{"magnets":{"id":5,"hash":"$hash","status":"Ready","statusCode":4,"size":1000,"downloaded":1000}}}""")
        answer("/v4/magnet/upload", """{"status":"success","data":{"magnets":[{"magnet":"m","hash":"$hash","id":5,"ready":false}]}}""")
        answer("/v4/magnet/files", """{"status":"success","data":{"magnets":[{"id":"5","files":[{"n":"Pack","e":[
            {"n":"Show - 01.mkv","s":400,"l":"https://alldebrid.example/f/1"},{"n":"Show - 02.mkv","s":410,"l":"https://alldebrid.example/f/2"}]}]}]}}""")
        answer("/v4/link/unlock", """{"status":"success","data":{"link":"https://dl.alldebrid.example/2.mkv"}}""")
        assertEquals("https://dl.alldebrid.example/2.mkv", fetch(AllDebridFetcher("AD")))
        assertTrue(requests.any { it.first.contains("/v4/link/unlock") && "alldebrid.example%2Ff%2F2" in it.first })
    }

    @Test fun alldebridErrorsFail() = runBlocking {
        val step = AllDebridFetcher.step(parseJson("""{"id":5,"status":"Not downloaded in 20 min","statusCode":7}"""))
        assertTrue(step is FetchStep.Failed)
    }

    @Test fun premiumizeCachedPlaysAtOnce() {
        answer("/transfer/directdl", """{"status":"success","content":[{"path":"Pack/Show - 01.mkv","size":400,"link":"https://pm.example/1"},
            {"path":"Pack/Show - 02.mkv","size":410,"link":"https://pm.example/2"}]}""")
        assertEquals("https://pm.example/2", fetch(PremiumizeFetcher("PM")))
        // Nothing was added to the account.
        assertFalse(requests.any { "/transfer/create" in it.first })
    }

    @Test fun premiumizeTransfer() {
        answer("/transfer/directdl", """{"status":"success","content":[]}""", """{"status":"success","content":[]}""",
            """{"status":"success","content":[{"path":"Pack/Show - 02.mkv","size":410,"link":"https://pm.example/2"}]}""")
        answer("/transfer/list", """{"status":"success","transfers":[]}""",
            """{"status":"success","transfers":[{"id":"T1","status":"running","progress":0.5,"src":"magnet:?xt=urn:btih:$hash"}]}""",
            """{"status":"success","transfers":[{"id":"T1","status":"finished","progress":1,"src":"magnet:?xt=urn:btih:$hash"}]}""")
        answer("/transfer/create", """{"status":"success","id":"T1","name":"Show","type":"torrent"}""")
        assertEquals("https://pm.example/2", fetch(PremiumizeFetcher("PM")))
        assertTrue(AddedTorrents.contains("premiumize:T1"))
    }

    @Test fun cacheChecks() = runBlocking {
        answer("/torrents/checkcached", """{"success":true,"data":[{"name":"Show","size":1,"hash":"${hash.uppercase()}"}]}""")
        assertEquals(setOf(hash), DebridCache.check(listOf(hash, "f".repeat(40)), DebridLink(DebridService.TORBOX, "TB")))
        answer("/cache/check", """{"status":"success","response":[false,true]}""")
        assertEquals(setOf(hash), DebridCache.check(listOf("f".repeat(40), hash), DebridLink(DebridService.PREMIUMIZE, "PM")))
        // TorBox's keyed answer reads the same.
        assertEquals(setOf(hash), DebridCache.torboxHashes(parseJson("""{"$hash":{"name":"Show"}}""")))
    }

    @Test fun marksWhatAccountsHave() = runBlocking {
        val bare = StreamSource("a", "Addon", quality = "1080p", release = "A", infoHash = hash)
        val other = StreamSource("b", "Addon", quality = "1080p", release = "B", infoHash = "e".repeat(40))
        val link = StreamSource("c", "Addon", quality = "1080p", release = "C", url = "https://x/resolve/1", cached = true, infoHash = "d".repeat(40))
        val accounts = listOf(DebridLink(DebridService.REALDEBRID, "R"), DebridLink(DebridService.TORBOX, "T"))
        val marked = SourceFinder.mark(listOf(bare, other, link), accounts) { _, account ->
            assertEquals(DebridService.TORBOX, account.service)
            setOf(hash)
        }
        assertEquals(listOf(DebridService.TORBOX), marked[0].cachedOn)
        assertTrue(marked[0].isCached)
        // Real-Debrid can't be asked, so the other torrent is left for Play to find out.
        assertTrue(marked[1].unchecked)
        assertFalse(marked[1].isCached)
        assertFalse(marked[2].unchecked)
        // With only TorBox, what it hasn't got is simply not cached.
        val torboxOnly = SourceFinder.mark(listOf(other), accounts.drop(1)) { _, _ -> emptySet() }
        assertFalse(torboxOnly[0].unchecked)
    }

    @Test fun accountsComeFromTheOldMainAndSecondService() {
        Platform.defaults.putString("debrid.service", "realdebrid")
        Platform.secrets.write("RD", "debrid.key")
        Platform.defaults.putString("debrid.secondaryService", "torbox")
        Platform.secrets.write("TB", "debrid.secondaryKey")
        val settings = AppSettings()
        assertEquals(listOf(DebridLink(DebridService.REALDEBRID, "RD"), DebridLink(DebridService.TORBOX, "TB")), settings.debridAccounts)
        // Reordered and extended, then read back.
        settings.debridAccounts = listOf(settings.debridAccounts[1], settings.debridAccounts[0], DebridLink(DebridService.PREMIUMIZE, " PM "))
        val again = AppSettings()
        assertEquals(listOf(DebridService.TORBOX, DebridService.REALDEBRID, DebridService.PREMIUMIZE), again.debridAccounts.map { it.service })
        assertEquals("PM", again.debridAccounts[2].key)
        assertEquals(DebridService.TORBOX, again.debridService)
        // Removing one forgets its key.
        again.debridAccounts = again.debridAccounts.take(1)
        assertEquals("", Platform.secrets.read("debrid.key.realdebrid") ?: "")
    }

    @Test fun torrentioAtItsPlainAddressTakesYourKeys() = runBlocking {
        val plain = StreamAddon("com.stremio.torrentio.addon", "Torrentio", server.url("/").toString().trimEnd('/'), useDebrid = true)
        assertTrue(plain.takesDebridKey)
        // Set up on its configure page already: left as it is.
        assertFalse(plain.copy(base = "https://torrentio.example/realdebrid=KEY%7Csort=size").takesDebridKey)
        assertFalse(StreamAddon("comet", "Comet", "https://comet.example", useDebrid = true).takesDebridKey)
        assertFalse(plain.copy(useDebrid = false).sendsDebridKey)
        assertEquals("debridoptions=nodownloadlinks%7Crealdebrid=AB%2BC", Addons.keySegment(DebridLink(DebridService.REALDEBRID, " AB+C| "), cachedOnly = true))
        assertEquals("torbox=T", Addons.keySegment(DebridLink(DebridService.TORBOX, "T"), cachedOnly = false))
        // One search per account, each with its key.
        answer("/stream/movie/tt1.json", """{"streams":[]}""")
        val accounts = listOf(DebridLink(DebridService.REALDEBRID, "R"), DebridLink(DebridService.TORBOX, "T"))
        SourceFinder.find(MediaKind.MOVIE, "tt1", SourceQuery(SourceRules(), listOf(plain), accounts)) { _, _ -> emptySet() }
        val asked = requests.map { it.first }.filter { "/stream/" in it }
        assertEquals(2, asked.size)
        assertTrue(asked.any { "realdebrid=R" in it && "nodownloadlinks" in it })
        assertTrue(asked.any { "torbox=T" in it })
    }

    @Test fun cometGetsEachAccountsKey() {
        val config = """{"maxSize":0,"debridService":"torrent","debridApiKey":"","debridServices":[],"resolutions":{"r2160p":false}}"""
        val segment = java.util.Base64.getEncoder().encodeToString(config.toByteArray())
        val comet = StreamAddon("comet.elfhosted.com", "Comet", "https://comet.example/$segment", useDebrid = true)
        assertEquals(Addons.KeyStyle.COMET, comet.keyStyle)
        // A Comet address without settings in it has nothing to swap the key into.
        assertNull(StreamAddon("comet.elfhosted.com", "Comet", "https://comet.example").keyStyle)
        val keyed = Addons.keyedBase(comet, DebridLink(DebridService.REALDEBRID, " RDKEY "), cachedOnly = true)
        val out = Addons.cometConfig(keyed.substringAfterLast('/'))!!
        assertEquals("realdebrid", out["debridService"].string())
        assertEquals("RDKEY", out["debridApiKey"].string())
        assertEquals("realdebrid", out["debridServices"].objects().single()["service"].string())
        // What was set on Comet's own page stays.
        assertEquals(false, out["resolutions", "r2160p"].bool())
        assertFalse(keyed.substringAfterLast('/').contains('/'))
    }

    @Test fun rememberedReadyTorrentsShowAsReady() = runBlocking {
        assertEquals(DebridService.REALDEBRID, DebridService.fromTag("RD+"))
        assertEquals(DebridService.TORBOX, DebridService.fromTag("TB⚡"))
        assertNull(DebridService.fromTag("Comet"))
        ReadyMemory.note(hash.uppercase(), DebridService.REALDEBRID)
        assertEquals(setOf(DebridService.REALDEBRID), ReadyMemory.snapshot()[hash])
        val bare = StreamSource("a", "Addon", quality = "1080p", release = "A", infoHash = hash)
        val accounts = listOf(DebridLink(DebridService.REALDEBRID, "R"))
        val marked = SourceFinder.mark(listOf(bare, bare.copy(id = "b", infoHash = "e".repeat(40))), accounts) { _, _ -> emptySet() }
        assertEquals(listOf(DebridService.REALDEBRID), marked[0].cachedOn)
        assertTrue(marked[0].isCached)
        assertTrue(marked[1].unchecked)
        // A remembered release that turns out not to be ready is forgotten.
        ReadyMemory.forget(hash, DebridService.REALDEBRID)
        assertTrue(ReadyMemory.snapshot().isEmpty())
    }

    @Test fun aReadyReleaseStillBeingMovedIsAskedAgain() = runBlocking {
        // Twice "downloading", then the file: one tap plays it.
        answer("/resolve/realdebrid/KEY/$hash/1/Film.mkv", "", "", "")
        val center = PlaybackCenter(SourceMemory(java.io.File(Platform.folder, "sources.json")), DownloadStore(java.io.File(Platform.folder, "dl")))
        center.readyRetryDelay = 1
        var asked = 0
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                asked++
                val location = if (asked <= 2) server.url("/videos/downloading_v2.mp4").toString() else "https://download.example/Film.mkv"
                return MockResponse.Builder().code(302).addHeader("Location", location).build()
            }
        }
        val link = server.url("/resolve/realdebrid/KEY/$hash/1/Film.mkv").toString()
        val ready = StreamSource("r", "Torrentio", addonHost = server.hostName, quality = "1080p", release = "Film", url = link, cached = true, debridTag = "RD+", infoHash = hash)
        assertEquals("https://download.example/Film.mkv", center.resolve(ready, "acct"))
        assertEquals(3, asked)
        // And remembered as ready on Real-Debrid.
        assertEquals(setOf(DebridService.REALDEBRID), ReadyMemory.snapshot()[hash])
        // A release that wasn't marked ready says so at once.
        asked = 0
        try {
            center.resolve(ready.copy(id = "u", cached = false, url = "$link?u"), "acct", fresh = true)
            org.junit.Assert.fail("resolved")
        } catch (e: ResolveException) {
            assertEquals(ResolveError.Downloading, e.error)
        }
        assertEquals(1, asked)
    }

    @Test fun noAddonsMeansNothingToSearch() = runBlocking {
        try {
            SourceFinder.find(MediaKind.MOVIE, "tt1", SourceQuery(SourceRules(), emptyList()))
            org.junit.Assert.fail("searched with no addons")
        } catch (_: NoAddonsException) {}
    }
}
