package community.reel.core

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File
import java.time.Duration
import java.time.Instant

/**
 * The anime-lists mapping dataset, kept on disk and refreshed weekly. [current] answers "is this
 * Cinemeta title anime?" and joins ids; it stays `null` until the first copy has loaded, and a
 * failed download keeps the copy already there.
 */
object AnimeMappingStore {
    @Volatile var current: AnimeMappingIndex? = null
    val maxAge: Duration = Duration.ofDays(7)
    private val mutex = Mutex()

    private val file: File get() = File(Platform.folder, "anime-list.json")

    /** Loads the copy on disk, then downloads a fresh one when it is missing or a week old. */
    suspend fun prepare(download: suspend () -> String = { HTTP.getText(AnimeMappingIndex.SOURCE_URL) }) = mutex.withLock {
        if (current == null && file.exists()) {
            current = withContext(kotlinx.coroutines.Dispatchers.IO) { AnimeMappingIndex.parse(file.readText()) }
        }
        val age = if (file.exists()) Duration.between(Instant.ofEpochMilli(file.lastModified()), now()) else null
        if (age != null && age < maxAge && current != null) return@withLock
        val text = runCatching { download() }.getOrNull() ?: return@withLock
        val index = AnimeMappingIndex.parse(text)?.takeIf { it.size > 0 } ?: return@withLock
        current = index
        withContext(kotlinx.coroutines.Dispatchers.IO) {
            val temp = File(file.parentFile, file.name + ".tmp")
            temp.writeText(text)
            temp.renameTo(file)
        }
    }
}

object AnimeCatalog {
    /** Episode titles in this order: the device's language, then English, then romaji. */
    fun titleLanguages(device: String = Platform.languageCode): List<String> = listOf(device, "en", "x-jat", "ja").distinct()

    /** The AniList id behind an anime title: from its anime info, or an `anilist:N` id. */
    fun anilistID(item: MediaItem): Int? = item.anime?.anilistID ?: item.id.removePrefix("anilist:").takeIf { item.id.startsWith("anilist:") }?.toIntOrNull()

    /**
     * A title page for an AniList title: AniList for the title and its relations, ani.zip for the
     * episodes, the mapping for ids AniList lacks. Each episode carries the id progress is saved
     * under (the IMDb episode when known) and what Torrentio is asked for (Kitsu first).
     */
    suspend fun detail(item: MediaItem, filter: ContentFilter): MediaDetail {
        val id = anilistID(item) ?: throw java.io.IOException("This isn't an AniList title.")
        val found = AniList.detail(id, filter) ?: throw HttpStatusException(404, AniList.endpoint)
        val table = runCatching { AnimeEpisodeTable.parse(HTTP.getJson(AnimeEpisodeTable.url(id))) }.getOrNull()
        val mapping = AnimeMappingStore.current?.anilist(id)
        val anime = complete(found.item.anime ?: AnimeInfo(anilistID = id), table, mapping)
        val shown = found.item.copy(anime = anime)
        return MediaDetail(
            item = shown,
            runtime = found.durationMinutes?.let { "$it min" },
            released = found.startDate,
            episodes = if (anime.isFilm) emptyList() else episodes(anime, table, mapping),
            trailerYouTubeID = found.trailerYouTubeID,
            relations = found.relations,
            studios = found.studios,
        )
    }

    /** The anime info with the ids ani.zip and the mapping know and AniList doesn't. */
    fun complete(anime: AnimeInfo, table: AnimeEpisodeTable?, mapping: AnimeMappingEntry?): AnimeInfo = anime.copy(
        malID = anime.malID ?: table?.malID ?: mapping?.malID,
        kitsuID = anime.kitsuID ?: table?.kitsuID ?: mapping?.kitsuID,
        imdbID = anime.imdbID ?: table?.imdbID ?: mapping?.imdbIDs?.firstOrNull(),
    )

    /**
     * The regular episodes of an entry, numbered as AniList numbers them, shown as season 1. A show
     * still airing lists only up to its next episode (with that episode's date); ani.zip's episodes
     * fill in titles, stills and dates where it has them.
     */
    fun episodes(anime: AnimeInfo, table: AnimeEpisodeTable?, mapping: AnimeMappingEntry?, languages: List<String> = titleLanguages()): List<Episode> {
        val known = table?.regular ?: emptyList()
        val airing = anime.status == "RELEASING" || anime.status == "NOT_YET_RELEASED"
        val count = when {
            airing && anime.nextEpisode != null -> anime.nextEpisode
            else -> maxOf(anime.episodes ?: 0, known.maxOfOrNull { it.number } ?: 0)
        }
        if (count <= 0) return emptyList()
        return (1..count).map { number ->
            val episode = table?.episode(number)
            val released = when {
                episode?.airDate != null -> episode.airDate
                airing && number == anime.nextEpisode -> anime.nextEpisodeAt
                else -> null
            }
            Episode(
                id = AnimeStreams.progressID(anime, number, table, mapping) ?: "anilist:${anime.anilistID}:$number",
                season = 1,
                number = number,
                title = episode?.title(languages) ?: "Episode $number",
                overview = episode?.overview,
                thumbnail = episode?.image,
                released = released,
                streamID = AnimeStreams.lookup(anime, number, table, mapping)?.videoID,
            )
        }
    }
}

/**
 * Looks up AniList's labels for anime that reached a list through Cinemeta, Trakt or an addon,
 * so [ContentPolicy] can judge them. Asks in batches a second after the last request, through
 * AniList's rate limit; [onLearned] receives labels per IMDb id.
 */
class AnimeLabelLookup(
    private val scope: CoroutineScope,
    private val fetch: suspend (List<Int>) -> List<MediaItem> = { AniList.media(it) },
    private val onLearned: (Map<String, AnimeInfo>) -> Unit,
) {
    private val pending = LinkedHashSet<String>()
    private val asked = HashSet<String>()
    private var job: Job? = null
    private val lock = Any()

    /** Queues IMDb ids the mapping says are anime; each is asked once per launch. */
    fun request(imdbIDs: Collection<String>) {
        val index = AnimeMappingStore.current ?: return
        synchronized(lock) {
            val fresh = imdbIDs.filter { it !in asked && index.isAnime(it) }
            if (fresh.isEmpty()) return
            asked += fresh
            pending += fresh
            if (job?.isActive == true) return
            job = scope.launch {
                delay(1000)
                val batch = synchronized(lock) { pending.toList().also { pending.clear() } }
                runCatching { lookup(batch, index) }.getOrNull()?.takeIf { it.isNotEmpty() }?.let(onLearned)
            }
        }
    }

    /**
     * The labels for each IMDb title, from its main entry: the first season's TV entry (or the
     * film), so a risqué OVA sharing the IMDb id never decides for the whole series.
     */
    suspend fun lookup(imdbIDs: List<String>, index: AnimeMappingIndex): Map<String, AnimeInfo> {
        val main = imdbIDs.associateWith { mainEntry(index.imdb(it)) }.filterValues { it?.anilistID != null }
        if (main.isEmpty()) return emptyMap()
        val byAnilist = fetch(main.values.mapNotNull { it?.anilistID }).associateBy { it.anime?.anilistID }
        return main.mapNotNull { (imdb, entry) ->
            val info = byAnilist[entry?.anilistID]?.anime ?: return@mapNotNull null
            imdb to info.copy(imdbID = imdb, kitsuID = info.kitsuID ?: entry?.kitsuID)
        }.toMap()
    }

    companion object {
        fun mainEntry(entries: List<AnimeMappingEntry>): AnimeMappingEntry? =
            entries.minWithOrNull(compareBy<AnimeMappingEntry>(
                { if (it.type == "TV" || it.type == "MOVIE") 0 else 1 },
                { it.tvdbSeason?.let { season -> if (season <= 0) 99 else season } ?: 50 },
                { it.tvdbEpisodeOffset },
            ))
    }
}

/** One AniList list to browse: a sort, and optionally a season, genre or format. */
data class AnimeQuery(
    val sort: AniList.Sort = AniList.Sort.POPULARITY,
    val season: AniList.Season? = null,
    val year: Int? = null,
    val genre: String? = null,
    val format: String? = null,
) {
    suspend fun page(filter: ContentFilter, page: Int = 1): AniList.Page =
        AniList.browse(filter, page, sort, season, year, genre, format)

    companion object {
        /** AniList's genres a list may offer. Ecchi and Hentai are never browsable. */
        val genres = listOf("Action", "Adventure", "Comedy", "Drama", "Fantasy", "Horror", "Mahou Shoujo", "Mecha", "Music",
            "Mystery", "Psychological", "Romance", "Sci-Fi", "Slice of Life", "Sports", "Supernatural", "Thriller")

        /** The season after the one a date falls in. */
        fun nextSeason(date: Instant = now()): Pair<AniList.Season, Int> {
            val (season, year) = AniList.Season.of(date)
            val next = AniList.Season.entries[(season.ordinal + 1) % 4]
            return next to (if (next == AniList.Season.WINTER) year + 1 else year)
        }

        /** Explore's anime shelves: the lists, then one per genre. */
        fun shelves(date: Instant = now()): List<Pair<String, AnimeQuery>> {
            val (season, year) = AniList.Season.of(date)
            val (next, nextYear) = nextSeason(date)
            fun name(value: AniList.Season, year: Int) = value.name.lowercase().replaceFirstChar(Char::uppercase) + " $year"
            return listOf(
                "Trending Now" to AnimeQuery(AniList.Sort.TRENDING),
                "This Season · ${name(season, year)}" to AnimeQuery(AniList.Sort.POPULARITY, season, year),
                "Next Season · ${name(next, nextYear)}" to AnimeQuery(AniList.Sort.POPULARITY, next, nextYear),
                "Popular" to AnimeQuery(AniList.Sort.POPULARITY),
                "Top Rated" to AnimeQuery(AniList.Sort.SCORE),
                "Films" to AnimeQuery(AniList.Sort.POPULARITY, format = "MOVIE"),
            ) + genres.map { it to AnimeQuery(AniList.Sort.POPULARITY, genre = it) }
        }
    }
}
