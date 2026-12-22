package community.reel.core

import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.time.Duration

/**
 * Ranking: a release you chose to download, once ready, ahead of the other ready ones; the index's
 * best (SeaDex) next; size judged per episode, never by a pack's total.
 */
class PackRankingTests {
    private lateinit var folder: File
    @Before fun setUp() { folder = freshPlatform() }

    private val gb = 1_073_741_824.0

    private fun source(id: String, quality: String = "1080p", tags: List<String> = emptyList(), cached: Boolean = true,
                       release: String? = null, file: String? = null, sizeBytes: Double = 0.0, episodeCount: Int? = null) =
        StreamSource(id, "Test", quality = quality, tags = tags, release = release ?: "Show.$id-GRP", file = file,
            sizeBytes = sizeBytes, seeders = 5, cached = cached, infoHash = id, episodeCount = episodeCount)

    private fun memory() = SourceMemory(File(folder, "sources-${System.nanoTime()}.json"))

    @Test fun aReadyReleaseYouChoseComesFirst() {
        ChosenReleases.note("MINE")
        val sources = listOf(source("4k", quality = "4K"), source("mine", quality = "720p"))
        assertEquals(listOf("mine", "4k"), SourceRanker.rank(sources, memory()).map { it.id })
    }

    /** The pack an earlier episode played from comes first for the next, however it's started. */
    @Test fun thePackYouPlayedComesFirstForTheNextEpisode() {
        PlayedPacks.note("PACK")
        val sources = listOf(source("4k", quality = "4K"), source("mine", tags = listOf("Best")), source("pack", tags = listOf("Batch")))
        assertEquals(listOf("pack", "mine", "4k"), SourceRanker.rank(sources, memory()).map { it.id })
        val waiting = listOf(source("4k", quality = "4K"), source("pack", tags = listOf("Batch"), cached = false))
        assertEquals(listOf("4k", "pack"), SourceRanker.rank(waiting, memory()).map { it.id })
    }

    @Test fun aChoiceStillDownloadingDoesntJumpTheReadyOnes() {
        ChosenReleases.note("mine")
        val sources = listOf(source("mine", cached = false), source("ready", quality = "720p"))
        assertEquals(listOf("ready", "mine"), SourceRanker.rank(sources, memory()).map { it.id })
    }

    @Test fun choicesAreKeptAndForgottenInTime() {
        ChosenReleases.note("old", now().minus(Duration.ofDays(61)))
        ChosenReleases.note("new")
        assertEquals(setOf("new"), ChosenReleases.snapshot())
    }

    @Test fun theIndexsBestLeadsTheReadyOnesPacksIncluded() {
        val sources = listOf(source("4k", quality = "4K"), source("best", tags = listOf("Best", "Batch"), release = "[Group] Show (01-12)"))
        assertEquals(listOf("best", "4k"), SourceRanker.rank(sources, memory()).map { it.id })
    }

    @Test fun theIndexsBestNeverJumpsAReadyRelease() {
        val sources = listOf(source("best", tags = listOf("Best"), cached = false), source("ready", quality = "720p"), source("other", cached = false))
        assertEquals(listOf("ready", "best", "other"), SourceRanker.rank(sources, memory()).map { it.id })
    }

    @Test fun aBigPackOfSmallFilesLosesToABetterSingle() {
        val pack = source("pack", tags = listOf("Batch"), release = "[Group] Show (01-28) [Batch]", sizeBytes = 20 * gb)
        val single = source("single", release = "[Group] Show - 05", sizeBytes = 2 * gb)
        assertEquals(28, pack.packEpisodes)
        assertEquals(20 * gb / 28, pack.episodeBytes!!, 1.0)
        assertEquals(0.0, pack.fileBytes, 0.0)
        assertEquals(2 * gb, single.episodeBytes!!, 0.0)
        assertEquals(listOf("single", "pack"), SourceRanker.rank(listOf(pack, single), memory()).map { it.id })
    }

    @Test fun aPackWithItsFileNamedIsThatFilesSize() {
        val pack = source("pack", tags = listOf("Batch"), release = "Show S01 1080p", file = "Show S01E05.mkv", sizeBytes = 3 * gb)
        assertEquals(3 * gb, pack.episodeBytes!!, 0.0)
        assertEquals(3 * gb, pack.fileBytes, 0.0)
    }

    @Test fun theSizeLimitIsPerEpisode() {
        val rules = SourceRules(maxSizeGB = 2, cachedOnly = false)
        assertTrue(SourceFinder.passes(source("pack", tags = listOf("Batch"), release = "[Group] Show (01-28)", sizeBytes = 40 * gb), rules, true))
        assertFalse(SourceFinder.passes(source("big", sizeBytes = 5 * gb), rules, true))
        assertFalse(SourceFinder.passes(source("counted", tags = listOf("Batch"), sizeBytes = 40 * gb, episodeCount = 10), rules, true))
    }

    @Test fun episodeSpansFromNames() {
        assertEquals(28, AnimeRelease.episodeSpan("[Group] Show (01-28) [1080p]"))
        assertNull(AnimeRelease.episodeSpan("[Group] Show (2019-2021) [1080p]"))
        assertNull(AnimeRelease.episodeSpan("[Group] Show - 05"))
    }

    @Test fun anExtensionsBestAndPacksAreRead() {
        val item = SourceExtension(id = "seadex", name = "SeaDex", code = "https://example.com/a.js", source = "https://example.com/list.json")
        val json = Json.parseToJsonElement("""[
            {"hash": "${"a".repeat(40)}", "title": "[Group] Show", "type": "best", "episodes": 12, "size": 12000},
            {"hash": "${"b".repeat(40)}", "title": "[Other] Show - 05", "type": "alt", "size": 1000}
        ]""")
        val found = ExtensionResults.sources(json, item)
        assertEquals(2, found.size)
        assertTrue(found[0].isIndexBest && found[0].isPack)
        assertEquals(12, found[0].packEpisodes)
        assertEquals(1000.0, found[0].episodeBytes!!, 0.0)
        assertFalse(found[1].isIndexBest || found[1].isPack)
    }

    @Test fun aPackNumberedAcrossTheShowPicksByPosition() {
        val files = (29..40).map { DebridFile(it - 28, "/Show S2/[Group] Show - $it.mkv", 500, false) }
        val wanted = source("pack", tags = listOf("Batch")).forEpisode(Episode("tt1:2:3", 2, 3, "Ep"))
        assertTrue(DebridFetch.pickFile(files, wanted, null)!!.path.endsWith("- 31.mkv"))
        val plain = (1..5).map { DebridFile(it, "/Show - 0$it.mkv", 500L + it, false) }
        assertNull(DebridFetch.byPosition(plain, 9, null))
        val missingFirst = (2..12).map { DebridFile(it, "/Show - $it.mkv", 500, false) }
        assertNull(DebridFetch.byPosition(missingFirst, 1, null))
    }
}
