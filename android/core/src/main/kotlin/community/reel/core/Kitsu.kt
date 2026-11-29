package community.reel.core

import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import okhttp3.Request
import java.io.IOException
import java.net.URLEncoder
import java.time.Instant

/**
 * Kitsu's API: sign-in with the account's email and password (Kitsu has no web sign-in for apps),
 * then JSON:API reads and writes of the library. `kitsu.io` answers apps directly; `kitsu.app`
 * puts sign-in and writes behind a browser check.
 */
object Kitsu {
    @Volatile var base = "https://kitsu.io/api"
    /** Kitsu's published client for apps. */
    private const val CLIENT_ID = "dd031b32d2f56c990b1425efe6c42ad847e7fe3ab46bf1299f05ecd856bdb7dd"
    private const val CLIENT_SECRET = "54d7307928f63414defd96399fc31ba847961ceaecef3a5fd93144e960c0e151"
    private const val JSON_API = "application/vnd.api+json"

    /** Signs in; the password is sent to Kitsu once and never kept. */
    suspend fun signIn(email: String, password: String): TrackerToken =
        tokenRequest("grant_type=password&username=${form(email.trim())}&password=${form(password)}")
            ?: throw IOException("Kitsu didn't accept that email and password.")

    suspend fun refresh(token: TrackerToken): TrackerToken? {
        val refresh = token.refreshToken ?: return null
        return tokenRequest("grant_type=refresh_token&refresh_token=${form(refresh)}") ?: throw TrackerSignedOut(Tracker.KITSU)
    }

    private suspend fun tokenRequest(body: String): TrackerToken? {
        val request = Request.Builder().url(HTTP.parse("$base/oauth/token"))
            .post(formBody("$body&client_id=$CLIENT_ID&client_secret=$CLIENT_SECRET")).header("Accept", "application/json").build()
        val answer = HTTP.send(request)
        if (answer.status == 400 || answer.status == 401) return null
        checkAnswer(answer)
        return token(parseJson(answer.body))
    }

    /** A token answer: an access token, its lifetime (30 days today) and a refresh token. */
    fun token(json: JsonElement?, at: Instant = now()): TrackerToken? {
        val access = json["access_token"].string()?.takeIf { it.isNotBlank() } ?: return null
        val seconds = json["expires_in"].int()?.toLong() ?: 2_592_000
        return TrackerToken(access, at.plusSeconds(seconds), json["refresh_token"].string())
    }

    private fun form(text: String) = URLEncoder.encode(text, "UTF-8")

    private fun checkAnswer(answer: HttpAnswer) {
        if (answer.ok) return
        if (answer.status == 403 && answer.body.trimStart().startsWith("<")) throw IOException("Kitsu asked for a browser check. Try again later.")
        throw HttpStatusException(answer.status, base)
    }

    private suspend fun get(path: String, token: String): JsonElement {
        val request = Request.Builder().url(HTTP.parse(base + path)).header("Accept", JSON_API).header("Authorization", "Bearer $token").build()
        val answer = HTTP.send(request)
        if (answer.status == 401) throw TrackerSignedOut(Tracker.KITSU)
        checkAnswer(answer)
        return parseJson(answer.body) ?: throw IOException("Kitsu's answer couldn't be read.")
    }

    private suspend fun write(method: String, path: String, body: JsonElement, token: String): JsonElement? {
        val request = Request.Builder().url(HTTP.parse(base + path))
            .method(method, okhttp3.RequestBody.Companion.run { body.toString().toRequestBody(JSON_API.toMediaTypeOrNullCompat()) })
            .header("Accept", JSON_API).header("Authorization", "Bearer $token").build()
        val answer = HTTP.send(request)
        if (answer.status == 401) throw TrackerSignedOut(Tracker.KITSU)
        checkAnswer(answer)
        return parseJson(answer.body)
    }

    /** Who's signed in. Kitsu answers a refused token with nobody rather than an error. */
    suspend fun viewer(token: String): TrackerViewer {
        val user = get("/edge/users?filter%5Bself%5D=true&fields%5Busers%5D=name,avatar", token)["data"].objects().firstOrNull()
            ?: throw TrackerSignedOut(Tracker.KITSU)
        return TrackerViewer(user["id"].int() ?: throw TrackerSignedOut(Tracker.KITSU), user["attributes", "name"].string() ?: "",
            user["attributes", "avatar", "small"].string())
    }

    /** One row of a Kitsu library, before it is matched to a title. */
    data class LibraryRow(val entryID: String, val animeID: Int, val status: String, val progress: Int, val score: Int,
                          val title: String?, val poster: String?, val episodes: Int?, val format: String?, val finished: Boolean, val nsfw: Boolean)

    /** Every anime in a library, 500 rows a page. */
    suspend fun library(token: String, userID: Int): List<LibraryRow> {
        val rows = mutableListOf<LibraryRow>()
        var offset = 0
        while (true) {
            val json = get("/edge/library-entries?filter%5BuserId%5D=$userID&filter%5Bkind%5D=anime&include=anime" +
                "&fields%5Banime%5D=canonicalTitle,episodeCount,status,subtype,nsfw,posterImage" +
                "&page%5Blimit%5D=500&page%5Boffset%5D=$offset", token)
            val page = rows(json)
            rows += page
            if (page.isEmpty() || json["links", "next"].string() == null) break
            offset += 500
            if (offset > 20_000) break
        }
        return rows
    }

    fun rows(json: JsonElement): List<LibraryRow> {
        val anime = json["included"].objects().filter { it["type"].string() == "anime" }.associateBy { it["id"].string() }
        return json["data"].objects().mapNotNull { entry ->
            val animeID = entry["relationships", "anime", "data", "id"].string() ?: return@mapNotNull null
            val info = anime[animeID]
            val attributes = entry["attributes"]
            LibraryRow(entry["id"].string() ?: return@mapNotNull null, animeID.toIntOrNull() ?: return@mapNotNull null,
                status(attributes["status"].string(), attributes["reconsuming"].bool() == true), attributes["progress"].int() ?: 0,
                (attributes["ratingTwenty"].int() ?: 0) * 5, info["attributes", "canonicalTitle"].string(),
                info["attributes", "posterImage", "medium"].string() ?: info["attributes", "posterImage", "original"].string(),
                info["attributes", "episodeCount"].int(), info["attributes", "subtype"].string(),
                info["attributes", "status"].string() == "finished", info["attributes", "nsfw"].bool() == true)
        }
    }

    /** Kitsu's statuses in AniList's words, which Reel uses for every service. */
    fun status(kitsu: String?, reconsuming: Boolean = false): String = when (kitsu) {
        "current" -> if (reconsuming) "REPEATING" else "CURRENT"
        "planned" -> "PLANNING"
        "completed" -> "COMPLETED"
        "on_hold" -> "PAUSED"
        "dropped" -> "DROPPED"
        else -> "PLANNING"
    }

    fun kitsuStatus(status: String): String = when (status) {
        "CURRENT", "REPEATING" -> "current"
        "COMPLETED" -> "completed"
        "PAUSED" -> "on_hold"
        "DROPPED" -> "dropped"
        else -> "planned"
    }

    /** A 0–100 score as Kitsu's 2–20; 0 clears it. */
    fun ratingTwenty(score: Int): Int? = if (score <= 0) null else (Math.round(score / 5.0).toInt()).coerceIn(2, 20)

    /** The attributes a change sets. */
    fun attributes(status: String?, progress: Int?, score: Int?) = buildJsonObject {
        status?.let { put("status", kitsuStatus(it)); put("reconsuming", it == "REPEATING") }
        progress?.let { put("progress", it) }
        score?.let { value -> ratingTwenty(value)?.let { put("ratingTwenty", it) } ?: put("ratingTwenty", JsonNull) }
    }

    suspend fun entryID(token: String, userID: Int, animeID: Int): String? =
        get("/edge/library-entries?filter%5BuserId%5D=$userID&filter%5BanimeId%5D=$animeID&fields%5BlibraryEntries%5D=status", token)["data"]
            .objects().firstOrNull()?.get("id").string()

    suspend fun update(token: String, entryID: String, status: String?, progress: Int?, score: Int?) {
        write("PATCH", "/edge/library-entries/$entryID", buildJsonObject {
            putJsonObject("data") {
                put("type", "libraryEntries")
                put("id", entryID)
                put("attributes", attributes(status, progress, score))
            }
        }, token)
    }

    suspend fun create(token: String, userID: Int, animeID: Int, status: String?, progress: Int?, score: Int?): String? {
        val json = write("POST", "/edge/library-entries", buildJsonObject {
            putJsonObject("data") {
                put("type", "libraryEntries")
                put("attributes", attributes(status ?: "PLANNING", progress, score))
                putJsonObject("relationships") {
                    putJsonObject("user") { putJsonObject("data") { put("type", "users"); put("id", userID.toString()) } }
                    putJsonObject("anime") { putJsonObject("data") { put("type", "anime"); put("id", animeID.toString()) } }
                }
            }
        }, token)
        return json["data", "id"].string()
    }

    /**
     * The library as titles Reel can open: each Kitsu id is matched to its AniList title through
     * the mapping, and AniList fills in the details and content labels. A title with no AniList
     * match is left out.
     */
    suspend fun entries(rows: List<LibraryRow>, lookup: suspend (List<Int>) -> List<MediaItem> = { AniList.media(it) }): List<TrackerEntry> {
        if (AnimeMappingStore.current == null) runCatching { AnimeMappingStore.prepare() }
        val index = AnimeMappingStore.current ?: return emptyList()
        val matched = rows.mapNotNull { row -> index.kitsu(row.animeID)?.anilistID?.let { row to it } }
        val items = runCatching { lookup(matched.map { it.second }) }.getOrDefault(emptyList())
            .associateBy { AnimeCatalog.anilistID(it) }
        return matched.map { (row, anilist) ->
            val found = items[anilist]
            val item = found?.copy(anime = found.anime?.copy(kitsuID = row.animeID))
                ?: MediaItem("anilist:$anilist", if (row.format == "movie") MediaKind.MOVIE else MediaKind.SERIES, row.title ?: "Kitsu ${row.animeID}",
                    poster = row.poster, anime = AnimeInfo(anilistID = anilist, kitsuID = row.animeID, episodes = row.episodes,
                        status = if (row.finished) "FINISHED" else null, labels = ContentLabels(kitsuNSFW = row.nsfw)))
            TrackerEntry(row.animeID, row.status, row.progress, row.score, item)
        }.distinctBy { it.mediaID }
    }
}

/** Kitsu for [TrackerStore]. Library entry ids are remembered from the last list so most saves are one request. */
object KitsuAccount : TrackerAccount {
    override val tracker = Tracker.KITSU
    @Volatile private var entryIDs: Map<Int, String> = emptyMap()

    override suspend fun viewer(token: String) = Kitsu.viewer(token)

    override suspend fun list(token: String, userID: Int): List<TrackerEntry> {
        val rows = Kitsu.library(token, userID)
        entryIDs = rows.associate { it.animeID to it.entryID }
        return Kitsu.entries(rows)
    }

    override suspend fun save(token: String, userID: Int, mediaID: Int, status: String?, progress: Int?, score: Int?) {
        val entryID = entryIDs[mediaID] ?: Kitsu.entryID(token, userID, mediaID)
        if (entryID != null) {
            Kitsu.update(token, entryID, status, progress, score)
        } else {
            Kitsu.create(token, userID, mediaID, status, progress, score)?.let { entryIDs = entryIDs + (mediaID to it) }
        }
    }

    override suspend fun refresh(token: TrackerToken) = Kitsu.refresh(token)
}
