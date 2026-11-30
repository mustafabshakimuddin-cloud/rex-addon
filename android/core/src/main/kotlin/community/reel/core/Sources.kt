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
