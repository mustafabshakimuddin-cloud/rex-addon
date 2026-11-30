package community.reel.core

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** Releases sent to Real-Debrid without playing: fetched in turn, two at a time, kept across restarts. */
class DebridQueueTests {
    /** An account where each release finishes when its gate opens (open at once unless held). */
    private class Account : DebridTorrents {
        val gates = mutableMapOf<String, CompletableDeferred<Unit>>()
        val failing = mutableSetOf<String>()
        val added = mutableListOf<String>()
        override suspend fun torrents() = emptyList<DebridTorrent>()
        override suspend fun addMagnet(hash: String): String { added += hash; return "T-$hash" }
        override suspend fun info(id: String): DebridTorrent {
            val hash = id.removePrefix("T-")
            gates[hash]?.await()
            val status = if (hash in failing) "dead" else "downloaded"
            return DebridTorrent(id, hash, status, 100.0, files = listOf(DebridFile(1, "/Show - 01.mkv", 400, true)),
                links = listOf("https://real-debrid.com/d/$hash"))
        }
        override suspend fun selectFiles(id: String, files: List<Int>) {}
        override suspend fun delete(id: String) {}
        override suspend fun unrestrict(link: String) = "https://download.example/${link.substringAfterLast('/')}.mkv"
    }

    private lateinit var account: Account

    @Before fun setUp() {
        freshPlatform()
        Platform.scope = CoroutineScope(Dispatchers.Unconfined)
        account = Account()
    }

    private fun queue() = DebridQueue(fetcher = { RealDebridFetcher(account) }, sleep = {})
    private val show = MediaItem("anilist:1", MediaKind.SERIES, "Show")
    private fun target(n: Int) = PlaybackTarget(show, Episode("anilist:1:$n", 1, n, "E$n"))
    private fun source(hash: String) = StreamSource(hash, "Torrentio", quality = "1080p", release = "[G] Show - 01", infoHash = hash, fileIndex = 0, cached = false)

    @Test fun fetchesAndSaysWhenReady() {
        val queue = queue()
        val ready = mutableListOf<String>()
        queue.onReady = { ready += it.source.infoHash!! }
        queue.resume(listOf(DebridLink(DebridService.REALDEBRID, "KEY")))
        queue.add(target(1), source("aaa"))
        assertEquals(DebridQueue.Status.READY, queue.items.single().status)
        assertEquals(listOf("aaa"), ready)
        // The same file again is the same item.
        queue.add(target(1), source("aaa"))
        assertEquals(1, queue.items.size)
    }

    @Test fun aFailureCanBeTriedAgain() {
        val queue = queue()
        queue.resume(listOf(DebridLink(DebridService.REALDEBRID, "KEY")))
        account.failing += "bbb"
        queue.add(target(2), source("bbb"))
        assertEquals(DebridQueue.Status.FAILED, queue.items.single().status)
        assertEquals(DebridFetch.failureText("dead"), queue.items.single().error)
        account.failing.clear()
        queue.retry(queue.items.single().id)
        assertEquals(DebridQueue.Status.READY, queue.items.single().status)
    }

    @Test fun twoAtATimeAndTheRestWait() {
        val queue = queue()
        queue.resume(listOf(DebridLink(DebridService.REALDEBRID, "KEY")))
        for (hash in listOf("c1", "c2", "c3")) account.gates[hash] = CompletableDeferred()
        queue.add(target(1), source("c1"))
        queue.add(target(2), source("c2"))
        queue.add(target(3), source("c3"))
        assertEquals(listOf("c1", "c2"), account.added)
        assertEquals(1, queue.items.count { it.status == DebridQueue.Status.WAITING })
        // One finishes; the third starts.
        account.gates["c1"]!!.complete(Unit)
        assertEquals(listOf("c1", "c2", "c3"), account.added)
        account.gates.values.forEach { it.complete(Unit) }
        assertTrue(queue.items.all { it.status == DebridQueue.Status.READY })
    }

    @Test fun keptAcrossARestart() {
        val queue = queue()
        queue.add(target(1), source("ddd"))
        // No key yet: it waits, and is still there next launch.
        assertEquals(DebridQueue.Status.WAITING, queue.items.single().status)
        val again = queue()
        assertEquals(listOf("ddd"), again.items.map { it.source.infoHash })
        again.resume(listOf(DebridLink(DebridService.REALDEBRID, "KEY")))
        assertEquals(DebridQueue.Status.READY, again.items.single().status)
    }
}
