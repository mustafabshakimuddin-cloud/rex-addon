package community.reel.core

import kotlinx.serialization.Serializable

/**
 * What an anime catalogue (AniList, with MAL and Kitsu ids joined through the mapping) says about
 * a title. Saved with the title, so every field has a default: older files and titles that never
 * met AniList decode as `null` or empty.
 */
@Serializable
data class AnimeInfo(
    val anilistID: Int? = null,
    val malID: Int? = null,
    val kitsuID: Int? = null,
    val imdbID: String? = null,
    /** AniList's format: TV, TV_SHORT, MOVIE, OVA, ONA, SPECIAL, MUSIC. */
    val format: String? = null,
    /** FINISHED, RELEASING, NOT_YET_RELEASED, CANCELLED, HIATUS. */
    val status: String? = null,
    /** WINTER, SPRING, SUMMER, FALL. */
    val season: String? = null,
    val seasonYear: Int? = null,
    val episodes: Int? = null,
    val titleRomaji: String? = null,
    val titleEnglish: String? = null,
    val titleNative: String? = null,
    val nextEpisode: Int? = null,
    val nextEpisodeAt: Date? = null,
    /** What the catalogues say about the content; `null` until they have been asked. */
    val labels: ContentLabels? = null,
) {
    /** Ids this title is known by in blocklists and caches: `anilist:21`, `mal:21`, `kitsu:12`, `tt0388629`. */
    val keys: List<String>
        get() = listOfNotNull(
            anilistID?.let { "anilist:$it" }, malID?.let { "mal:$it" }, kitsuID?.let { "kitsu:$it" },
            imdbID?.takeIf { it.startsWith("tt") },
        )

    val isFilm: Boolean get() = format == "MOVIE"
}

/**
 * The labels [ContentPolicy] reads. Each source's own words are kept as they came, so a rule
 * change never needs the data fetched again.
 */
@Serializable
data class ContentLabels(
    val anilistGenres: List<String> = emptyList(),
    val anilistTags: List<RankedTag> = emptyList(),
    /** AniList's `isAdult`: broader than hentai (risqué series and art films carry it too). */
    val anilistAdult: Boolean? = null,
    val malGenres: List<String> = emptyList(),
    /** MAL's rating as either API writes it: `rx` or "Rx - Hentai", `r+` or "R+ - Mild Nudity". */
    val malRating: String? = null,
    val kitsuNSFW: Boolean? = null,
)

/** An AniList tag with how central it is to the title (0–100). */
@Serializable
data class RankedTag(
    val name: String,
    val rank: Int = 0,
    val category: String? = null,
    val isAdult: Boolean = false,
)

/** The anime facts of a title, when it has any. */
val MediaItem.animeKeys: List<String> get() = (anime?.keys ?: emptyList()) + listOf(id)

/** The title under its IMDb id, for services that only know IMDb (Trakt); `null` when it has none. */
fun MediaItem.imdbItem(): MediaItem? = when {
    id.startsWith("tt") -> this
    anime?.imdbID != null -> copy(id = anime.imdbID)
    else -> null
}
