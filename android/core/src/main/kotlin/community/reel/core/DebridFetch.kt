package community.reel.core

import kotlinx.coroutines.delay
import okhttp3.Request
import java.io.IOException
import java.time.Duration
import java.time.Instant

/**
 * Real-Debrid's torrent API, for releases it hasn't cached yet. Real-Debrid hands out no link to a
 * torrent until the files it was asked for have finished downloading, so a release is added, its
 * one needed file selected, and its progress watched until it is ready.
 */
interface DebridTorrents {
    suspend fun torrents(): List<DebridTorrent>
    suspend fun addMagnet(hash: String): String
    suspend fun info(id: String): DebridTorrent
    suspend fun selectFiles(id: String, files: List<Int>)
    suspend fun delete(id: String)
    suspend fun unrestrict(link: String): String
}

data class DebridTorrent(
    val id: String,
    val hash: String,
    val status: String,
    /** 0–100. */
    val progress: Double = 0.0,
    /** Bytes a second. */
    val speed: Long? = null,
    val seeders: Int? = null,
    val files: List<DebridFile> = emptyList(),
    val links: List<String> = emptyList(),
)

/** A file in a torrent. [id] counts from 1 in the torrent's order; [handle] is what the service needs for its link. */
data class DebridFile(val id: Int, val path: String, val bytes: Long, val selected: Boolean, val handle: String? = null)

class DebridError(message: String, val code: Int? = null) : IOException(message) {
    /**
     * The account is the trouble, not the release: a refused key, a full account, a limit. The
     * same release can still be tried on another account.
     */
    val isAccountProblem: Boolean
        get() = code in setOf(401, 403, 429, 8, 9, 21, 34, 36) || message?.contains("limit", ignoreCase = true) == true

    /**
     * Real-Debrid's "infringing file": the release was taken down after a copyright claim, and the
     * service won't serve it on any account. Nothing to retry; the next release is tried.
     */
    val isRefusedFile: Boolean get() = code == REFUSED_CODE || message?.contains("infring", ignoreCase = true) == true

    companion object { const val REFUSED_CODE = 35 }
}

class RealDebridTorrents(private val key: String) : DebridTorrents {
    companion object {
        @Volatile var base = "https://api.real-debrid.com/rest/1.0"

        fun torrent(json: kotlinx.serialization.json.JsonElement?): DebridTorrent? {
            val id = json["id"].string() ?: return null
            return DebridTorrent(
                id = id,
                hash = (json["hash"].string() ?: "").lowercase(),
                status = json["status"].string() ?: "",
                progress = json["progress"].double() ?: 0.0,
                speed = json["speed"].long(),
                seeders = json["seeders"].int(),
                files = json["files"].objects().mapNotNull { file ->
                    val fileID = file["id"].int() ?: return@mapNotNull null
                    DebridFile(fileID, file["path"].string() ?: "", file["bytes"].long() ?: 0, file["selected"].int() == 1 || file["selected"].bool() == true)
                },
                links = json["links"].strings(),
            )
        }
    }

    private fun request(path: String) = Request.Builder().url(HTTP.parse("$base$path")).header("Authorization", "Bearer $key")

    private suspend fun send(request: Request): HttpAnswer {
        val answer = HTTP.send(request)
        if (!answer.ok) {
            val json = parseJson(answer.body)
            val message = json["error"].string()?.replace('_', ' ') ?: "Real-Debrid answered ${answer.status}."
            val code = json["error_code"].int()
            if (code == DebridError.REFUSED_CODE || message.contains("infring", ignoreCase = true)) {
                throw DebridError("Real-Debrid won't serve this release: it was taken down after a copyright claim.", DebridError.REFUSED_CODE)
            }
            throw DebridError(if (answer.status == 401 || answer.status == 403) "Real-Debrid refused the API key ($message)." else "Real-Debrid: $message", code)
        }
        return answer
    }

    override suspend fun torrents(): List<DebridTorrent> =
        parseJson(send(request("/torrents?limit=100").build()).body).objects().mapNotNull { torrent(it) }

    override suspend fun addMagnet(hash: String): String {
        val answer = send(request("/torrents/addMagnet").post(formBody("magnet=" + HTTP.queryValue("magnet:?xt=urn:btih:$hash"))).build())
        return parseJson(answer.body)["id"].string() ?: throw DebridError("Real-Debrid didn't add the release.")
    }

    override suspend fun info(id: String): DebridTorrent =
        torrent(parseJson(send(request("/torrents/info/${HTTP.pathValue(id)}").build()).body)) ?: throw DebridError("Real-Debrid lost the release.")

    override suspend fun selectFiles(id: String, files: List<Int>) {
        send(request("/torrents/selectFiles/${HTTP.pathValue(id)}").post(formBody("files=" + files.joinToString(","))).build())
    }

    override suspend fun delete(id: String) {
        send(request("/torrents/delete/${HTTP.pathValue(id)}").delete().build())
    }

    override suspend fun unrestrict(link: String): String {
        val answer = send(request("/unrestrict/link").post(formBody("link=" + HTTP.queryValue(link))).build())
        return parseJson(answer.body)["download"].string() ?: throw DebridError("Real-Debrid didn't give a link for the file.")
    }
}

/** The torrents Reel added to a debrid account itself: the only ones it ever deletes. */
object AddedTorrents {
    private const val KEY = "debrid.addedTorrents"
    fun all(): Set<String> = (Platform.defaults.strings(KEY) ?: emptyList()).toSet()
    fun add(id: String) = Platform.defaults.putStrings(KEY, (all() + id).toList().takeLast(200))
    fun remove(id: String) = Platform.defaults.putStrings(KEY, (all() - id).toList())
    fun contains(id: String) = id in all()
}

/** One look at a release on its way to playable. */
sealed interface FetchStep {
    data class Waiting(val status: String, val progress: Double = 0.0) : FetchStep
    data class Downloading(val percent: Double, val speed: Long?, val seeders: Int?) : FetchStep
    data class Ready(val url: String) : FetchStep
    data class Failed(val message: String) : FetchStep
}

/**
 * A debrid service's torrent API, as the fetch uses it: find a copy already in the account, add a
 * torrent, look at how it's doing (choosing the episode's file where the service asks), and
 * remove it. Real-Debrid, TorBox, AllDebrid and Premiumize each have one.
 */
interface TorrentFetcher {
    val service: DebridService
    /** A copy of this release already in the account that can be used, or null. */
    suspend fun existing(hash: String, source: StreamSource, episode: Int?): String?
    suspend fun add(hash: String): String
    suspend fun poll(id: String, source: StreamSource, episode: Int?): FetchStep
    suspend fun delete(id: String)
}

/** Real-Debrid: torrents wait for a file choice, and links come out in the order of the chosen files. */
class RealDebridFetcher(private val api: DebridTorrents) : TorrentFetcher {
    override val service = DebridService.REALDEBRID

    override suspend fun existing(hash: String, source: StreamSource, episode: Int?): String? {
        val found = runCatching { api.torrents() }.getOrNull()?.filter { it.hash == hash } ?: return null
        for (torrent in found) {
            val info = runCatching { api.info(torrent.id) }.getOrNull() ?: continue
            if (info.status in DebridFetch.failed) continue
            if (info.status == "waiting_files_selection" || info.status == "magnet_conversion") return info.id
            val file = DebridFetch.pickFile(info.files, source, episode) ?: continue
            if (file.selected) return info.id
        }
        return null
    }

    override suspend fun add(hash: String) = api.addMagnet(hash)

    override suspend fun poll(id: String, source: StreamSource, episode: Int?): FetchStep {
        val info = api.info(id)
        return when (info.status) {
            "waiting_files_selection" -> {
                val file = DebridFetch.pickFile(info.files, source, episode) ?: return FetchStep.Failed("Couldn't find the episode's file in this release.")
                api.selectFiles(id, listOf(file.id))
                FetchStep.Waiting(info.status)
            }
            "downloaded" -> {
                val link = linkFor(info, source, episode) ?: return FetchStep.Failed("Real-Debrid finished but gave no link for the file.")
                FetchStep.Ready(api.unrestrict(link))
            }
            in DebridFetch.failed -> FetchStep.Failed(DebridFetch.failureText(info.status))
            "downloading" -> FetchStep.Downloading(info.progress, info.speed, info.seeders)
            else -> FetchStep.Waiting(info.status, info.progress)
        }
    }

    override suspend fun delete(id: String) = api.delete(id)

    /** The link for the chosen file: Real-Debrid lists links for the selected files, in file order. */
    private fun linkFor(info: DebridTorrent, source: StreamSource, episode: Int?): String? {
        val selected = info.files.filter { it.selected }.sortedBy { it.id }
        val file = DebridFetch.pickFile(selected, source, episode)
        val index = file?.let { selected.indexOf(it) } ?: 0
        return info.links.getOrNull(index) ?: info.links.firstOrNull()
    }
}

/**
 * Watches one release from "add it" to a playable address. [onUpdate] hears every step, for the
 * waiting screen. Fails, and removes the torrent if Reel added it, when the service reports an
 * error or the download makes no progress for [stallAfter]. With [instantOnly], a release that
 * isn't ready within a few seconds wasn't cached: it is taken back off and the fetch fails.
 */
class DebridFetch(
    private val fetcher: TorrentFetcher,
    val source: StreamSource,
    /** The episode's number in the release's own numbering, to find its file in a batch. */
    val episode: Int? = null,
    private val stallAfter: Duration = Duration.ofMinutes(3),
    private val interval: Long = 2_500,
    private val clock: () -> Instant = { now() },
    private val sleep: suspend (Long) -> Unit = { delay(it) },
    private val instantOnly: Boolean = false,
) {
    constructor(
        api: DebridTorrents, source: StreamSource, episode: Int? = null, stallAfter: Duration = Duration.ofMinutes(3),
        interval: Long = 2_500, clock: () -> Instant = { now() }, sleep: suspend (Long) -> Unit = { delay(it) },
    ) : this(RealDebridFetcher(api), source, episode, stallAfter, interval, clock, sleep)

    sealed interface State {
        data object Adding : State
        data class Waiting(val status: String) : State
        data class Downloading(val percent: Double, val speed: Long?, val seeders: Int?) : State
        data class Ready(val url: String) : State
    }

    val service: DebridService get() = fetcher.service

    /** The torrent this fetch uses, once known. */
    var torrentID: String? = null; private set

    /** How the account's torrent is remembered as Reel's: Real-Debrid's ids alone, as before; others by service. */
    private fun mark(id: String) = if (fetcher.service == DebridService.REALDEBRID) id else "${fetcher.service.raw}:$id"

    suspend fun run(onUpdate: (State) -> Unit = {}): String {
        val hash = source.infoHash?.lowercase() ?: throw DebridError("This release has no torrent to fetch.")
        onUpdate(State.Adding)
        val id = fetcher.existing(hash, source, episode) ?: fetcher.add(hash).also { AddedTorrents.add(mark(it)) }
        torrentID = id
        try {
            return watch(id, onUpdate)
        } catch (e: Exception) {
            if (e !is kotlinx.coroutines.CancellationException) forget()
            throw e
        }
    }

    /** Removes the torrent, if Reel added it; never one the user added by hand. */
    suspend fun forget() {
        val id = torrentID ?: return
        if (!AddedTorrents.contains(mark(id))) return
        runCatching { fetcher.delete(id) }
        AddedTorrents.remove(mark(id))
    }

    private suspend fun watch(id: String, onUpdate: (State) -> Unit): String {
        var lastProgress = -1.0
        val started = clock()
        var lastChange = started
        while (true) {
            val progress = when (val step = fetcher.poll(id, source, episode)) {
                is FetchStep.Ready -> {
                    // Ready within moments: the service had it. Remembered for the next search.
                    if (Duration.between(started, clock()) <= INSTANT_WAIT) source.infoHash?.let { ReadyMemory.note(it, fetcher.service) }
                    onUpdate(State.Ready(step.url))
                    return step.url
                }
                is FetchStep.Failed -> throw DebridError(step.message)
                is FetchStep.Downloading -> { onUpdate(State.Downloading(step.percent, step.speed, step.seeders)); step.percent }
                is FetchStep.Waiting -> { onUpdate(State.Waiting(step.status)); step.progress }
            }
            if (instantOnly && Duration.between(started, clock()) >= INSTANT_WAIT) {
                source.infoHash?.let { ReadyMemory.forget(it, fetcher.service) }
                throw DebridError("${fetcher.service.title} doesn't have this release ready.", NOT_CACHED)
            }
            if (progress > lastProgress) {
                lastProgress = progress
                lastChange = clock()
            } else if (Duration.between(lastChange, clock()) >= stallAfter) {
                throw DebridError("That release stalled: no progress for ${stallAfter.toMinutes()} minutes.", STALLED)
            }
            sleep(if (instantOnly) minOf(interval, 1_000) else interval)
        }
    }

    companion object {
        const val STALLED = -1
        const val NOT_CACHED = -2
        /** A cached release is ready within a second or two of being added. */
        val INSTANT_WAIT: Duration = Duration.ofSeconds(8)
        val failed = setOf("magnet_error", "error", "virus", "dead")
        private val videoExtensions = setOf("mkv", "mp4", "avi", "m4v", "ts", "webm", "mov")

        fun failureText(status: String): String = when (status) {
            "magnet_error" -> "Real-Debrid couldn't read this release."
            "virus" -> "Real-Debrid flagged this release."
            "dead" -> "This release has no one sharing it any more."
            else -> "Real-Debrid couldn't fetch this release."
        }

        /**
         * The file a release's episode is in: the file the addon named, then its index (counted
         * from 1 here, from 0 by the addons), then the episode number in a batch's file names,
         * then the largest video.
         */
        fun pickFile(files: List<DebridFile>, source: StreamSource, episode: Int?): DebridFile? {
            val videos = files.filter { it.path.substringAfterLast('.').lowercase() in videoExtensions }.ifEmpty { files }
            fun name(path: String) = path.substringAfterLast('/')
            source.file?.let { wanted -> videos.firstOrNull { name(it.path).equals(name(wanted), ignoreCase = true) }?.let { return it } }
            source.fileIndex?.let { index -> videos.firstOrNull { it.id == index + 1 }?.let { return it } }
            if (episode != null) {
                videos.filter { AnimeRelease.episodeOf(name(it.path)).second == episode }.maxByOrNull { it.bytes }?.let { return it }
            }
            return videos.maxByOrNull { it.bytes }
        }
    }
}
