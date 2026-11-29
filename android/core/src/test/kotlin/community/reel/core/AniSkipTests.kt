package community.reel.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** AniSkip timings, the file's chapters, and which one a viewer is offered. */
class AniSkipTests {
    // A real answer (2026-11-29): Frieren episode 5 (MAL 52991), timed on two cuts 1 s apart.
    private val answer = parseJson("""{"found":true,"results":[
      {"interval":{"startTime":153.346,"endTime":243.346},"skipType":"op","skipId":"f5ca","episodeLength":1469.9685},
      {"interval":{"startTime":1370,"endTime":1460},"skipType":"ed","skipId":"2ff5","episodeLength":1471},
      {"interval":{"startTime":140,"endTime":230},"skipType":"op","skipId":"x","episodeLength":1440}],
      "message":"Successfully found skip times","statusCode":200}""")

    @Test fun picksTheTimingTakenOnTheClosestCut() {
        val segments = AniSkip.choose(AniSkip.parse(answer), 1470.0)
        assertEquals(listOf(SkipSegment(SkipKind.INTRO, 153.346, 243.346, true), SkipSegment(SkipKind.CREDITS, 1370.0, 1460.0, true)), segments)
        // A 1,440 s cut gets its own opening.
        assertEquals(140.0, AniSkip.choose(AniSkip.parse(answer), 1442.0).first { it.kind == SkipKind.INTRO }.start, 0.0)
    }

    @Test fun aDifferentCutGetsNothing() {
        // Thirty seconds off every timing: another release's timings would land in the wrong place.
        assertTrue(AniSkip.choose(AniSkip.parse(answer), 1500.0).none { it.kind == SkipKind.CREDITS })
        assertTrue(AniSkip.choose(AniSkip.parse(answer), 0.0).isEmpty())
    }

    @Test fun endingsAreKeptInsideTheFile() {
        val timings = listOf(AniSkip.Timing(SkipKind.CREDITS, 1400.0, 1480.0, 1471.0))
        assertEquals(1465.0, AniSkip.choose(timings, 1465.0).single().end, 0.0)
    }

    @Test fun chapterNamesWinOverAniSkip() {
        val chapters = listOf(Triple("Prologue", 0.0, 60.0), Triple("Opening", 60.0, 90.0), Triple("Part A", 150.0, 600.0))
        val aniskip = listOf(SkipSegment(SkipKind.INTRO, 153.0, 243.0, true), SkipSegment(SkipKind.CREDITS, 1370.0, 1460.0, true))
        val segments = SkipPlan.segments(chapters, aniskip)
        // The file's own Opening chapter; AniSkip fills in the ending it doesn't name.
        assertEquals(listOf(SkipSegment(SkipKind.INTRO, 60.0, 150.0), SkipSegment(SkipKind.CREDITS, 1370.0, 1460.0, true)), segments)
        assertEquals(SkipKind.INTRO, SkipPlan.current(segments, 61.5)?.kind)
        assertNull(SkipPlan.current(segments, 148.0))
        assertEquals(1370.0, SkipPlan.creditsStart(segments, 1470.0)!!, 0.0)
        assertEquals(1469.0, SkipPlan.target(SkipSegment(SkipKind.CREDITS, 1370.0, 1480.0), 1470.0), 0.0)
    }

    @Test fun chapterNames() {
        assertEquals(SkipKind.INTRO, SkipKind.of("OP"))
        assertEquals(SkipKind.CREDITS, SkipKind.of("Ending"))
        assertEquals(SkipKind.RECAP, SkipKind.of("Previously on"))
        assertNull(SkipKind.of("Part B"))
        assertNull(SkipKind.of("Opera"))
    }
}
