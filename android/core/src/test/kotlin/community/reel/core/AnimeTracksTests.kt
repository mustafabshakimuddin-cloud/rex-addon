package community.reel.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Sub or dub: which tracks play, and which releases come first. */
class AnimeTracksTests {
    // A typical fansub release: two English tracks, full and signs-only, and a Spanish one.
    private val tracks = listOf(
        AnimeTracks.Track("1", "eng", "Signs & Songs", forced = false),
        AnimeTracks.Track("2", "eng", "Full Subtitles", forced = false),
        AnimeTracks.Track("3", "spa", "Español", forced = false),
    )

    @Test fun subtitlesPickTheFullTrack() {
        assertEquals("2", AnimeTracks.subtitle(tracks, "en", AnimeAudio.SUB))
        assertEquals("3", AnimeTracks.subtitle(tracks, "es", AnimeAudio.SUB))
        // A forced track counts as signs only.
        val forced = listOf(AnimeTracks.Track("a", "eng", "English", forced = true), AnimeTracks.Track("b", "eng", "English", forced = false))
        assertEquals("b", AnimeTracks.subtitle(forced, "en", AnimeAudio.SUB))
        // With only a signs track, that is still better than nothing.
        assertEquals("1", AnimeTracks.subtitle(tracks.take(1), "en", AnimeAudio.SUB))
    }

    @Test fun aDubKeepsOnlySigns() {
        assertEquals("1", AnimeTracks.subtitle(tracks, "en", AnimeAudio.DUB))
        assertNull(AnimeTracks.subtitle(tracks.drop(1), "en", AnimeAudio.DUB))
    }

    @Test fun languagesToAskFor() {
        val (subAudio, subSubtitles) = AnimeTracks.languages(AnimeAudio.SUB, "en")
        assertTrue("jpn" in subAudio && "en" in subSubtitles)
        assertTrue("eng" in AnimeTracks.languages(AnimeAudio.DUB, "").first)
        assertTrue("en" in AnimeTracks.languages(AnimeAudio.DUB, "").second)
    }

    @Test fun releasesFollowThePreference() {
        val dual = StreamSource(id = "[Judas] Frieren - 05 (1080p) [Dual Audio].mkv", addon = "Torrentio", quality = "1080p", release = "[Judas] Frieren - 05 (1080p) [Dual Audio].mkv")
        val dub = StreamSource(id = "Frieren S01E05 1080p English Dub", addon = "Torrentio", quality = "1080p", release = "Frieren S01E05 1080p English Dub")
        val sub = StreamSource(id = "[SubsPlease] Frieren - 05 (1080p) [ABCD1234].mkv", addon = "Torrentio", quality = "1080p", release = "[SubsPlease] Frieren - 05 (1080p) [ABCD1234].mkv")
        val dubbed = SourcePreferences(matchDevice = false, animeAudio = AnimeAudio.DUB)
        val subbed = SourcePreferences(matchDevice = false, animeAudio = AnimeAudio.SUB)
        assertTrue(dubbed.score(dual) > dubbed.score(sub) && dubbed.score(dub) > dubbed.score(sub))
        assertTrue(subbed.score(dub) < subbed.score(sub) && subbed.score(dual) == subbed.score(sub))
        // Not anime: no effect.
        assertEquals(SourcePreferences.none.score(dub), SourcePreferences.none.score(sub), 0.0)
    }
}
