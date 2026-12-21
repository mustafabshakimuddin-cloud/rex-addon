package community.reel.core

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger

/** Putting the source list together while addons are still answering. */
class SourceFinderTests {
    @Test fun twoListsPutTogetherAtOnceAskTheServiceOnce() = runBlocking {
        val asked = AtomicInteger()
        val gate = CompletableDeferred<Unit>()
        val answers = SourceFinder.CacheAnswers { hashes, _ ->
            asked.incrementAndGet()
            gate.await()
            hashes.take(1).toSet()
        }
        val account = DebridLink(DebridService.TORBOX, "KEY")
        val first = async { answers.check(listOf("a", "b"), account) }
        val second = async { answers.check(listOf("a", "b"), account) }
        yield()
        gate.complete(Unit)
        assertEquals(setOf("a"), first.await())
        assertEquals(setOf("a"), second.await())
        assertEquals(1, asked.get())
    }
}
