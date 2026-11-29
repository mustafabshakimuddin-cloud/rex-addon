package community.reel.core

import kotlinx.serialization.json.JsonElement
import java.util.concurrent.ConcurrentHashMap

/** A part of an episode a viewer skips. */
enum class SkipKind {
    INTRO, RECAP, CREDITS;

    val skipTitle: String get() = when (this) {
        INTRO -> "Skip Intro"
        RECAP -> "Skip Recap"
        CREDITS -> "Skip Credits"
    }

    companion object {
        /** What a chapter's name says it is. Releases from most groups name the parts a viewer skips. */
        fun of(chapterName: String): SkipKind? {
            val lower = chapterName.lowercase()
            fun has(pattern: String) = Regex(pattern).containsMatchIn(lower)
            return when {
                has("""\b(recap|previously)\b""") -> RECAP
                has("""\b(intro|opening|op|title sequence|main title)\b""") -> INTRO
                has("""\b(credits|ending|ed|outro|end titles)\b""") -> CREDITS
                else -> null
            }
        }
    }
}

/** A stretch to skip, from the file's own chapters or from AniSkip. */
data class SkipSegment(val kind: SkipKind, val start: Double, val end: Double, val fromAniSkip: Boolean = false)

/** The skip segments for what's playing: the file's named chapters first, AniSkip for anything they don't cover. */
object SkipPlan {
    fun segments(chapters: List<Triple<String, Double, Double>>, aniskip: List<SkipSegment>): List<SkipSegment> {
        val own = chapters.mapNotNull { (name, start, duration) -> SkipKind.of(name)?.let { SkipSegment(it, start, start + duration) } }
        val covered = own.map { it.kind }.toSet()
        return (own + aniskip.filter { it.kind !in covered }).sortedBy { it.start }
    }

    /** The segment the playhead is in, a second after it starts and until three before it ends. */
    fun current(segments: List<SkipSegment>, now: Double): SkipSegment? = segments.firstOrNull { now >= it.start + 1 && now < it.end - 3 }

    /** Where the end credits begin, if a segment says so and it sits in the last third. */
    fun creditsStart(segments: List<SkipSegment>, duration: Double): Double? {
        if (duration <= 0) return null
        return segments.lastOrNull { it.kind == SkipKind.CREDITS && it.start > duration * 0.66 }?.start
    }

    /** Where a skip lands: the segment's end, but never past the last second. */
    fun target(segment: SkipSegment, duration: Double): Double = minOf(segment.end, maxOf(duration - 1, 0.0))
}

/**
 * AniSkip's crowd-timed openings, endings and recaps, by MyAnimeList id and episode. No key needed.
 * Each timing carries the episode length it was taken on; the one closest to this file's length is
 * used, and none if every one is more than [TOLERANCE] seconds off (a different cut).
 */
object AniSkip {
    @Volatile var base = "https://api.aniskip.com/v2"
    const val TOLERANCE = 20.0
    private val cache = ConcurrentHashMap<String, List<Timing>>()

    data class Timing(val kind: SkipKind, val start: Double, val end: Double, val episodeLength: Double)

    /** Segments for this episode of this file. Failures and unknown episodes are simply none. */
    suspend fun segments(malID: Int, episode: Int, duration: Double): List<SkipSegment> {
        val key = "$malID:$episode"
        val timings = cache[key] ?: run {
            val url = "$base/skip-times/$malID/$episode?types=op&types=ed&types=recap&types=mixed-op&types=mixed-ed&episodeLength=0"
            val found = try {
                parse(HTTP.getJson(url, retries = 1))
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: HttpStatusException) {
                // A 404 means nobody has timed this episode yet; anything else is tried again next time.
                if (e.code == 404) emptyList() else return emptyList()
            } catch (_: Exception) {
                return emptyList()
            }
            found.also { cache[key] = it }
        }
        return choose(timings, duration)
    }

    fun parse(json: JsonElement?): List<Timing> = json["results"].objects().mapNotNull { result ->
        val kind = when (result["skipType"].string()) {
            "op", "mixed-op" -> SkipKind.INTRO
            "ed", "mixed-ed" -> SkipKind.CREDITS
            "recap" -> SkipKind.RECAP
            else -> return@mapNotNull null
        }
        val start = result["interval", "startTime"].double() ?: return@mapNotNull null
        val end = result["interval", "endTime"].double() ?: return@mapNotNull null
        Timing(kind, start, end, result["episodeLength"].double() ?: 0.0)
    }

    /** For each kind, the timing taken on the closest episode length, if close enough and inside the file. */
    fun choose(timings: List<Timing>, duration: Double): List<SkipSegment> {
        if (duration <= 0) return emptyList()
        return timings.groupBy { it.kind }.mapNotNull { (_, group) ->
            val best = group.minByOrNull { kotlin.math.abs(it.episodeLength - duration) } ?: return@mapNotNull null
            if (kotlin.math.abs(best.episodeLength - duration) > TOLERANCE) return@mapNotNull null
            val end = minOf(best.end, duration)
            if (best.start < 0 || end - best.start < 5) return@mapNotNull null
            SkipSegment(best.kind, best.start, end, fromAniSkip = true)
        }.sortedBy { it.start }
    }
}
