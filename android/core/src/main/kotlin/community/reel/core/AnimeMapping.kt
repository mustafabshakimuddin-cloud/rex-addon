package community.reel.core

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * One anime entry in the mapping dataset (Fribb's anime-lists): the same title's ids across
 * catalogues, and where its episodes sit in the TVDB/IMDb numbering.
 */
data class AnimeMappingEntry(
    val anilistID: Int? = null,
    val malID: Int? = null,
    val kitsuID: Int? = null,
    val anidbID: Int? = null,
    val imdbIDs: List<String> = emptyList(),
    val tvdbID: Int? = null,
    /** The TVDB (and so Cinemeta) season this entry's episodes are in. */
    val tvdbSeason: Int? = null,
    /** How many episodes of that season come before this entry's first. */
    val tvdbEpisodeOffset: Int = 0,
    /** TV, MOVIE, OVA, ONA, SPECIAL… as the dataset writes it. */
    val type: String? = null,
)

/**
 * The mapping dataset, indexed. Answers "is this IMDb title anime?" with one lookup, and joins
 * AniList, MAL, Kitsu and IMDb ids without a request.
 */
class AnimeMappingIndex(val entries: List<AnimeMappingEntry>) {
    private val byAnilist = entries.filter { it.anilistID != null }.associateBy { it.anilistID!! }
    private val byMal = entries.filter { it.malID != null }.associateBy { it.malID!! }
    private val byKitsu = entries.filter { it.kitsuID != null }.associateBy { it.kitsuID!! }
    private val byImdb: Map<String, List<AnimeMappingEntry>> =
        entries.flatMap { entry -> entry.imdbIDs.map { it to entry } }.groupBy({ it.first }, { it.second })

    val size: Int get() = entries.size

    fun anilist(id: Int): AnimeMappingEntry? = byAnilist[id]
    fun mal(id: Int): AnimeMappingEntry? = byMal[id]
    fun kitsu(id: Int): AnimeMappingEntry? = byKitsu[id]
    /** Every entry sharing an IMDb id: one per season or cour of a long series. */
    fun imdb(id: String): List<AnimeMappingEntry> = byImdb[id] ?: emptyList()

    /** Whether a Cinemeta title is anime (§2.2 of the plan): its IMDb id is in the dataset. */
    fun isAnime(imdbID: String): Boolean = imdbID in byImdb

    /**
     * The AniList entry and its own episode number for a Cinemeta episode (`tt…`, season, episode):
     * the entry in that season with the largest offset still before the episode.
     */
    fun entryFor(imdbID: String, season: Int, episode: Int): Pair<AnimeMappingEntry, Int>? {
        val candidates = imdb(imdbID).filter { it.tvdbSeason == season && it.tvdbEpisodeOffset < episode }
        val entry = candidates.maxByOrNull { it.tvdbEpisodeOffset } ?: return null
        return entry to (episode - entry.tvdbEpisodeOffset)
    }

    /** Fills in the ids an [AnimeInfo] lacks from the dataset. */
    fun complete(info: AnimeInfo): AnimeInfo {
        val entry = info.anilistID?.let(::anilist) ?: info.malID?.let(::mal) ?: info.kitsuID?.let(::kitsu) ?: return info
        return info.copy(
            anilistID = info.anilistID ?: entry.anilistID,
            malID = info.malID ?: entry.malID,
            kitsuID = info.kitsuID ?: entry.kitsuID,
            imdbID = info.imdbID ?: entry.imdbIDs.firstOrNull(),
        )
    }

    companion object {
        /** Where the app downloads the dataset (about 7.5 MB, ~40,000 entries), refreshed weekly. */
        const val SOURCE_URL = "https://raw.githubusercontent.com/Fribb/anime-lists/master/anime-list-full.json"

        /** Reads the dataset leniently: a malformed entry costs that entry, not the file. */
        fun parse(text: String): AnimeMappingIndex? {
            val root = parseJson(text) as? JsonArray ?: return null
            return AnimeMappingIndex(root.mapNotNull { (it as? JsonObject)?.let(::entry) })
        }

        fun entry(json: JsonObject): AnimeMappingEntry? {
            val entry = AnimeMappingEntry(
                anilistID = json["anilist_id"].int(),
                malID = json["mal_id"].int(),
                kitsuID = json["kitsu_id"].int(),
                anidbID = json["anidb_id"].int(),
                // A list in the current file; a single id in older ones.
                imdbIDs = imdbList(json["imdb_id"]),
                tvdbID = json["tvdb_id"].int() ?: json["thetvdb_id"].int(),
                tvdbSeason = json["season", "tvdb"].int() ?: json["season"].int(),
                tvdbEpisodeOffset = json["episode_offset", "tvdb"].int() ?: json["episode_offset"].int() ?: 0,
                type = json["type"].string(),
            )
            return entry.takeIf { it.anilistID != null || it.malID != null || it.kitsuID != null }
        }

        private fun imdbList(value: JsonElement?): List<String> = when (value) {
            is JsonArray -> value.mapNotNull { (it as? JsonPrimitive)?.content }
            is JsonPrimitive -> listOfNotNull(value.string())
            else -> emptyList()
        }.filter { it.startsWith("tt") }
    }
}

/** One episode of an anime entry, as ani.zip lists it. */
data class AnimeEpisode(
    /** The entry's own number ("1"), or "S1" for a special. */
    val key: String,
    val number: Int,
    val isSpecial: Boolean,
    val tvdbSeason: Int? = null,
    val tvdbEpisode: Int? = null,
    val absolute: Int? = null,
    /** Titles by language: `en`, `ja`, `x-jat` (romaji), `de`, `fr`… */
    val titles: Map<String, String> = emptyMap(),
    val overview: String? = null,
    val image: String? = null,
    val airDate: java.time.Instant? = null,
    val runtimeMinutes: Int? = null,
) {
    /** The title in the first of these languages that has one. */
    fun title(languages: List<String>): String? = languages.firstNotNullOfOrNull { titles[it]?.takeIf(String::isNotBlank) }
}

/** An entry's episodes from ani.zip, with its ids. */
data class AnimeEpisodeTable(
    val anilistID: Int? = null,
    val malID: Int? = null,
    val kitsuID: Int? = null,
    val imdbID: String? = null,
    val episodes: List<AnimeEpisode> = emptyList(),
) {
    val regular: List<AnimeEpisode> get() = episodes.filter { !it.isSpecial }.sortedBy { it.number }
    fun episode(number: Int): AnimeEpisode? = episodes.firstOrNull { !it.isSpecial && it.number == number }

    companion object {
        const val BASE = "https://api.ani.zip/mappings"

        fun url(anilistID: Int) = "$BASE?anilist_id=$anilistID"

        fun parse(json: JsonElement?): AnimeEpisodeTable? {
            val root = json as? JsonObject ?: return null
            val mappings = root["mappings"]
            val episodes = (root["episodes"] as? JsonObject)?.mapNotNull { (key, value) -> episode(key, value as? JsonObject) } ?: emptyList()
            return AnimeEpisodeTable(
                anilistID = mappings["anilist_id"].int(),
                malID = mappings["mal_id"].int(),
                kitsuID = mappings["kitsu_id"].int(),
                imdbID = mappings["imdb_id"].string()?.takeIf { it.startsWith("tt") },
                episodes = episodes.sortedWith(compareBy({ it.isSpecial }, { it.number })),
            )
        }

        private fun episode(key: String, json: JsonObject?): AnimeEpisode? {
            json ?: return null
            val special = key.startsWith("S", ignoreCase = true)
            val number = (if (special) key.drop(1) else key).toIntOrNull() ?: return null
            val titles = (json["title"] as? JsonObject)?.mapNotNull { (lang, text) -> text.string()?.let { lang to it } }?.toMap() ?: emptyMap()
            return AnimeEpisode(
                key = key, number = number, isSpecial = special,
                tvdbSeason = json["seasonNumber"].int(),
                tvdbEpisode = json["episodeNumber"].int(),
                absolute = json["absoluteEpisodeNumber"].int(),
                titles = titles,
                overview = (json["overview"].string() ?: json["summary"].string())?.trim()?.takeIf { it.isNotEmpty() },
                image = json["image"].string(),
                airDate = json["airDateUtc"].string()?.let(DateParsing::parse) ?: json["airdate"].string()?.let(DateParsing::parseDay),
                runtimeMinutes = json["runtime"].int() ?: json["length"].int(),
            )
        }
    }
}

/** What to ask Torrentio and the addons for. */
data class StreamLookup(val kind: MediaKind, val videoID: String)

object AnimeStreams {
    /**
     * The stream id for an anime title or one of its episodes (§2.1, checked in Phase 0): Kitsu
     * first, which Torrentio takes natively and numbers per entry as AniList does; otherwise the
     * IMDb season and episode, from ani.zip's per-episode table, or else the dataset's offset.
     * `null` when nothing maps: better "no sources yet" than another season's releases.
     */
    fun lookup(
        anime: AnimeInfo,
        episode: Int?,
        table: AnimeEpisodeTable? = null,
        mapping: AnimeMappingEntry? = null,
    ): StreamLookup? {
        val kitsu = anime.kitsuID ?: table?.kitsuID ?: mapping?.kitsuID
        val imdb = anime.imdbID ?: table?.imdbID ?: mapping?.imdbIDs?.firstOrNull()
        if (episode == null || anime.isFilm) {
            kitsu?.let { return StreamLookup(MediaKind.MOVIE, "kitsu:$it") }
            imdb?.let { return StreamLookup(MediaKind.MOVIE, it) }
            return null
        }
        kitsu?.let { return StreamLookup(MediaKind.SERIES, "kitsu:$it:$episode") }
        imdb ?: return null
        table?.episode(episode)?.let { found ->
            val season = found.tvdbSeason
            val number = found.tvdbEpisode
            if (season != null && number != null) return StreamLookup(MediaKind.SERIES, "$imdb:$season:$number")
        }
        mapping?.tvdbSeason?.let { season -> return StreamLookup(MediaKind.SERIES, "$imdb:$season:${episode + mapping.tvdbEpisodeOffset}") }
        return null
    }

    /**
     * The id progress is saved under: the IMDb episode when one is known, so an episode watched
     * from Cinemeta and from AniList is the same episode; `anilist:ID:EP` otherwise.
     */
    fun progressID(anime: AnimeInfo, episode: Int?, table: AnimeEpisodeTable? = null, mapping: AnimeMappingEntry? = null): String? {
        val imdb = anime.imdbID ?: table?.imdbID ?: mapping?.imdbIDs?.firstOrNull()
        if (episode == null || anime.isFilm) return imdb ?: anime.anilistID?.let { "anilist:$it" }
        if (imdb != null) {
            table?.episode(episode)?.let { found ->
                if (found.tvdbSeason != null && found.tvdbEpisode != null) return "$imdb:${found.tvdbSeason}:${found.tvdbEpisode}"
            }
            mapping?.tvdbSeason?.let { return "$imdb:$it:${episode + mapping.tvdbEpisodeOffset}" }
        }
        return anime.anilistID?.let { "anilist:$it:$episode" }
    }
}
