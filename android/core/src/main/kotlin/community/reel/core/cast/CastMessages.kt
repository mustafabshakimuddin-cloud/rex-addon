package community.reel.core.cast

import community.reel.core.AnimeInfo
import community.reel.core.PlaybackTarget
import community.reel.core.ReelJson
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement
import java.io.IOException

/** Why casting stopped, in words for the screen. */
class CastException(val why: Why, message: String) : IOException(message) {
    enum class Why { UNREACHABLE, UNKNOWN_PHONE, WRONG_CODE, REFUSED, OFF, LATER, VERSION, PROTOCOL, KEY_IN_LINK, CLOSED }

    companion object {
        fun protocol() = CastException(Why.PROTOCOL, "The TV and this phone couldn't agree on a safe connection. Update Reel on both and try again.")
        fun closed() = CastException(Why.CLOSED, "The TV closed the connection.")
        fun refused(why: String?) = when (why) {
            "unknown" -> CastException(Why.UNKNOWN_PHONE, "This phone isn't paired with that TV any more. Pair it again.")
            "off" -> CastException(Why.OFF, "Playing from phones is turned off in Reel's settings on that TV.")
            "later" -> CastException(Why.LATER, "The TV isn't taking new phones right now after too many tries. Try again in 10 minutes.")
            "busy" -> CastException(Why.REFUSED, "Another phone is pairing with that TV. Try again in a moment.")
            "version" -> CastException(Why.VERSION, "Reel on the TV and on this phone are too far apart. Update both and try again.")
            else -> protocol()
        }
    }
}

/** What a phone asks the TV to play. There is no debrid key in it, and `CastLink` checked [url]. */
@Serializable
data class CastPlay(
    val id: String,
    val target: PlaybackTarget,
    val url: String,
    val quality: String = "",
    val release: String = "",
    val size: String? = null,
    val fileBytes: Double? = null,
    /** Where to start, in seconds. */
    val at: Double = 0.0,
    /** Languages wanted, best first; empty leaves the file's own choice. */
    val audio: List<String> = emptyList(),
    val subtitles: List<String> = emptyList(),
    val rate: Double = 1.0,
    /** Pick the subtitle track by the rules for anime. */
    val anime: Boolean = false,
    /** For anime: "sub" or "dub". */
    val animeAudio: String? = null,
    /** Start the next episode by itself at the end. */
    val autoNext: Boolean = true,
)

@Serializable
data class CastTrack(val id: String, val label: String, val language: String? = null)

/** What the TV is doing. Only the phone that started the video gets its [videoID] and position. */
@Serializable
data class CastState(
    /** idle, loading, playing, paused, buffering, ended, stopped, failed */
    val status: String = "idle",
    /** Whether the phone reading this started what's playing. */
    val mine: Boolean = true,
    val id: String? = null,
    val videoID: String? = null,
    val title: String? = null,
    val at: Double = 0.0,
    val duration: Double = 0.0,
    val rate: Double = 1.0,
    val audio: List<CastTrack> = emptyList(),
    val subtitles: List<CastTrack> = emptyList(),
    val audioOn: String? = null,
    val subtitleOn: String? = null,
    /** Whether the TV already holds the next episode. */
    val nextReady: Boolean = false,
    val error: String? = null,
) {
    val isActive: Boolean get() = status in setOf("loading", "playing", "paused", "buffering")
}

/** Where a video got to while the phone that sent it was away. */
@Serializable
data class CastSeen(val target: PlaybackTarget, val at: Double, val duration: Double, /** Seconds since 1970. */ val seenAt: Double) {
    val id: String get() = target.videoID
}

/** Everything said between phone and TV. [t] names it; the other fields are those it needs. */
@Serializable
data class CastMessage(
    val t: String,
    val id: String? = null,
    val name: String? = null,
    val version: String? = null,
    val play: CastPlay? = null,
    val url: String? = null,
    val what: String? = null,
    val value: Double? = null,
    val track: String? = null,
    val why: String? = null,
    val state: CastState? = null,
    val seen: List<CastSeen>? = null,
    val got: List<String>? = null,
    // Pairing, one digit at a time.
    val round: Int? = null,
    val commit: String? = null,
    val nonce: String? = null,
) {
    fun encoded(): ByteArray = sorted(ReelJson.encodeToJsonElement(this)).toString().toByteArray(Charsets.UTF_8)

    companion object {
        fun decode(bytes: ByteArray): CastMessage = try {
            ReelJson.decodeFromJsonElement(ReelJson.parseToJsonElement(String(bytes, Charsets.UTF_8)))
        } catch (e: IllegalArgumentException) {
            throw CastException.protocol()
        }

        /** Keys in order, as the iPhone writes them, so both sides sign the same bytes. */
        internal fun sorted(value: JsonElement): JsonElement = when (value) {
            is JsonObject -> JsonObject(value.entries.sortedBy { it.key }.associateTo(LinkedHashMap()) { it.key to sorted(it.value) })
            is JsonArray -> JsonArray(value.map(::sorted))
            else -> value
        }
    }
}

/** The first message each way, before anything is encrypted. It says nothing about what you watch. */
@Serializable
data class CastHello(
    val reel: Int = VERSION,
    /** Phone: pair or connect. */
    val want: String? = null,
    /** TV: whether it goes on, and why not. */
    val ok: Boolean? = null,
    val why: String? = null,
    val id: String? = null,
    val name: String? = null,
    val key: String? = null,
    val nonce: String? = null,
) {
    fun encoded(): ByteArray = CastMessage.sorted(ReelJson.encodeToJsonElement(this)).toString().toByteArray(Charsets.UTF_8)

    companion object {
        const val VERSION = 1
        fun decode(bytes: ByteArray): CastHello = try {
            ReelJson.decodeFromJsonElement(ReelJson.parseToJsonElement(String(bytes, Charsets.UTF_8)))
        } catch (e: IllegalArgumentException) {
            throw CastException.protocol()
        }
    }
}

/**
 * The title as the TV needs it to show and to hand back: names, pictures and ids. Dates and
 * catalogue labels stay on the phone, and so does any picture whose address holds a secret.
 */
fun PlaybackTarget.forTV(secrets: Collection<String>): PlaybackTarget {
    fun picture(url: String?) = url?.takeIf { it.startsWith("http") && !CastLink.holdsSecret(it, secrets) }
    val item = item.copy(
        poster = picture(item.poster), background = picture(item.background), logo = picture(item.logo), overview = null,
        anime = item.anime?.let { AnimeInfo(anilistID = it.anilistID, malID = it.malID, kitsuID = it.kitsuID, imdbID = it.imdbID, format = it.format) },
    )
    return PlaybackTarget(item, episode?.let { it.copy(overview = null, thumbnail = picture(it.thumbnail), released = null) })
}
