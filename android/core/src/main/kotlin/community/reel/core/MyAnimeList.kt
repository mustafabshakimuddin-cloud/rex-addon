package community.reel.core

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import okhttp3.Request
import java.io.IOException
import java.net.URLEncoder
import java.security.SecureRandom
import java.time.Instant

/**
 * MyAnimeList's API v2. Sign-in is OAuth with PKCE on MAL's own page (the registered client has no
 * secret; MAL allows only the `plain` challenge), coming back to `reel://mal?code=…`. Tokens last
 * a month and are refreshed.
 */
object MyAnimeList {
    /** Your own registered client (Settings): type "other", redirect `reel://mal`. Reel ships none. */
    val clientID: String get() = ServiceKeys.malClientID
    const val REDIRECT = "reel://mal"
    @Volatile var authBase = "https://myanimelist.net/v1/oauth2"
    @Volatile var apiBase = "https://api.myanimelist.net/v2"
    private const val PENDING_KEY = "mal.pendingSignIn"
    private const val VERIFIER_CHARACTERS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"

    /** A sign-in under way: kept until MAL sends the browser back, which may be after the app was closed. */
    @Serializable data class PendingSignIn(val verifier: String, val state: String)

    /** Starts a sign-in: the page to open. */
    fun startSignIn(random: java.util.Random = SecureRandom()): String {
        if (clientID.isEmpty()) throw IOException("Enter your MyAnimeList client ID first.")
        fun token(length: Int) = (1..length).map { VERIFIER_CHARACTERS[random.nextInt(VERIFIER_CHARACTERS.length)] }.joinToString("")
        val pending = PendingSignIn(token(96), token(24))
        Platform.defaults.putString(PENDING_KEY, ReelJson.encodeToString(pending))
        return authorizeURL(pending)
    }

    fun authorizeURL(pending: PendingSignIn): String =
        "$authBase/authorize?response_type=code&client_id=${form(clientID)}&code_challenge=${pending.verifier}&code_challenge_method=plain" +
            "&state=${pending.state}&redirect_uri=${form(REDIRECT)}"

    /** The code and state in the address MAL sent back, or `null` when it carries none (a refusal). */
    fun code(redirect: String): Pair<String, String?>? {
        val query = redirect.substringAfter('?', "").substringBefore('#')
        val values = query.split('&').mapNotNull { part ->
            val pieces = part.split('=', limit = 2)
            if (pieces.size != 2) null else pieces[0] to java.net.URLDecoder.decode(pieces[1], "UTF-8")
        }.toMap()
        return values["code"]?.takeIf { it.isNotBlank() }?.let { it to values["state"] }
    }

    /** Finishes a sign-in from the address MAL sent back. */
    suspend fun finishSignIn(redirect: String): TrackerToken {
        val pending = Platform.defaults.string(PENDING_KEY)?.let { runCatching { ReelJson.decodeFromString<PendingSignIn>(it) }.getOrNull() }
            ?: throw IOException("That MyAnimeList sign-in has ended. Connect again.")
        val (code, state) = code(redirect) ?: throw IOException("MyAnimeList didn't sign you in. Try again.")
        if (state != pending.state) throw IOException("That MyAnimeList sign-in has ended. Connect again.")
        Platform.defaults.remove(PENDING_KEY)
        return tokenRequest("grant_type=authorization_code&code=${form(code)}&code_verifier=${pending.verifier}&redirect_uri=${form(REDIRECT)}")
            ?: throw IOException("MyAnimeList didn't accept the sign-in. Try again.")
    }

    suspend fun refresh(token: TrackerToken): TrackerToken? {
        val refresh = token.refreshToken ?: return null
        return tokenRequest("grant_type=refresh_token&refresh_token=${form(refresh)}") ?: throw TrackerSignedOut(Tracker.MAL)
    }

    private suspend fun tokenRequest(body: String): TrackerToken? {
        val request = Request.Builder().url(HTTP.parse("$authBase/token"))
            .post(formBody("client_id=${form(clientID)}&$body")).header("Accept", "application/json").build()
        val answer = HTTP.send(request)
        if (answer.status == 400 || answer.status == 401) return null
        if (!answer.ok) throw HttpStatusException(answer.status, authBase)
        return token(parseJson(answer.body))
    }

    /** A token answer: an access token, its lifetime (31 days today) and a refresh token. */
    fun token(json: JsonElement?, at: Instant = now()): TrackerToken? {
        val access = json["access_token"].string()?.takeIf { it.isNotBlank() } ?: return null
        val seconds = json["expires_in"].int()?.toLong() ?: 2_678_400
        return TrackerToken(access, at.plusSeconds(seconds), json["refresh_token"].string())
    }

    private fun form(text: String) = URLEncoder.encode(text, "UTF-8")

    private suspend fun call(request: Request.Builder): JsonElement? {
        val answer = HTTP.send(request.header("Accept", "application/json").build())
        if (answer.status == 401) throw TrackerSignedOut(Tracker.MAL)
        if (!answer.ok) throw HttpStatusException(answer.status, apiBase)
        return parseJson(answer.body)
    }

    suspend fun viewer(token: String): TrackerViewer {
        val json = call(Request.Builder().url(HTTP.parse("$apiBase/users/@me?fields=id,name,picture")).header("Authorization", "Bearer $token"))
        return TrackerViewer(json["id"].int() ?: throw IOException("MyAnimeList didn't say who signed in."), json["name"].string() ?: "",
            json["picture"].string())
    }

    /** One row of a MAL list, before it is matched to a title. */
    data class LibraryRow(val malID: Int, val status: String, val progress: Int, val score: Int, val title: String?, val poster: String?,
                          val episodes: Int?, val format: String?, val finished: Boolean, val genres: List<String>, val rating: String?)

    private const val LIST_FIELDS = "list_status,num_episodes,status,media_type,genres,rating"

    /** The whole list, 1,000 rows a page, NSFW titles included so the content rules can judge them. */
    suspend fun library(token: String): List<LibraryRow> {
        val rows = mutableListOf<LibraryRow>()
        var next: String? = "$apiBase/users/@me/animelist?fields=$LIST_FIELDS&limit=1000&nsfw=true"
        var pages = 0
        while (next != null && pages < 30) {
            val json = call(Request.Builder().url(HTTP.parse(next)).header("Authorization", "Bearer $token"))
            rows += rows(json)
            next = json["paging", "next"].string()
            pages += 1
        }
        return rows
    }

    fun rows(json: JsonElement?): List<LibraryRow> = json["data"].objects().mapNotNull { row ->
        val node = row["node"]
        val list = row["list_status"]
        LibraryRow(node["id"].int() ?: return@mapNotNull null,
            status(list["status"].string(), list["is_rewatching"].bool() == true), list["num_episodes_watched"].int() ?: 0,
            (list["score"].int() ?: 0) * 10, node["title"].string(),
            node["main_picture", "large"].string() ?: node["main_picture", "medium"].string(),
            node["num_episodes"].int()?.takeIf { it > 0 }, node["media_type"].string(), node["status"].string() == "finished_airing",
            node["genres"].objects().mapNotNull { it["name"].string() }, node["rating"].string())
    }

    /** MAL's statuses in AniList's words, which Reel uses for every service. MAL keeps a rewatch Completed. */
    fun status(mal: String?, rewatching: Boolean = false): String = when {
        rewatching -> "REPEATING"
        mal == "watching" -> "CURRENT"
        mal == "completed" -> "COMPLETED"
        mal == "on_hold" -> "PAUSED"
        mal == "dropped" -> "DROPPED"
        else -> "PLANNING"
    }

    fun malStatus(status: String): String = when (status) {
        "CURRENT" -> "watching"
        "COMPLETED", "REPEATING" -> "completed"
        "PAUSED" -> "on_hold"
        "DROPPED" -> "dropped"
        else -> "plan_to_watch"
    }

    /** The form a change sends: only the fields set. Scores are MAL's 0–10. */
    fun form(status: String?, progress: Int?, score: Int?): String = listOfNotNull(
        status?.let { "status=${malStatus(it)}" },
        status?.let { "is_rewatching=${it == "REPEATING"}" },
        progress?.let { "num_watched_episodes=$it" },
        score?.let { "score=${Math.round(it / 10.0).toInt().coerceIn(0, 10)}" },
    ).joinToString("&")

    suspend fun save(token: String, malID: Int, status: String?, progress: Int?, score: Int?) {
        val body = form(status, progress, score)
        if (body.isEmpty()) return
        call(Request.Builder().url(HTTP.parse("$apiBase/anime/$malID/my_list_status")).header("Authorization", "Bearer $token")
            .patch(formBody(body)))
    }

    /**
     * The list as titles Reel can open: each MAL id is matched to its AniList title through the
     * mapping, and AniList fills in the details. A title with no AniList match is left out.
     */
    suspend fun entries(rows: List<LibraryRow>, lookup: suspend (List<Int>) -> List<MediaItem> = { AniList.media(it) }): List<TrackerEntry> {
        if (AnimeMappingStore.current == null) runCatching { AnimeMappingStore.prepare() }
        val index = AnimeMappingStore.current ?: return emptyList()
        val matched = rows.mapNotNull { row -> index.mal(row.malID)?.anilistID?.let { row to it } }
        val items = runCatching { lookup(matched.map { it.second }) }.getOrDefault(emptyList()).associateBy { AnimeCatalog.anilistID(it) }
        return matched.map { (row, anilist) ->
            val found = items[anilist]
            val labels = ContentLabels(malGenres = row.genres, malRating = row.rating)
            val item = found?.copy(anime = found.anime?.copy(malID = row.malID,
                labels = (found.anime.labels ?: ContentLabels()).copy(malGenres = row.genres, malRating = row.rating)))
                ?: MediaItem("anilist:$anilist", if (row.format == "movie") MediaKind.MOVIE else MediaKind.SERIES, row.title ?: "MyAnimeList ${row.malID}",
                    poster = row.poster, anime = AnimeInfo(anilistID = anilist, malID = row.malID, episodes = row.episodes,
                        status = if (row.finished) "FINISHED" else null, labels = labels))
            TrackerEntry(row.malID, row.status, row.progress, row.score, item)
        }.distinctBy { it.mediaID }
    }
}

object MALAccount : TrackerAccount {
    override val tracker = Tracker.MAL
    override suspend fun viewer(token: String) = MyAnimeList.viewer(token)
    override suspend fun list(token: String, userID: Int) = MyAnimeList.entries(MyAnimeList.library(token))
    override suspend fun save(token: String, userID: Int, mediaID: Int, status: String?, progress: Int?, score: Int?) =
        MyAnimeList.save(token, mediaID, status, progress, score)
    override suspend fun refresh(token: TrackerToken) = MyAnimeList.refresh(token)
}
