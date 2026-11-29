package community.reel.core

import kotlinx.coroutines.delay
import okhttp3.Request
import java.io.IOException
import java.time.Duration
import java.time.Instant

/**
 * Real-Debrid's torrent API, for releases it hasn't cached yet. Real-Debrid hands out no link to a
 * torrent until the files it was asked for have finished downloading, so a release that isn't
 * cached is added, its one needed file selected, and its progress watched until it is ready.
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

data class DebridFile(val id: Int, val path: String, val bytes: Long, val selected: Boolean)

class DebridError(message: String, val code: Int? = null) : IOException(message)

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
            throw DebridError(if (answer.status == 401 || answer.status == 403) "Real-Debrid refused the API key ($message)." else "Real-Debrid: $message",
                json["error_code"].int())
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

/** The torrents Reel added to the debrid account itself: the only ones it ever deletes. */
object AddedTorrents {
    private const val KEY = "debrid.addedTorrents"
    fun all(): Set<String> = (Platform.defaults.strings(KEY) ?: emptyList()).toSet()
    fun add(id: String) = Platform.defaults.putStrings(KEY, (all() + id).toList().takeLast(200))
    fun remove(id: String) = Platform.defaults.putStrings(KEY, (all() - id).toList())
    fun contains(id: String) = id in all()
}

/**
 * Watches one release from "add it" to a playable address. [onUpdate] hears every step, for the
 * waiting screen. Fails, and removes the torrent if Reel added it, when Real-Debrid reports an
 * error or the download makes no progress for [stallAfter].
 */
class DebridFetch(
    private val api: DebridTorrents,
    val source: StreamSource,
    /** The episode's number in the release's own numbering, to find its file in a batch. */
    val episode: Int? = null,
    private val stallAfter: Duration = Duration.ofMinutes(3),
    private val interval: Long = 2_500,
    private val clock: () -> Instant = { now() },
    private val sleep: suspend (Long) -> Unit = { delay(it) },
) {
    sealed interface State {
        data object Adding : State
        data class Waiting(val status: String) : State
        data class Downloading(val percent: Double, val speed: Long?, val seeders: Int?) : State
        data class Ready(val url: String) : State
    }

    /** The torrent this fetch uses, once known. */
    var torrentID: String? = null; private set

    suspend fun run(onUpdate: (State) -> Unit = {}): String {
        val hash = source.infoHash?.lowercase() ?: throw DebridError("This release has no torrent to fetch.")
        onUpdate(State.Adding)
        val id = reuse(hash) ?: api.addMagnet(hash).also { AddedTorrents.add(it) }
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
        if (!AddedTorrents.contains(id)) return
        runCatching { api.delete(id) }
        AddedTorrents.remove(id)
    }

    /** The same release already in the account, with this file chosen or still to choose. */
    private suspend fun reuse(hash: String): String? {
        val existing = runCatching { api.torrents() }.getOrNull()?.filter { it.hash == hash } ?: return null
        for (torrent in existing) {
            val info = runCatching { api.info(torrent.id) }.getOrNull() ?: continue
            if (info.status in failed) continue
            if (info.status == "waiting_files_selection" || info.status == "magnet_conversion") return info.id
            val file = pickFile(info.files, source, episode) ?: continue
            if (file.selected) return info.id
        }
        return null
    }

    private suspend fun watch(id: String, onUpdate: (State) -> Unit): String {
        var lastProgress = -1.0
        var lastChange = clock()
        while (true) {
            val info = api.info(id)
            when (info.status) {
                "waiting_files_selection" -> {
                    val file = pickFile(info.files, source, episode) ?: throw DebridError("Couldn't find the episode's file in this release.")
                    api.selectFiles(id, listOf(file.id))
                    onUpdate(State.Waiting(info.status))
                }
                "downloaded" -> {
                    val link = linkFor(info) ?: throw DebridError("Real-Debrid finished but gave no link for the file.")
                    val url = api.unrestrict(link)
                    onUpdate(State.Ready(url))
                    return url
                }
                in failed -> throw DebridError(failureText(info.status))
                else -> {
                    if (info.status == "downloading") onUpdate(State.Downloading(info.progress, info.speed, info.seeders))
                    else onUpdate(State.Waiting(info.status))
                }
            }
            if (info.progress > lastProgress) {
                lastProgress = info.progress
                lastChange = clock()
            } else if (Duration.between(lastChange, clock()) >= stallAfter) {
                throw DebridError("That release stalled: no progress for ${stallAfter.toMinutes()} minutes.", STALLED)
            }
            sleep(interval)
        }
    }

    /** The link for the chosen file: Real-Debrid lists links for the selected files, in file order. */
    private fun linkFor(info: DebridTorrent): String? {
        val selected = info.files.filter { it.selected }.sortedBy { it.id }
        val file = pickFile(selected, source, episode)
        val index = file?.let { selected.indexOf(it) } ?: 0
        return info.links.getOrNull(index) ?: info.links.firstOrNull()
    }

    companion object {
        const val STALLED = -1
        val failed = setOf("magnet_error", "error", "virus", "dead")
        private val videoExtensions = setOf("mkv", "mp4", "avi", "m4v", "ts", "webm", "mov")

        fun failureText(status: String): String = when (status) {
            "magnet_error" -> "Real-Debrid couldn't read this release."
            "virus" -> "Real-Debrid flagged this release."
            "dead" -> "This release has no one sharing it any more."
            else -> "Real-Debrid couldn't fetch this release."
        }

        /**
         * The file a release's episode is in: the file the addon named, then its index (Real-Debrid
         * numbers files from 1, torrents from 0), then the episode number in a batch's file names,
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
