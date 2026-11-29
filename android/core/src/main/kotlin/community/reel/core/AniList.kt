package community.reel.core

import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.Request
import java.io.IOException
import java.time.Instant

/**
 * AniList's GraphQL API, read-only here: trending, seasons, search, titles, the airing schedule
 * and content labels for titles found elsewhere. No key needed to read. Sign-in and list sync
 * come with tracker sync (plan Phase 4).
 */
object AniList {
    @Volatile var endpoint = "https://graphql.anilist.co"
    /** The registered client (redirect `reel://anilist`). The implicit grant needs no secret. */
    const val CLIENT_ID = 58438

    val limiter = RateLimiter()

    enum class Season { WINTER, SPRING, SUMMER, FALL;
        companion object {
            /** The anime season a date falls in: Jan–Mar winter, Apr–Jun spring, and so on. */
            fun of(date: Instant = now()): Pair<Season, Int> {
                val utc = date.atZone(java.time.ZoneOffset.UTC)
                return entries[(utc.monthValue - 1) / 3] to utc.year
            }
        }
    }

    enum class Sort(val value: String) { TRENDING("TRENDING_DESC"), POPULARITY("POPULARITY_DESC"), SCORE("SCORE_DESC"), NEWEST("START_DATE_DESC") }

    /** One page of titles, and whether there's another. */
    data class Page(val items: List<MediaItem>, val hasNext: Boolean)

    /** An episode on the airing schedule. */
    data class Airing(val item: MediaItem, val episode: Int, val airingAt: Instant)

    /** The fields every query asks for: what lists, title pages and [ContentPolicy] need. */
    const val MEDIA_FIELDS = "id idMal format status season seasonYear episodes isAdult genres " +
        "title { romaji english native } coverImage { extraLarge color } bannerImage description(asHtml: false) " +
        "averageScore startDate { year } nextAiringEpisode { episode airingAt } tags { name rank category isAdult }"

    /**
     * What AniList is asked to leave out, as a first line: hentai always; with NSFW blocked, adult
     * titles and ecchi too. Every result is checked again in the app ([ContentPolicy]).
     */
    fun contentVariables(filter: ContentFilter): JsonObject = buildJsonObject {
        put("genreNotIn", buildJsonArray {
            add(kotlinx.serialization.json.JsonPrimitive("Hentai"))
            if (filter.blocksNSFW) add(kotlinx.serialization.json.JsonPrimitive("Ecchi"))
        })
        if (filter.blocksNSFW) put("isAdult", false)
    }

    private const val CONTENT_PARAMS = "\$genreNotIn: [String], \$isAdult: Boolean"
    private const val CONTENT_ARGS = "genre_not_in: \$genreNotIn, isAdult: \$isAdult"

    suspend fun trending(filter: ContentFilter, page: Int = 1): Page =
        browse(filter, page, sort = Sort.TRENDING)

    suspend fun seasonal(season: Season, year: Int, filter: ContentFilter, page: Int = 1, sort: Sort = Sort.POPULARITY): Page =
        browse(filter, page, sort, season, year)

    /** A page of a list: by season, genre or format, in an order. */
    suspend fun browse(
        filter: ContentFilter, page: Int = 1, sort: Sort = Sort.POPULARITY,
        season: Season? = null, year: Int? = null, genre: String? = null, format: String? = null,
    ): Page {
        val query = "query (\$page: Int, \$sort: [MediaSort], \$season: MediaSeason, \$year: Int, \$genre: String, \$format: MediaFormat, $CONTENT_PARAMS) { " +
            "Page(page: \$page, perPage: 50) { pageInfo { hasNextPage } media(type: ANIME, sort: \$sort, season: \$season, seasonYear: \$year, " +
            "genre: \$genre, format: \$format, $CONTENT_ARGS) { $MEDIA_FIELDS } } }"
        val variables = buildJsonObject {
            put("page", page)
            put("sort", buildJsonArray { add(kotlinx.serialization.json.JsonPrimitive(sort.value)) })
            season?.let { put("season", it.name) }
            year?.let { put("year", it) }
            genre?.let { put("genre", it) }
            format?.let { put("format", it) }
            contentVariables(filter).forEach { (key, value) -> put(key, value) }
        }
        return page(post(query, variables), filter)
    }

    /** Matches romaji, English, native and synonym titles. */
    suspend fun search(text: String, filter: ContentFilter, page: Int = 1): Page {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return Page(emptyList(), false)
        val query = "query (\$search: String, \$page: Int, $CONTENT_PARAMS) { Page(page: \$page, perPage: 50) { pageInfo { hasNextPage } " +
            "media(type: ANIME, search: \$search, sort: SEARCH_MATCH, $CONTENT_ARGS) { $MEDIA_FIELDS } } }"
        val variables = buildJsonObject {
            put("search", trimmed)
            put("page", page)
            contentVariables(filter).forEach { (key, value) -> put(key, value) }
        }
        return page(post(query, variables), filter)
    }

    /**
     * Titles by AniList id, up to 50 at once: content labels for anime found through Cinemeta, Trakt
     * or an addon. Not filtered: the caller needs the labels of blocked titles to hide them.
     */
    suspend fun media(ids: List<Int>): List<MediaItem> {
        if (ids.isEmpty()) return emptyList()
        val results = mutableListOf<MediaItem>()
        for (chunk in ids.distinct().chunked(50)) {
            val query = "query (\$ids: [Int]) { Page(perPage: 50) { media(id_in: \$ids, type: ANIME) { $MEDIA_FIELDS } } }"
            val variables = buildJsonObject { put("ids", buildJsonArray { chunk.forEach { add(kotlinx.serialization.json.JsonPrimitive(it)) } }) }
            results += post(query, variables)["data", "Page", "media"].objects().mapNotNull(::item)
        }
        return results
    }

    /** Everything a title page needs beyond [item]: relations, studios, trailer, runtime. */
    data class Detail(
        val item: MediaItem,
        val relations: List<AnimeRelation> = emptyList(),
        val studios: List<String> = emptyList(),
        val trailerYouTubeID: String? = null,
        val durationMinutes: Int? = null,
        val startDate: Instant? = null,
    )

    /**
     * One title in full. Its relations are filtered like any list: a sequel known to be hentai, or
     * NSFW for a profile that blocks it, isn't offered.
     */
    suspend fun detail(id: Int, filter: ContentFilter): Detail? {
        val query = "query (\$id: Int) { Media(id: \$id, type: ANIME) { $MEDIA_FIELDS duration startDate { year month day } " +
            "trailer { id site } studios(isMain: true) { nodes { name } } " +
            "relations { edges { relationType node { type $MEDIA_FIELDS } } } } }"
        val json = post(query, buildJsonObject { put("id", id) })
        return detail(json["data", "Media"].obj() ?: return null, filter)
    }

    fun detail(media: JsonObject, filter: ContentFilter): Detail? {
        val item = item(media) ?: return null
        val relations = media["relations", "edges"].objects().mapNotNull { edge ->
            val node = edge["node"].obj() ?: return@mapNotNull null
            if (node["type"].string() != null && node["type"].string() != "ANIME") return@mapNotNull null
            val related = item(node) ?: return@mapNotNull null
            AnimeRelation(edge["relationType"].string() ?: "OTHER", related)
        }.filter { ContentPolicy.isShown(it.item, filter) }
        val trailer = media["trailer"].obj()?.takeIf { it["site"].string() == "youtube" }?.get("id").string()?.trim()?.takeIf { it.isNotEmpty() }
        val start = media["startDate"].obj()?.let { date ->
            val year = date["year"].int() ?: return@let null
            runCatching { java.time.LocalDate.of(year, date["month"].int() ?: 1, date["day"].int() ?: 1).atStartOfDay(java.time.ZoneOffset.UTC).toInstant() }.getOrNull()
        }
        return Detail(
            item = item,
            relations = relations,
            studios = media["studios", "nodes"].objects().mapNotNull { it["name"].string() },
            trailerYouTubeID = trailer,
            durationMinutes = media["duration"].int(),
            startDate = start,
        )
    }

    /** Episodes airing between two moments, for the timetable and New Episodes. */
    suspend fun airing(from: Instant, to: Instant, filter: ContentFilter, page: Int = 1): Pair<List<Airing>, Boolean> {
        val query = "query (\$from: Int, \$to: Int, \$page: Int) { Page(page: \$page, perPage: 50) { pageInfo { hasNextPage } " +
            "airingSchedules(airingAt_greater: \$from, airingAt_lesser: \$to, sort: TIME) { episode airingAt media { $MEDIA_FIELDS } } } }"
        val variables = buildJsonObject {
            put("from", from.epochSecond)
            put("to", to.epochSecond)
            put("page", page)
        }
        val json = post(query, variables)
        val entries = json["data", "Page", "airingSchedules"].objects().mapNotNull { entry ->
            val item = item(entry["media"].obj() ?: return@mapNotNull null) ?: return@mapNotNull null
            val episode = entry["episode"].int() ?: return@mapNotNull null
            val at = entry["airingAt"].long() ?: return@mapNotNull null
            Airing(item, episode, Instant.ofEpochSecond(at))
        }.filter { ContentPolicy.isShown(it.item, filter) }
        return entries to (json["data", "Page", "pageInfo", "hasNextPage"].bool() ?: false)
    }

    private fun page(json: JsonElement, filter: ContentFilter): Page {
        val items = json["data", "Page", "media"].objects().mapNotNull(::item)
        return Page(ContentPolicy.shown(items, filter), json["data", "Page", "pageInfo", "hasNextPage"].bool() ?: false)
    }

    /** A title as the app shows it, from AniList's fields. Its id is `anilist:N` until mapped. */
    fun item(json: JsonObject): MediaItem? {
        val id = json["id"].int() ?: return null
        val romaji = json["title", "romaji"].string()
        val english = json["title", "english"].string()
        val native = json["title", "native"].string()
        val name = english?.takeIf { it.isNotBlank() } ?: romaji?.takeIf { it.isNotBlank() } ?: native ?: return null
        val format = json["format"].string()
        val genres = json["genres"].strings()
        val tags = json["tags"].objects().mapNotNull { tag ->
            val tagName = tag["name"].string() ?: return@mapNotNull null
            RankedTag(tagName, tag["rank"].int() ?: 0, tag["category"].string(), tag["isAdult"].bool() ?: false)
        }
        val next = json["nextAiringEpisode"].obj()
        val score = json["averageScore"].int()
        val year = json["seasonYear"].int() ?: json["startDate", "year"].int()
        return MediaItem(
            id = "anilist:$id",
            kind = if (format == "MOVIE") MediaKind.MOVIE else MediaKind.SERIES,
            name = name,
            poster = json["coverImage", "extraLarge"].string(),
            background = json["bannerImage"].string(),
            year = year?.toString(),
            // AniList scores out of 100; the app shows ratings out of 10.
            rating = score?.let { String.format(java.util.Locale.ROOT, "%.1f", it / 10.0) },
            genres = genres,
            overview = json["description"].string()?.let(::plainText),
            anime = AnimeInfo(
                anilistID = id,
                malID = json["idMal"].int(),
                format = format,
                status = json["status"].string(),
                season = json["season"].string(),
                seasonYear = json["seasonYear"].int(),
                episodes = json["episodes"].int(),
                titleRomaji = romaji, titleEnglish = english, titleNative = native,
                nextEpisode = next?.get("episode").int(),
                nextEpisodeAt = next?.get("airingAt").long()?.let(Instant::ofEpochSecond),
                labels = ContentLabels(anilistGenres = genres, anilistTags = tags, anilistAdult = json["isAdult"].bool()),
            ),
        )
    }

    /** AniList descriptions carry a little HTML even when asked for none. */
    fun plainText(html: String): String = html
        .replace(Regex("(?i)<br\\s*/?>"), "\n")
        .replace(Regex("<[^>]+>"), "")
        .replace("&amp;", "&").replace("&quot;", "\"").replace("&#039;", "'").replace("&lt;", "<").replace("&gt;", ">")
        .replace(Regex("\n{3,}"), "\n\n")
        .trim()

    /** One GraphQL request through the limiter; a 429 waits as long as AniList says, once. */
    suspend fun post(query: String, variables: JsonObject, token: String? = null): JsonElement {
        val body = buildJsonObject {
            put("query", query)
            put("variables", variables)
        }.toString()
        var attempt = 0
        while (true) {
            limiter.awaitTurn()
            val request = Request.Builder().url(HTTP.parse(endpoint)).post(jsonBody(body)).header("Accept", "application/json")
                .apply { if (token != null) header("Authorization", "Bearer $token") }.build()
            val answer = HTTP.send(request)
            limiter.record(answer.status, answer.headers["X-RateLimit-Remaining"]?.toIntOrNull(),
                answer.headers["X-RateLimit-Reset"]?.toLongOrNull(), answer.headers["Retry-After"]?.toLongOrNull())
            if (answer.status == 429 && attempt == 0) { attempt += 1; continue }
            if (answer.status == 401 || (answer.status == 400 && token != null && "Invalid token" in answer.body)) throw SignedOut()
            if (!answer.ok) throw HttpStatusException(answer.status, endpoint)
            val json = parseJson(answer.body) ?: throw IOException("AniList's answer couldn't be read.")
            json["errors"].objects().firstOrNull()?.let { error ->
                if (json["data"] == null || json["data"] is kotlinx.serialization.json.JsonNull) throw IOException("AniList: ${error["message"].string() ?: "error"}")
            }
            return json
        }
    }

    // Accounts

    /** AniList refused the token: signed out, or it expired. */
    class SignedOut : IOException("AniList signed this app out. Connect again in Settings.")

    /** A signed-in account's token. The implicit grant gives one valid for a year, with no refresh. */
    @kotlinx.serialization.Serializable
    data class Token(val accessToken: String, val expiresAt: Date) {
        fun expiresWithin(days: Long, at: Instant = now()): Boolean = expiresAt.isBefore(at.plus(java.time.Duration.ofDays(days)))
    }

    /** Where sign-in starts: AniList's page, which comes back to `reel://anilist#access_token=…`. */
    val authorizeURL: String get() = "https://anilist.co/api/v2/oauth/authorize?client_id=$CLIENT_ID&response_type=token"
    const val REDIRECT = "reel://anilist"

    /** The token in the address AniList sent back, or `null` when it carries none. */
    fun token(redirect: String, at: Instant = now()): Token? {
        val fragment = redirect.substringAfter('#', "").ifEmpty { redirect.substringAfter('?', "") }
        val values = fragment.split('&').mapNotNull { part ->
            val pieces = part.split('=', limit = 2)
            if (pieces.size != 2) null else pieces[0] to java.net.URLDecoder.decode(pieces[1], "UTF-8")
        }.toMap()
        val access = values["access_token"]?.takeIf { it.isNotBlank() } ?: return null
        val seconds = values["expires_in"]?.toLongOrNull() ?: 31_536_000
        return Token(access, at.plusSeconds(seconds))
    }

    data class Viewer(val id: Int, val name: String, val avatar: String?)

    suspend fun viewer(token: String): Viewer {
        val json = post("query { Viewer { id name avatar { medium } } }", buildJsonObject {}, token)
        val viewer = json["data", "Viewer"].obj() ?: throw IOException("AniList didn't say who signed in.")
        return Viewer(viewer["id"].int() ?: 0, viewer["name"].string() ?: "", viewer["avatar", "medium"].string())
    }

    /** One title on someone's AniList list. */
    @kotlinx.serialization.Serializable
    data class ListEntry(
        val mediaID: Int,
        /** CURRENT, PLANNING, COMPLETED, DROPPED, PAUSED, REPEATING. */
        val status: String,
        val progress: Int = 0,
        /** 0–100, whatever scale the account shows scores in. */
        val score: Int = 0,
        val item: MediaItem,
    )

    /** Every anime on an account's list. */
    suspend fun list(token: String, userID: Int): List<ListEntry> {
        val query = "query (\$user: Int) { MediaListCollection(userId: \$user, type: ANIME) { lists { entries { mediaId status progress " +
            "score(format: POINT_100) media { $MEDIA_FIELDS } } } } }"
        return entries(post(query, buildJsonObject { put("user", userID) }, token))
    }

    fun entries(json: JsonElement): List<ListEntry> =
        json["data", "MediaListCollection", "lists"].objects().flatMap { it["entries"].objects() }.mapNotNull { entry ->
            val media = entry["media"].obj() ?: return@mapNotNull null
            val item = item(media) ?: return@mapNotNull null
            ListEntry(entry["mediaId"].int() ?: return@mapNotNull null, entry["status"].string() ?: "PLANNING",
                entry["progress"].int() ?: 0, entry["score"].double()?.toInt() ?: 0, item)
        }.distinctBy { it.mediaID }

    /** Saves a title's place on the list; only the fields given change. */
    suspend fun save(token: String, mediaID: Int, status: String? = null, progress: Int? = null, score: Int? = null) {
        val query = "mutation (\$id: Int, \$status: MediaListStatus, \$progress: Int, \$score: Int) { " +
            "SaveMediaListEntry(mediaId: \$id, status: \$status, progress: \$progress, scoreRaw: \$score) { id status progress } }"
        post(query, buildJsonObject {
            put("id", mediaID)
            status?.let { put("status", it) }
            progress?.let { put("progress", it) }
            score?.let { put("score", it) }
        }, token)
    }

    /**
     * Keeps requests inside AniList's limit, read from its own headers rather than hard-coded: the
     * limit was 90 a minute and is 30 today. When none are left, or after a 429, requests wait for
     * the reset.
     */
    class RateLimiter(private val clock: () -> Instant = { now() }, private val sleep: suspend (Long) -> Unit = { delay(it) }) {
        private val mutex = Mutex()
        @Volatile var remaining: Int? = null; private set
        @Volatile var resumeAt: Instant? = null; private set

        suspend fun awaitTurn() = mutex.withLock {
            val until = resumeAt ?: return@withLock
            val wait = until.toEpochMilli() - clock().toEpochMilli()
            if (wait > 0) sleep(wait)
            resumeAt = null
        }

        /** What a response said: its status, and the limit headers when present. */
        fun record(status: Int, remaining: Int?, resetEpochSeconds: Long?, retryAfterSeconds: Long?) {
            if (remaining != null) this.remaining = remaining
            val reset = resetEpochSeconds?.let(Instant::ofEpochSecond)
            resumeAt = when {
                status == 429 -> retryAfterSeconds?.let { clock().plusSeconds(it) } ?: reset ?: clock().plusSeconds(60)
                remaining != null && remaining <= 0 -> reset ?: clock().plusSeconds(60)
                else -> null
            }
        }
    }
}
