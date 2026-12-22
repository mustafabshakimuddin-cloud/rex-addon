package community.reel.core

import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.time.Duration
import java.time.Instant

/**
 * Season packs: the right episode's file whichever way a release is opened, and two episodes of one
 * pack kept apart. Downloads: what the services report, and a fetch that gives way.
 */
class DownloadsAndPacksTests {
    @Before fun setUp() { freshPlatform() }

    private fun source(release: String = "[Group] Show S01-S02 [Batch]", file: String? = null, index: Int? = null, tags: List<String> = emptyList()) =
        StreamSource("s", "SeaDex", quality = "1080p", tags = tags, release = release, file = file, size = "40 GB", infoHash = "ABC", fileIndex = index)

    private fun episode(season: Int, number: Int) = Episode("tt1:$season:$number", season, number, "Episode")

    // Packs

    /** Real-Debrid keeps every video of a pack, so the next episode plays from the same copy; a single release keeps only its file. */
    @Test fun aPackKeepsEveryEpisodeOnRealDebrid() {
        val files = listOf(DebridFile(1, "/Show/Show - 01.mkv", 500, false), DebridFile(2, "/Show/Show - 02.mkv", 500, false),
            DebridFile(3, "/Show/Show - 02.ass", 1, false))
        val pack = source(release = "[Group] Show (01-02) [Batch]").forEpisode(episode(1, 2))
        assertEquals(listOf(1, 2), DebridFetch.filesToKeep(files, pack, null))
        val single = source(release = "[Group] Show - 02", file = "Show - 02.mkv")
        assertEquals(listOf(2), DebridFetch.filesToKeep(files, single, null))
    }

    @Test fun aPackOfSeveralSeasonsGivesTheRightSeasonsFile() {
        val files = listOf(DebridFile(1, "/Show/Season 1/Show S01E05.mkv", 900, false),
            DebridFile(2, "/Show/Season 2/Show S02E05.mkv", 500, false),
            DebridFile(3, "/Show/Season 2/Show S02E06.mkv", 510, false))
        val wanted = source().forEpisode(episode(2, 5))
        assertEquals(2, DebridFetch.pickFile(files, wanted, null)?.id)
        assertEquals(3, DebridFetch.pickFile(files, wanted, 6)?.id)
        val foldered = listOf(DebridFile(1, "/Show/Season 1/Show - 05.mkv", 900, false), DebridFile(2, "/Show/Season 2/Show - 05.mkv", 500, false))
        assertEquals(2, DebridFetch.seasonOf("/Show/Season 2/Show - 05.mkv"))
        assertEquals(2, DebridFetch.pickFile(foldered, wanted, null)?.id)
    }

    @Test fun aSeasonThatMatchesNoFileStillFindsTheEpisode() {
        val files = listOf(DebridFile(1, "/Show S02E01.mkv", 500, false), DebridFile(2, "/Show S02E05.mkv", 400, false))
        assertEquals(2, DebridFetch.pickFile(files, source().forEpisode(episode(1, 5)), null)?.id)
    }

    @Test fun withoutTheEpisodeAPackStillFallsBackToTheLargestFile() {
        val files = listOf(DebridFile(1, "/Show - 01.mkv", 400, false), DebridFile(2, "/Show - 02.mkv", 600, false))
        assertEquals(2, DebridFetch.pickFile(files, source(), null)?.id)
        assertEquals(1, DebridFetch.pickFile(files, source().forEpisode(episode(1, 1)), null)?.id)
    }

    @Test fun twoEpisodesOfOnePackAreTwoFiles() {
        assertNotEquals(source().forEpisode(episode(1, 5)).fileKey, source().forEpisode(episode(1, 6)).fileKey)
        val indexed = source(index = 3)
        assertEquals(indexed.fileKey, indexed.forEpisode(episode(1, 5)).fileKey)
        assertEquals(source(), source().forEpisode(null))
    }

    @Test fun theQueueTakesTwoEpisodesOfOnePack() {
        val queue = DebridQueue(fetcher = { null })
        val item = MediaItem("tt1", MediaKind.SERIES, "Show")
        queue.add(PlaybackTarget(item, episode(1, 5)), source().forEpisode(episode(1, 5)))
        queue.add(PlaybackTarget(item, episode(1, 6)), source().forEpisode(episode(1, 6)))
        queue.add(PlaybackTarget(item, episode(1, 6)), source().forEpisode(episode(1, 6)))
        assertEquals(2, queue.items.size)
    }

    @Test fun packsAreMarked() {
        assertTrue(source().isPack)
        assertTrue(source(release = "Show.S03.1080p.WEB-DL.x265-GRP").isPack)
        assertTrue(source(release = "Show Complete Series 1080p").isPack)
        assertTrue(source(release = "Anything", tags = listOf("Batch")).isPack)
        assertFalse(source(release = "Show.S03E04.1080p.WEB-DL.x265-GRP").isPack)
        assertFalse(source(release = "Movie.2024.2160p.WEB-DL.DV-FLUX").isPack)
        assertTrue(source().sizeIsWholePack)
        assertFalse(source(file = "Show S01E05.mkv").sizeIsWholePack)
    }

    @Test fun allDebridKeepsTheAddonsFileNumbers() {
        val json = parseJson("""{"data":{"magnets":[{"files":[
            {"n":"Show - 01.mkv","s":100,"l":"https://alldebrid.com/f/1"},
            {"n":"Show - 02.mkv","s":100},
            {"n":"Extras","e":[{"n":"Show - 03.mkv","s":100,"l":"https://alldebrid.com/f/3"}]}
        ]}]}}""")
        val files = AllDebridFetcher.files(json)
        assertEquals(listOf(1, 3), files.map { it.id })
        assertEquals("https://alldebrid.com/f/3", DebridFetch.pickFile(files, source(index = 2), null)?.handle)
    }

    // Downloads

    @Test fun servicesReportInOneShape() {
        val downloading = DebridTransfer.of(DebridService.TORBOX, "1", "AAA", "A", step = FetchStep.Downloading(42.0, 3_000_000, 12))
        assertEquals(DebridTransfer.State.Downloading, downloading.state)
        assertEquals(42.0, downloading.percent, 0.0)
        assertEquals(12, downloading.seeders)
        assertEquals("aaa", downloading.hash)
        assertTrue(DebridTransfer.of(DebridService.ALLDEBRID, "2", "b", "B", step = FetchStep.Waiting("downloaded", 100.0)).isReady)
        assertEquals(DebridTransfer.State.Queued("queued"), DebridTransfer.of(DebridService.PREMIUMIZE, "3", "c", "C", step = FetchStep.Waiting("queued")).state)
        assertEquals(DebridTransfer.State.Failed("dead"), DebridTransfer.of(DebridService.REALDEBRID, "4", "d", "D", step = FetchStep.Failed("dead")).state)
        assertEquals(FetchStep.Downloading(30.0, 10, 4), RealDebridFetcher.step(DebridTorrent("X", "e", "downloading", 30.0, 10, 4)))
        assertEquals(FetchStep.Waiting("downloaded", 100.0), RealDebridFetcher.step(DebridTorrent("X", "e", "downloaded")))
        assertEquals(FetchStep.Failed(DebridFetch.failureText("magnet_error")), RealDebridFetcher.step(DebridTorrent("X", "e", "magnet_error")))
        assertEquals("abcdef0123456789abcdef0123456789abcdef01",
            PremiumizeFetcher.hashIn("magnet:?xt=urn:btih:ABCDEF0123456789ABCDEF0123456789ABCDEF01&dn=x"))
        val listed = RealDebridTorrents.torrent(parseJson("""{"id":"T","hash":"H","status":"downloading","progress":12,"filename":"Show.S01.mkv","bytes":2048,"added":"2026-12-21T10:00:00.000Z"}"""))
        assertEquals("Show.S01.mkv", listed?.name)
        assertEquals(2048L, listed?.bytes)
        assertEquals(Instant.parse("2026-12-21T10:00:00Z"), listed?.added)
    }

    @Test fun downloadsListsWhatsMovingThenWhatFinishedToday() {
        val now = Instant.ofEpochSecond(1_800_000_000)
        fun transfer(id: String, step: FetchStep, hoursAgo: Long?) =
            DebridTransfer.of(DebridService.REALDEBRID, id, id, id, added = hoursAgo?.let { now.minus(Duration.ofHours(it)) }, step = step)
        val all = listOf(transfer("oldReady", FetchStep.Waiting("downloaded", 100.0), 50),
            transfer("newReady", FetchStep.Waiting("downloaded", 100.0), 2),
            transfer("queued", FetchStep.Waiting("queued"), 1),
            transfer("failed", FetchStep.Failed("dead"), 90),
            transfer("moving", FetchStep.Downloading(10.0, null, null), 3),
            transfer("undatedReady", FetchStep.Waiting("downloaded", 100.0), null),
            transfer("oursUndated", FetchStep.Waiting("downloaded", 100.0), null))
        val shown = DebridTransfer.visible(all, now, known = setOf("oursundated"))
        assertEquals(listOf("moving", "queued", "failed", "newReady", "oursUndated"), shown.map { it.torrentID })
    }

    private class FakeService(override val service: DebridService) : TorrentFetcher {
        var fail = false
        override suspend fun existing(hash: String, source: StreamSource, episode: Int?): String? = null
        override suspend fun add(hash: String) = ""
        override suspend fun poll(id: String, source: StreamSource, episode: Int?): FetchStep = FetchStep.Failed("")
        override suspend fun delete(id: String) {}
        override suspend fun transfers(): List<DebridTransfer> {
            if (fail) throw DebridError("down")
            return listOf(DebridTransfer.of(service, service.raw, service.raw, service.title, step = FetchStep.Downloading(5.0, null, null)))
        }
    }

    @Test fun theStoreReadsEveryServiceAndKeepsAFailedOnesLastAnswer() = runBlocking {
        val rd = FakeService(DebridService.REALDEBRID)
        val torbox = FakeService(DebridService.TORBOX)
        val store = DebridTransfers(fetcher = { if (it.service == DebridService.REALDEBRID) rd else torbox }, sleep = {})
        store.accounts = { listOf(DebridLink(DebridService.REALDEBRID, "a"), DebridLink(DebridService.TORBOX, "b"), DebridLink(DebridService.REALDEBRID, "c")) }
        // Every key is read, two of one service included; the same torrent listed by both shows once.
        assertEquals(3, store.readable.size)
        store.refresh()
        assertEquals(2, store.transfers.size)
        assertTrue(store.transfers.all { it.account != null })
        torbox.fail = true
        store.refresh()
        assertEquals(2, store.transfers.size)
        assertNotNull(store.problems[DebridService.TORBOX])
    }

    /** What an addon's own link downloads to: Torrentio's options and Comet's settings. */
    @Test fun accountsWrittenIntoAddonLinksAreRead() {
        val comet = java.util.Base64.getEncoder().encodeToString(
            """{"debridService":"torbox","debridApiKey":"TB1","debridServices":[{"service":"alldebrid","apiKey":"AD1"}]}""".toByteArray())
        val addons = listOf(
            StreamAddon("com.stremio.torrentio.addon", "Torrentio", "https://torrentio.strem.fun/qualityfilter=cam|realdebrid=RD1"),
            StreamAddon("comet", "Comet", "https://comet.example/$comet"),
            StreamAddon("off", "Off", "https://torrentio.strem.fun/premiumize=PM1", enabled = false),
            StreamAddon("plain", "Plain", "https://torrentio.strem.fun"),
        )
        assertEquals(listOf(DebridLink(DebridService.REALDEBRID, "RD1"), DebridLink(DebridService.TORBOX, "TB1"), DebridLink(DebridService.ALLDEBRID, "AD1")),
            Addons.linkedAccounts(addons))
    }

    /** A ready release Reel didn't fetch opens its files: found by its id, or by name where the service lists folders. */
    @Test fun aTransferFindsItsEntryInTheAccount() {
        val entries = listOf(DebridCloud.Entry("A1", "Show S01", 0, null, emptyList()), DebridCloud.Entry("folder/Film", "Film 2024", 0, null, emptyList()))
        fun transfer(id: String, name: String) = DebridTransfer.of(DebridService.REALDEBRID, id, "h", name, step = FetchStep.Ready("https://x"))
        assertEquals("A1", DebridCloud.entry(transfer("A1", "Other"), entries)?.id)
        assertEquals("folder/Film", DebridCloud.entry(transfer("T9", "Film 2024"), entries)?.id)
        assertNull(DebridCloud.entry(transfer("Z", "Gone"), entries))
    }

    @Test fun originsRememberWhatEachTorrentWasFor() {
        val target = PlaybackTarget(MediaItem("tt1", MediaKind.SERIES, "Show"), episode(1, 5))
        FetchOrigins.note("ABC", target, source())
        assertEquals(target, FetchOrigins.origin("abc")?.target)
        for (index in 0 until FetchOrigins.LIMIT + 5) FetchOrigins.note("h$index", target, source(), Instant.ofEpochSecond(1_800_000_000L + index))
        assertEquals(FetchOrigins.LIMIT, FetchOrigins.all().size)
        assertNull(FetchOrigins.origin("h0"))
    }

    // A fetch that gives way

    @Test fun cancelledWhileAddingTheTorrentIsStillRemoved() = runBlocking {
        class SlowAdd : TorrentFetcher {
            override val service = DebridService.TORBOX
            val deleted = mutableListOf<String>()
            override suspend fun existing(hash: String, source: StreamSource, episode: Int?): String? = null
            override suspend fun add(hash: String): String { runCatching { delay(200) }; return "T1" }
            override suspend fun poll(id: String, source: StreamSource, episode: Int?): FetchStep = FetchStep.Downloading(1.0, null, null)
            override suspend fun delete(id: String) { deleted += id }
        }
        val fetcher = SlowAdd()
        val fetch = DebridFetch(fetcher, source(), sleep = { delay(10) })
        val run = launch { runCatching { fetch.run() } }
        delay(50)
        fetch.forget()  // Cancel, before the service has answered with the torrent's id
        run.join()
        assertEquals(listOf("T1"), fetcher.deleted)
        assertFalse(AddedTorrents.contains(AddedTorrents.mark("T1", DebridService.TORBOX)))
    }

    @Test fun aFetchNobodyWatchesGetsLongerBeforeItStalls() {
        val fetch = DebridFetch(FakeService(DebridService.REALDEBRID), source())
        assertEquals(Duration.ofMinutes(3), fetch.stallAfter)
        fetch.allowLonger(PlaybackCenter.UNWATCHED_STALL)
        assertEquals(Duration.ofMinutes(30), fetch.stallAfter)
        fetch.allowLonger(Duration.ofMinutes(1))
        assertEquals(Duration.ofMinutes(30), fetch.stallAfter)
    }

    // Still downloading

    @Test fun aReleaseStillDownloadingIsntShownAsInstant() {
        val addon = source(release = "Show.S01E05.1080p").copy(debridTag = "RD+", cached = true, url = "https://torrentio.example/resolve/realdebrid/KEY/abc/null/0/file.mkv")
        val bare = source().copy(cached = true, cachedOn = listOf(DebridService.REALDEBRID, DebridService.TORBOX))
        val downloading = mapOf("abc" to setOf(DebridService.REALDEBRID))
        val marked = DownloadingMemory.mark(listOf(addon, bare), downloading)
        assertFalse(marked[0].isCached)
        assertEquals(listOf(DebridService.REALDEBRID), marked[0].downloadingOn)
        assertTrue(marked[1].isCached)
        assertEquals(listOf(DebridService.TORBOX), marked[1].cachedOn)
        assertTrue(DownloadingMemory.mark(listOf(addon.copy(debridTag = "TB+")), downloading)[0].isCached)
        assertTrue(DownloadingMemory.mark(listOf(addon), emptyMap())[0].isCached)
    }

    private class Script(private val steps: MutableList<FetchStep>) : TorrentFetcher {
        override val service = DebridService.REALDEBRID
        var seenWhileDownloading: Set<String>? = null
        override suspend fun existing(hash: String, source: StreamSource, episode: Int?): String? = null
        override suspend fun add(hash: String) = "T"
        override suspend fun poll(id: String, source: StreamSource, episode: Int?): FetchStep {
            if (seenWhileDownloading == null) seenWhileDownloading = DownloadingMemory.snapshot().keys
            return if (steps.size > 1) steps.removeAt(0) else steps[0]
        }
        override suspend fun delete(id: String) {}
    }

    @Test fun theDownloadMemoryFollowsTheFetch() = runBlocking {
        val ready = Script(mutableListOf(FetchStep.Downloading(10.0, null, null), FetchStep.Ready("https://x.example/f.mkv")))
        DebridFetch(ready, source(), sleep = {}).run()
        assertEquals(setOf("abc"), ready.seenWhileDownloading)
        assertTrue(DownloadingMemory.snapshot().isEmpty())
        val failing = Script(mutableListOf(FetchStep.Failed(DebridFetch.failureText("error"))))
        runCatching { DebridFetch(failing, source(), sleep = {}).run() }
        assertTrue(DownloadingMemory.snapshot().isEmpty())
        DownloadingMemory.note("old", DebridService.REALDEBRID, Instant.now().minus(Duration.ofDays(2)))
        assertNull(DownloadingMemory.snapshot()["old"])
    }

    @Test fun realDebridsFailuresSayWhatHappened() {
        assertTrue(DebridFetch.failureText("error").contains("status: error"))
        assertTrue(DebridFetch.failureText("dead").contains("nobody is sharing"))
        assertTrue(DebridFetch.failureText("something_new").contains("status: something_new"))
    }
}
