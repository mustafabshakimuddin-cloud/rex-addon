package community.reel.core

import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import java.time.Duration
import java.time.Instant

/** An episode the story could do without: filler, or a recap of what came before. */
enum class EpisodeFlag(val title: String) { FILLER("Filler"), RECAP("Recap") }

/**
 * Filler and recap episodes, from MyAnimeList through Jikan's public API (no key; about three
 * requests a second). Kept on disk for a week per title, since they change only while a show airs.
 */
object EpisodeFlags {
    @Volatile var base = "https://api.jikan.moe/v4"
    private const val MAX_PAGES = 15
    private val week = Duration.ofDays(7)
    private val lock = Mutex()

    @Serializable private data class Saved(val fetchedAt: Date, val filler: List<Int> = emptyList(), val recap: List<Int> = emptyList())

    private val file get() = java.io.File(Platform.folder, "episode-flags.json")
    @Volatile private var saved: Map<Int, Saved>? = null
    /** The folder [saved] was read from: a new one (another profile, a test) is read afresh. */
    @Volatile private var savedFrom: java.io.File? = null

    /** One page of Jikan's episode list: each flagged episode by its number, and whether more pages follow. */
    fun parse(json: JsonElement?): Pair<Map<Int, EpisodeFlag>, Boolean> {
        val flags = json["data"].objects().mapNotNull { episode ->
            val number = episode["mal_id"].int() ?: return@mapNotNull null
            when {
                episode["filler"].bool() == true -> number to EpisodeFlag.FILLER
                episode["recap"].bool() == true -> number to EpisodeFlag.RECAP
                else -> null
            }
        }.toMap()
        return flags to (json["pagination", "has_next_page"].bool() == true)
    }

    /** A title's flagged episodes by MyAnimeList episode number. Failures are simply none, and not remembered. */
    suspend fun forAnime(malID: Int, now: Instant = now()): Map<Int, EpisodeFlag> = lock.withLock {
        if (savedFrom != Platform.folder) { saved = null; savedFrom = Platform.folder }
        val all = saved ?: load().also { saved = it }
        all[malID]?.takeIf { Duration.between(it.fetchedAt, now) < week }?.let { return@withLock flags(it) }
        val found = mutableMapOf<Int, EpisodeFlag>()
        var page = 1
        while (page <= MAX_PAGES) {
            val json = try {
                HTTP.getJson("$base/anime/$malID/episodes?page=$page", retries = 1)
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: HttpStatusException) {
                if (e.code == 404) break else return@withLock all[malID]?.let(::flags) ?: emptyMap()
            } catch (_: Exception) {
                return@withLock all[malID]?.let(::flags) ?: emptyMap()
            }
            val (flags, more) = parse(json)
            found += flags
            if (!more) break
            page += 1
            delay(400)
        }
        val entry = Saved(now, found.filterValues { it == EpisodeFlag.FILLER }.keys.sorted(), found.filterValues { it == EpisodeFlag.RECAP }.keys.sorted())
        saved = all + (malID to entry)
        runCatching { file.writeText(ReelJson.encodeToString(saved!!.mapKeys { it.key.toString() })) }
        found
    }

    private fun flags(saved: Saved) = saved.filler.associateWith { EpisodeFlag.FILLER } + saved.recap.associateWith { EpisodeFlag.RECAP }

    private fun load(): Map<Int, Saved> = runCatching {
        if (!file.exists()) emptyMap() else ReelJson.decodeFromString<Map<String, Saved>>(file.readText()).mapNotNull { (key, value) -> key.toIntOrNull()?.let { it to value } }.toMap()
    }.getOrDefault(emptyMap())

    /** Flags for a title's episodes, by episode id: AniList titles directly, Cinemeta episodes through the mapping. */
    suspend fun forEpisodes(item: MediaItem, episodes: List<Episode>): Map<String, EpisodeFlag> {
        val located = episodes.mapNotNull { episode ->
            val (malID, number) = Tracker.MAL.episode(PlaybackTarget(item, episode)) ?: return@mapNotNull null
            Triple(episode.id, malID, number ?: return@mapNotNull null)
        }
        val byTitle = located.map { it.second }.distinct().take(8).associateWith { forAnime(it) }
        return located.mapNotNull { (id, malID, number) -> byTitle[malID]?.get(number)?.let { id to it } }.toMap()
    }

    /** The episode after [index] in an ordered list, passing over filler and recaps when asked. */
    fun next(ordered: List<Episode>, index: Int, flags: Map<String, EpisodeFlag>, skip: Boolean): Episode? {
        if (index < 0) return null
        var at = index + 1
        while (at < ordered.size) {
            val episode = ordered[at]
            if (!skip || flags[episode.id] == null) return episode
            at += 1
        }
        return null
    }
}
