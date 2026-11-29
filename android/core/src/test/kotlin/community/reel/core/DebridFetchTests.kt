package community.reel.core

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.time.Instant

/** Fetching a release Real-Debrid hasn't cached: add, choose the file, watch, play; or fail tidily. */
class DebridFetchTests {
    @Before fun setUp() { freshPlatform() }

    /** A Real-Debrid account that plays back a script of statuses. */
    private class FakeAccount(
        var existing: List<DebridTorrent> = emptyList(),
        val files: List<DebridFile> = listOf(DebridFile(1, "/Show - 01.mkv", 400, false), DebridFile(2, "/Show - 02.mkv", 410, false)),
        val script: MutableList<Pair<String, Double>> = mutableListOf(),
    ) : DebridTorrents {
        val calls = mutableListOf<String>()
        var selected = emptyList<Int>()
        override suspend fun torrents() = existing.also { calls += "list" }
        override suspend fun addMagnet(hash: String): String { calls += "add $hash"; return "NEW" }
        override suspend fun info(id: String): DebridTorrent {
            existing.firstOrNull { it.id == id }?.let { return it }
            val (status, progress) = if (script.size > 1) script.removeAt(0) else script.first()
            val shown = files.map { it.copy(selected = it.id in selected) }
            return DebridTorrent(id, "abc", status, progress, speed = 5_000_000, seeders = 12, files = shown,
                links = if (status == "downloaded") selected.map { "https://real-debrid.com/d/$it" } else emptyList())
        }
        override suspend fun selectFiles(id: String, files: List<Int>) { calls += "select $files"; selected = files }
        override suspend fun delete(id: String) { calls += "delete $id" }
        override suspend fun unrestrict(link: String) = "https://download.example/${link.substringAfterLast('/')}.mkv".also { calls += "unrestrict" }
    }

    private fun source(file: String? = "Show - 02.mkv", index: Int? = null) =
        StreamSource("s", "Torrentio", quality = "1080p", release = "[Group] Show (01-02)", file = file, infoHash = "ABC", fileIndex = index, cached = false)

    @Test fun addsChoosesTheFileWatchesAndPlays() = runBlocking {
        val account = FakeAccount(script = mutableListOf("magnet_conversion" to 0.0, "waiting_files_selection" to 0.0,
            "downloading" to 20.0, "downloading" to 70.0, "downloaded" to 100.0))
        val states = mutableListOf<DebridFetch.State>()
        val url = DebridFetch(account, source(), sleep = {}).run { states += it }
        assertEquals("https://download.example/2.mkv", url)
        assertEquals(listOf("list", "add abc", "select [2]", "unrestrict"), account.calls)
        assertTrue(states.any { it is DebridFetch.State.Downloading && it.percent == 70.0 })
        assertTrue(states.last() is DebridFetch.State.Ready)
        assertTrue(AddedTorrents.contains("NEW"))
    }

    @Test fun reusesTheReleaseWhenTheAccountHasItsFile() = runBlocking {
        val done = DebridTorrent("OLD", "abc", "downloaded", 100.0, files = listOf(DebridFile(1, "/Show - 01.mkv", 400, false),
            DebridFile(2, "/Show - 02.mkv", 410, true)), links = listOf("https://real-debrid.com/d/old"))
        val account = FakeAccount(existing = listOf(done))
        val url = DebridFetch(account, source(), sleep = {}).run()
        assertEquals("https://download.example/old.mkv", url)
        assertFalse(account.calls.any { it.startsWith("add") })
    }

    @Test fun addsAgainWhenTheAccountsCopyHasAnotherFile() = runBlocking {
        val other = DebridTorrent("OLD", "abc", "downloaded", 100.0, files = listOf(DebridFile(1, "/Show - 01.mkv", 400, true),
            DebridFile(2, "/Show - 02.mkv", 410, false)), links = listOf("https://real-debrid.com/d/old"))
        val account = FakeAccount(existing = listOf(other), script = mutableListOf("waiting_files_selection" to 0.0, "downloaded" to 100.0))
        DebridFetch(account, source(), sleep = {}).run()
        assertTrue("add abc" in account.calls)
    }

    @Test fun aStalledReleaseFailsAndIsRemoved() = runBlocking {
        var now = Instant.parse("2026-11-29T00:00:00Z")
        val account = FakeAccount(script = mutableListOf("waiting_files_selection" to 0.0, "downloading" to 5.0))
        val fetch = DebridFetch(account, source(), clock = { now }, sleep = { now = now.plusMillis(it) })
        try {
            fetch.run()
            fail("expected a stall")
        } catch (e: DebridError) {
            assertEquals(DebridFetch.STALLED, e.code)
        }
        assertTrue("delete NEW" in account.calls)
        assertFalse(AddedTorrents.contains("NEW"))
    }

    @Test fun anErrorStatusFails() = runBlocking {
        val account = FakeAccount(script = mutableListOf("dead" to 0.0))
        try {
            DebridFetch(account, source(), sleep = {}).run()
            fail("expected a failure")
        } catch (e: DebridError) {
            assertEquals(DebridFetch.failureText("dead"), e.message)
        }
        assertTrue("delete NEW" in account.calls)
    }

    @Test fun torrentsTheUserAddedAreNeverDeleted() = runBlocking {
        val theirs = DebridTorrent("THEIRS", "abc", "waiting_files_selection", 0.0, files = emptyList())
        val account = object : DebridTorrents by FakeAccount() {
            val deleted = mutableListOf<String>()
            var asked = 0
            override suspend fun torrents() = listOf(theirs)
            // Reused while it waits for a file choice, then it fails.
            override suspend fun info(id: String) = if (asked++ == 0) theirs else DebridTorrent(id, "abc", "error")
            override suspend fun delete(id: String) { deleted += id }
            override suspend fun addMagnet(hash: String) = "NEW"
        }
        runCatching { DebridFetch(account, source(), sleep = {}).run() }
        assertTrue(account.deleted.isEmpty())
    }

    @Test fun choosingTheFile() {
        val files = listOf(DebridFile(1, "/Pack/Extras/Creditless OP.mkv", 90, false), DebridFile(2, "/Pack/Show - 05 (1080p).mkv", 500, false),
            DebridFile(3, "/Pack/Show - 06 (1080p).mkv", 520, false), DebridFile(4, "/Pack/readme.txt", 1, false))
        // By the name the addon gave.
        assertEquals(2, DebridFetch.pickFile(files, source(file = "Show - 05 (1080p).mkv"), null)?.id)
        // By index: Torrentio counts from 0, Real-Debrid from 1.
        assertEquals(3, DebridFetch.pickFile(files, source(file = null, index = 2), null)?.id)
        // By episode number in a batch.
        assertEquals(2, DebridFetch.pickFile(files, source(file = null), 5)?.id)
        // Otherwise the largest video.
        assertEquals(3, DebridFetch.pickFile(files, source(file = null), null)?.id)
    }

    @Test fun readsRealDebridsAnswers() {
        val json = parseJson("""{"id":"ABCD","hash":"ABC","status":"downloading","progress":42.5,"speed":1234567,"seeders":9,
            "files":[{"id":1,"path":"/a.mkv","bytes":100,"selected":1},{"id":2,"path":"/b.mkv","bytes":200,"selected":0}],"links":[]}""")
        val torrent = RealDebridTorrents.torrent(json)!!
        assertEquals("abc", torrent.hash)
        assertEquals(42.5, torrent.progress, 0.0)
        assertEquals(listOf(true, false), torrent.files.map { it.selected })
    }

    @Test fun animeModeListsReleasesThatArentCachedYet() {
        val settings = AppSettings()
        settings.debridService = DebridService.REALDEBRID
        val library = Library(java.io.File(Platform.folder, "library.json"))
        val anime = PlaybackTarget(MediaItem("anilist:1", MediaKind.SERIES, "A", anime = AnimeInfo(anilistID = 1)))
        val film = PlaybackTarget(MediaItem("tt0111161", MediaKind.MOVIE, "Film"))
        assertTrue(PlaybackCenter.sourceQuery(anime, settings, library).torrentio.cachedOnly)
        library.animeOnly = true
        val query = PlaybackCenter.sourceQuery(anime, settings, library)
        assertFalse(query.torrentio.cachedOnly)
        assertTrue(query.includesUncached)
        assertTrue(PlaybackCenter.sourceQuery(film, settings, library).torrentio.cachedOnly)
        // Another service: Reel can't drive it, so instant releases only.
        settings.debridService = DebridService.ALLDEBRID
        assertTrue(PlaybackCenter.sourceQuery(anime, settings, library).torrentio.cachedOnly)
    }

    @Test fun cachedFirstThenTheBestSharedOfTheRest() {
        fun release(id: String, cached: Boolean, seeders: Int?) =
            StreamSource(id, "Torrentio", quality = "1080p", release = id, cached = cached, seeders = seeders, url = "https://x/$id")
        val ranked = SourceRanker.rank(listOf(release("few", false, 3), release("cached", true, 1), release("many", false, 80)),
            SourceMemory(java.io.File(Platform.folder, "memory.json")))
        assertEquals(listOf("cached", "many", "few"), ranked.map { it.id })
    }
}
