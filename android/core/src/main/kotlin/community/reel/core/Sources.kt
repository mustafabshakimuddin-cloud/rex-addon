package community.reel.core

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import okhttp3.Request
import java.io.IOException

@Serializable
enum class DebridService(val raw: String, val title: String) {
    @SerialName("none") NONE("none", "None"),
    @SerialName("realdebrid") REALDEBRID("realdebrid", "Real-Debrid"),
    @SerialName("alldebrid") ALLDEBRID("alldebrid", "AllDebrid"),
    @SerialName("premiumize") PREMIUMIZE("premiumize", "Premiumize"),
    @SerialName("torbox") TORBOX("torbox", "TorBox"),
    @SerialName("debridlink") DEBRIDLINK("debridlink", "Debrid-Link"),
    @SerialName("easydebrid") EASYDEBRID("easydebrid", "EasyDebrid"),
    @SerialName("offcloud") OFFCLOUD("offcloud", "Offcloud"),
    @SerialName("putio") PUTIO("putio", "Put.io");

    /** The account page, to renew a plan. */
    val accountPage: String?
        get() = when (this) {
            NONE -> null
            REALDEBRID -> "https://real-debrid.com/premium"
            ALLDEBRID -> "https://alldebrid.com/offer/"
            PREMIUMIZE -> "https://www.premiumize.me/premium"
            TORBOX -> "https://torbox.app/pricing"
            DEBRIDLINK -> "https://debrid-link.com/premium"
            else -> keyPage
        }

    /** Where the user finds their API key. */
    val keyPage: String?
        get() = when (this) {
            NONE -> null
            REALDEBRID -> "https://real-debrid.com/apitoken"
            ALLDEBRID -> "https://alldebrid.com/apikeys"
            PREMIUMIZE -> "https://www.premiumize.me/account"
            TORBOX -> "https://torbox.app/settings"
            DEBRIDLINK -> "https://debrid-link.com/webapp/apikey"
            EASYDEBRID -> "https://paradise-cloud.com/products/easydebrid"
            OFFCLOUD -> "https://offcloud.com/#/account"
            PUTIO -> "https://app.put.io/oauth"
        }

    /** Reel adds releases to the account and watches them download itself. */
    val canFetch: Boolean get() = this in setOf(REALDEBRID, TORBOX, ALLDEBRID, PREMIUMIZE)

    /** The service answers whether it has a release cached; Real-Debrid and AllDebrid no longer do. */
    val canCheckCache: Boolean get() = this == TORBOX || this == PREMIUMIZE

    companion object {
        fun of(raw: String?): DebridService? = entries.firstOrNull { it.raw == raw }
    }
}

/** One debrid account: the service and the API key you made for it there. */
@Serializable
data class DebridLink(val service: DebridService, val key: String = "") {
    val isSet: Boolean get() = service != DebridService.NONE && key.isNotBlank()
    /** Identifies the account in memory caches without holding the key. Never stored. */
    val fingerprint: String get() = "${service.raw}:${key.trim().hashCode()}"
}

/**
 * Reel's own rules for which releases are listed, applied to every addon's results alike. Addons
 * have their own options on their configure pages; these work whichever addons you use.
 */
data class SourceRules(
    val excludedQualities: List<String> = emptyList(),
    val maxSizeGB: Int = 0,
    /** Only releases a debrid service has ready to stream. Off: Reel fetches the others first. */
    val cachedOnly: Boolean = true,
    /** Releases with fewer seeders are hidden (uncached releases only). */
    val minSeeders: Int = 0,
) {
    companion object {
        val qualityOptions = listOf("4k", "1080p", "720p", "480p", "scr", "cam", "unknown", "dolbyvision", "hdrall", "threed")
    }
}

object StreamResolver {
    /**
     * An addon's playback links (Torrentio's `/resolve/`, Comet's `/playback/`) make the debrid
     * service prepare the file, then redirect to it. Follow that one redirect here so the player
     * gets the final address, and turn the addons' "error videos" into readable errors. Only the
     * headers are read.
     */
    suspend fun resolve(source: StreamSource): String {
        val url = source.url ?: throw ResolveException(ResolveError.NotCached)
        if (!source.needsResolve) return url
        val request = Request.Builder().url(HTTP.parse(url)).header("User-Agent", HTTP.userAgent).build()
        val response = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { HTTP.noRedirects.newCall(request).await() }
        response.use { response ->
            val location = response.header("Location")
            if (location != null) {
                val target = runCatching { java.net.URI(url).resolve(location).toString() }.getOrNull() ?: location
                ResolveError.fromErrorVideo(target)?.let { throw ResolveException(it) }
                return target
            }
            if (response.isSuccessful) return url
            throw ResolveException(ResolveError.Unexpected("HTTP ${response.code}"))
        }
    }
}

sealed class ResolveError {
    data object AccessDenied : ResolveError()
    data object Downloading : ResolveError()
    data object Infringement : ResolveError()
    data object TooBig : ResolveError()
    data object Archive : ResolveError()
    data object NotCached : ResolveError()
    data object Limit : ResolveError()
    data class Unexpected(val detail: String) : ResolveError()

    val description: String
        get() = when (this) {
            AccessDenied -> "Your debrid service refused the API key. Check it in Settings."
            Downloading -> "This release isn't cached yet. Your debrid service is downloading it; try another source or come back later."
            Infringement -> "Your debrid service removed this file. Try another source."
            TooBig -> "This file is too big for your debrid service. Try a smaller source."
            Archive -> "This release is packed in an archive that can't be streamed. Try another source."
            NotCached -> "This source needs a debrid service. Add one in Settings."
            Limit -> "Your debrid service's limit was reached. Try again later."
            is Unexpected -> "Couldn't prepare this source ($detail)."
        }

    companion object {
        fun fromErrorVideo(url: String): ResolveError? {
            val uri = runCatching { java.net.URI(url) }.getOrNull() ?: return null
            val path = uri.path ?: return null
            // Addons that follow Torrentio's convention send an explanatory clip under /videos/.
            if (!path.contains("/videos/")) return null
            val name = path.substringAfterLast('/').substringBeforeLast('.')
            val known = listOf("failed_", "downloading").any { name.startsWith(it) } || name.contains("limit")
            if (!known) return null
            return when {
                name.startsWith("failed_access") -> AccessDenied
                name.startsWith("downloading") -> Downloading
                name.startsWith("failed_infringement") -> Infringement
                name.startsWith("failed_too_big") -> TooBig
                name.startsWith("failed_rar") -> Archive
                name.contains("limit") -> Limit
                else -> Unexpected(name.replace("_", " "))
            }
        }
    }
}

class ResolveException(val error: ResolveError) : IOException(error.description)

/** The service an addon's tag names: "RD+" and "[RD⚡]" are Real-Debrid, "TB+" TorBox, and so on. */
fun DebridService.Companion.fromTag(tag: String?): DebridService? {
    val letters = tag?.trim()?.takeWhile { it.isLetter() }?.uppercase() ?: return null
    return when (letters) {
        "RD" -> DebridService.REALDEBRID
        "AD" -> DebridService.ALLDEBRID
        "PM" -> DebridService.PREMIUMIZE
        "TB" -> DebridService.TORBOX
        "DL" -> DebridService.DEBRIDLINK
        "ED" -> DebridService.EASYDEBRID
        "OC" -> DebridService.OFFCLOUD
        "PO", "PIO", "PUTIO" -> DebridService.PUTIO
        else -> null
    }
}

/**
 * Which torrents each debrid service had ready, as seen on this device: a release that played at
 * once, or that an addon marked ready and that then resolved. Real-Debrid and AllDebrid won't say
 * what they have, so this is how a bare torrent can still show as ready there. Kept for two weeks
 * (services drop files nobody plays), and forgotten as soon as a remembered one turns out not to be.
 */
object ReadyMemory {
    private const val KEY = "debrid.ready"
    private const val LIMIT = 3000
    private val lifetime: java.time.Duration = java.time.Duration.ofDays(14)

    @Synchronized private fun load(): MutableMap<String, Long> = Platform.defaults.string(KEY)?.let { text ->
        runCatching { ReelJson.decodeFromString<Map<String, Long>>(text).toMutableMap() }.getOrNull()
    } ?: mutableMapOf()

    @Synchronized private fun save(map: Map<String, Long>) {
        val kept = map.entries.sortedByDescending { it.value }.take(LIMIT).associate { it.key to it.value }
        Platform.defaults.putString(KEY, ReelJson.encodeToString(kept))
    }

    private fun key(hash: String, service: DebridService) = "${hash.lowercase()}|${service.raw}"

    @Synchronized fun note(hash: String, service: DebridService) {
        val map = load()
        map[key(hash, service)] = now().epochSecond
        save(map)
    }

    @Synchronized fun forget(hash: String, service: DebridService) {
        val map = load()
        if (map.remove(key(hash, service)) != null) save(map)
    }

    /** Every remembered torrent and the services that had it, read once for a whole search. */
    @Synchronized fun snapshot(): Map<String, Set<DebridService>> {
        val oldest = now().minus(lifetime).epochSecond
        return load().filterValues { it >= oldest }.keys.mapNotNull { entry ->
            val (hash, raw) = entry.split('|').takeIf { it.size == 2 } ?: return@mapNotNull null
            DebridService.entries.firstOrNull { it.raw == raw }?.let { hash to it }
        }.groupBy({ it.first }, { it.second }).mapValues { it.value.toSet() }
    }
}

/**
 * Torrents a debrid account is still downloading for Reel, as seen on this device. An addon can list
 * such a torrent as ready (Torrentio's "RD+") the moment it's in the account, though nothing plays
 * until it's finished; while it downloads it shows as downloading, and playing it watches that
 * download. Kept a day at most, and cleared once it's ready, fails or is removed.
 */
/**
 * Releases you chose to have downloaded, as seen on this device: one you sent to a debrid service
 * with its button, or picked from the list when it wasn't ready yet. Once one is ready, it goes
 * ahead of the other ready releases. Kept two months.
 */
object ChosenReleases {
    private const val KEY = "debrid.chosen"
    private const val LIMIT = 500
    private val lifetime: java.time.Duration = java.time.Duration.ofDays(60)

    @Synchronized private fun load(): MutableMap<String, Long> = Platform.defaults.string(KEY)?.let { text ->
        runCatching { ReelJson.decodeFromString<Map<String, Long>>(text).toMutableMap() }.getOrNull()
    } ?: mutableMapOf()

    @Synchronized fun note(hash: String, at: java.time.Instant = now()) {
        val map = load()
        map[hash.lowercase()] = at.epochSecond
        val kept = map.entries.sortedByDescending { it.value }.take(LIMIT).associate { it.key to it.value }
        Platform.defaults.putString(KEY, ReelJson.encodeToString(kept))
    }

    /** Every chosen torrent still remembered, read once for a whole ranking. */
    @Synchronized fun snapshot(at: java.time.Instant = now()): Set<String> {
        val oldest = at.minus(lifetime).epochSecond
        return load().filterValues { it >= oldest }.keys
    }
}

/**
 * Season packs you've played from, by torrent: the next episode of that show comes from the same
 * pack first, whichever way you start it, since the service already has it. Kept two months.
 */
object PlayedPacks {
    private const val KEY = "debrid.playedPacks"
    private const val LIMIT = 300
    private val lifetime: java.time.Duration = java.time.Duration.ofDays(60)

    @Synchronized private fun load(): MutableMap<String, Long> = Platform.defaults.string(KEY)?.let { text ->
        runCatching { ReelJson.decodeFromString<Map<String, Long>>(text).toMutableMap() }.getOrNull()
    } ?: mutableMapOf()

    @Synchronized fun note(hash: String, at: java.time.Instant = now()) {
        val map = load()
        map[hash.lowercase()] = at.epochSecond
        val kept = map.entries.sortedByDescending { it.value }.take(LIMIT).associate { it.key to it.value }
        Platform.defaults.putString(KEY, ReelJson.encodeToString(kept))
    }

    @Synchronized fun snapshot(at: java.time.Instant = now()): Set<String> {
        val oldest = at.minus(lifetime).epochSecond
        return load().filterValues { it >= oldest }.keys
    }
}

object DownloadingMemory {
    private const val KEY = "debrid.downloading"
    private const val LIMIT = 200
    private val lifetime: java.time.Duration = java.time.Duration.ofDays(1)

    @Synchronized private fun load(): MutableMap<String, Long> = Platform.defaults.string(KEY)?.let { text ->
        runCatching { ReelJson.decodeFromString<Map<String, Long>>(text).toMutableMap() }.getOrNull()
    } ?: mutableMapOf()

    @Synchronized private fun save(map: Map<String, Long>) {
        val kept = map.entries.sortedByDescending { it.value }.take(LIMIT).associate { it.key to it.value }
        Platform.defaults.putString(KEY, ReelJson.encodeToString(kept))
    }

    private fun key(hash: String, service: DebridService) = "${hash.lowercase()}|${service.raw}"

    @Synchronized fun note(hash: String, service: DebridService, at: java.time.Instant = now()) {
        val map = load()
        map[key(hash, service)] = at.epochSecond
        save(map)
    }

    @Synchronized fun clear(hash: String, service: DebridService) {
        val map = load()
        if (map.remove(key(hash, service)) != null) save(map)
    }

    /** Every torrent still downloading and the services downloading it. */
    @Synchronized fun snapshot(at: java.time.Instant = now()): Map<String, Set<DebridService>> {
        val oldest = at.minus(lifetime).epochSecond
        return load().filterValues { it >= oldest }.keys.mapNotNull { entry ->
            val (hash, raw) = entry.split('|').takeIf { it.size == 2 } ?: return@mapNotNull null
            DebridService.entries.firstOrNull { it.raw == raw }?.let { hash to it }
        }.groupBy({ it.first }, { it.second }).mapValues { it.value.toSet() }
    }

    /** Releases still downloading on a service lose its "ready" mark there and say they're downloading. */
    fun mark(sources: List<StreamSource>, downloading: Map<String, Set<DebridService>> = snapshot()): List<StreamSource> {
        if (downloading.isEmpty()) return sources
        return sources.map { source ->
            val services = source.infoHash?.lowercase()?.let { downloading[it] }
            if (services.isNullOrEmpty()) return@map source
            val readyOn = source.cachedOn.filter { it !in services }
            // The addon's own "ready" for that service, or a bare torrent ready nowhere else now.
            val tagged = DebridService.fromTag(source.debridTag)
            val notReady = source.cached && (if (tagged != null) tagged in services else readyOn.isEmpty())
            source.copy(downloadingOn = services.sortedBy { it.raw }, cachedOn = readyOn, cached = source.cached && !notReady)
        }
    }
}

/**
 * Releases a debrid service refused to serve, as seen on this device: Real-Debrid answers
 * "infringing file" for a torrent taken down after a copyright claim. Reel doesn't try to get
 * around that; it leaves the release out of lists for that service and moves on. Kept for a month.
 */
object RefusedReleases {
    private const val KEY = "debrid.refused"
    private const val LIMIT = 2000
    private val lifetime: java.time.Duration = java.time.Duration.ofDays(30)

    private fun load(): MutableMap<String, Long> = Platform.defaults.string(KEY)?.let { text ->
        runCatching { ReelJson.decodeFromString<Map<String, Long>>(text).toMutableMap() }.getOrNull()
    } ?: mutableMapOf()

    private fun key(hash: String, service: DebridService) = "${hash.lowercase()}|${service.raw}"

    @Synchronized fun note(hash: String, service: DebridService) {
        val map = load()
        map[key(hash, service)] = now().epochSecond
        val kept = map.entries.sortedByDescending { it.value }.take(LIMIT).associate { it.key to it.value }
        Platform.defaults.putString(KEY, ReelJson.encodeToString(kept))
    }

    /** Every refused torrent and the services that refused it, read once for a whole list. */
    @Synchronized fun snapshot(): Map<String, Set<DebridService>> {
        val oldest = now().minus(lifetime).epochSecond
        return load().filterValues { it >= oldest }.keys.mapNotNull { entry ->
            val (hash, raw) = entry.split('|').takeIf { it.size == 2 } ?: return@mapNotNull null
            DebridService.entries.firstOrNull { it.raw == raw }?.let { hash to it }
        }.groupBy({ it.first }, { it.second }).mapValues { it.value.toSet() }
    }

    /** The services that could play this source: any that can fetch for a bare torrent, else the one its link names. */
    fun services(source: StreamSource, fetchServices: List<DebridService>): List<DebridService> =
        if (source.isBareTorrent) fetchServices else listOfNotNull(DebridService.fromTag(source.debridTag))

    /** Leaves out releases that every service able to play them has refused. */
    fun filter(sources: List<StreamSource>, fetchServices: List<DebridService>, refused: Map<String, Set<DebridService>> = snapshot()): List<StreamSource> {
        if (refused.isEmpty()) return sources
        return sources.filter { source ->
            val gone = source.infoHash?.lowercase()?.let { refused[it] } ?: return@filter true
            val able = services(source, fetchServices)
            able.isEmpty() || !able.all { it in gone }
        }
    }
}

/**
 * Apple's public sample stream: real footage in Dolby Vision (profile 5) and HDR10, with Dolby
 * Atmos, for checking how HDR looks in the player on this screen. Settings → Player plays it.
 */
object HDRTest {
    const val URL = "https://devstreaming-cdn.apple.com/videos/streaming/examples/adv_dv_atmos/main.m3u8"
    const val TITLE = "HDR test video"
}

/**
 * How far ahead the player loads. The player's own default is about 50 seconds, which a large,
 * high-bitrate file drains in a brief slowdown of the debrid service or the network, so playback
 * paused to refill in short, frequent bursts. Up to 10 minutes now, held in memory, so the size is
 * capped too: a third of what the app may use, and never more than 400 MB.
 */
object BufferPlan {
    const val MAX_AHEAD_MS = 10 * 60 * 1000
    const val MIN_AHEAD_MS = 30_000
    const val START_MS = 2_500
    const val RESTART_MS = 5_000
    private const val CAP_BYTES = 400L shl 20
    private const val FLOOR_BYTES = 32L shl 20

    /** The most it holds in memory, from the most memory the app may use. */
    fun bytes(maxMemory: Long = Runtime.getRuntime().maxMemory()): Int =
        (maxMemory / 3).coerceIn(FLOOR_BYTES, CAP_BYTES).toInt()
}
