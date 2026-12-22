package community.reel.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The player loads up to 10 minutes ahead, within a memory cap that fits the device. */
class BufferPlanTests {
    @Test fun tenMinutesAheadWithinAMemoryCap() {
        assertEquals(600_000, BufferPlan.MAX_AHEAD_MS)
        assertTrue(BufferPlan.RESTART_MS <= BufferPlan.MIN_AHEAD_MS && BufferPlan.START_MS <= BufferPlan.MIN_AHEAD_MS)
        // A third of what the app may use, between 32 MB and 400 MB.
        assertEquals(128 shl 20, BufferPlan.bytes(384L shl 20))
        assertEquals(400 shl 20, BufferPlan.bytes(4L shl 30))
        assertEquals(32 shl 20, BufferPlan.bytes(48L shl 20))
    }
}
