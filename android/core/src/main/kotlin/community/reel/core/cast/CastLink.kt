package community.reel.core.cast

import community.reel.core.Addons
import community.reel.core.AppSettings
import community.reel.core.HTTP
import community.reel.core.HttpStatusException
import community.reel.core.ResolveError
import community.reel.core.ResolveException
import community.reel.core.StreamSource
import community.reel.core.await
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.Request
import java.net.URI
import java.net.URLDecoder

/**
 * Makes sure the address a TV gets is only the video's. Whatever debrid service or addon it came
 * from, it goes through the same two steps: every redirect is followed here on the phone, since the
 * ones on the way can carry the account's key, and the address at the end is searched for every key
 * this phone holds. An address that still has one is never sent.
 */
object CastLink {
    private const val MAX_REDIRECTS = 8
    /** Shorter text turns up in addresses by chance. */
    private const val SHORTEST_SECRET = 8
    private val keyParameters = setOf("apikey", "api_key", "oauth_token", "access_token", "debridapikey", "agent_apikey")
    /** Words addon addresses use between the parts that matter. */
    private val plainSegments = setOf("manifest.json", "stremio", "configure", "addon", "stream")

    fun keyInside() = CastException(CastException.Why.KEY_IN_LINK,
        "This release only plays through a link with your key in it, so it wasn't sent to the TV. Try another release.")

    /** The video's own address, free of every key, or an error that says why it can't be sent. */
    suspend fun forTV(url: String, source: StreamSource, settings: AppSettings, extra: Collection<String> = emptyList()): String {
        val secrets = secrets(settings) + extra
        val final = follow(url)
        if (holdsSecret(final, secrets) || staysOnAddon(final, source, settings)) throw keyInside()
        val host = HTTP.parse(final).host
        if (host == "localhost" || host == "::1" || host.startsWith("127."))
            throw CastException(CastException.Why.REFUSED, "This file is on your phone, so the TV can't open it. Pick a release from the list.")
        return final
    }

    /** Follows every redirect, reading headers only. */
    suspend fun follow(url: String): String = withContext(Dispatchers.IO) {
        var address = url
        repeat(MAX_REDIRECTS) {
            val request = Request.Builder().url(HTTP.parse(address)).header("User-Agent", HTTP.userAgent).header("Accept", "*/*").build()
            val next = HTTP.noRedirects.newCall(request).await().use { response ->
                if (response.code !in 300..399) {
                    if (response.isSuccessful) return@withContext address
                    throw HttpStatusException(response.code, address)
                }
                response.header("Location")?.let { response.request.url.resolve(it)?.toString() }
            } ?: throw ResolveException(ResolveError.Unexpected("a redirect to nowhere"))
            ResolveError.fromErrorVideo(next)?.let { throw ResolveException(it) }
            address = next
        }
        throw ResolveException(ResolveError.Unexpected("too many redirects"))
    }

    /** Every key on this phone that an address could carry, from every account and addon, on or off. */
    fun secrets(settings: AppSettings): Set<String> {
        val found = mutableSetOf<String>()
        settings.debridAccounts.mapTo(found) { it.key.trim() }
        Addons.linkedAccounts(settings.addons.map { it.copy(enabled = true) }).mapTo(found) { it.key.trim() }
        // Whatever an addon's address has been configured with: options, or an account in one piece.
        for (addon in settings.addons) {
            for (segment in segments(addon.base)) {
                found += segment
                val decoded = decode(segment)
                found += decoded
                if (decoded.contains('=')) decoded.split('|').mapTo(found) { it.substringAfter('=') }
            }
        }
        return found.filterTo(mutableSetOf()) { it.length >= SHORTEST_SECRET }
    }

    /** The parts of an addon's address that look like settings rather than words. */
    private fun segments(base: String): List<String> =
        base.substringAfter("://").split('/').drop(1).filter { segment ->
            segment.length >= 16 && segment.lowercase() !in plainSegments || segment.contains('=') || segment.contains('|')
        }

    /** Whether an address has one of the secrets in it, plainly, percent-encoded or inside base64. */
    fun holdsSecret(url: String, secrets: Collection<String>): Boolean {
        val uri = runCatching { URI(url) }.getOrNull()
        if (uri?.rawUserInfo != null) return true
        val names = (uri?.rawQuery ?: url.substringAfter('?', "")).split('&').map { it.substringBefore('=').lowercase() }
        if (names.any { it in keyParameters }) return true
        val texts = mutableListOf(url, decode(url), decode(decode(url)))
        for (part in url.split('/', '?', '&', '=', '#', '.', ';', ',')) {
            for (text in setOf(part, decode(part))) unpack(text)?.let { texts += it }
        }
        return secrets.any { secret -> secret.length >= SHORTEST_SECRET && texts.any { it.contains(secret, ignoreCase = true) } }
    }

    /**
     * A debrid release that ends on the addon's own server plays through the account the addon
     * holds, even where the address hides the key: it counts as having it.
     */
    private fun staysOnAddon(url: String, source: StreamSource, settings: AppSettings): Boolean {
        val host = runCatching { URI(url).host }.getOrNull()?.lowercase() ?: return false
        val addons = settings.addons.filter { runCatching { URI(it.base).host }.getOrNull()?.lowercase() == host }
        if (addons.isEmpty() && source.addonHost?.lowercase() != host) return false
        return source.debridTag != null || addons.any { segments(it.base).isNotEmpty() }
    }

    private fun decode(text: String): String = runCatching { URLDecoder.decode(text.replace("+", "%2B"), "UTF-8") }.getOrDefault(text)

    private fun unpack(text: String): String? {
        if (text.length < 12) return null
        val normal = text.replace('-', '+').replace('_', '/').trimEnd('=')
        return runCatching { String(java.util.Base64.getDecoder().decode(normal), Charsets.ISO_8859_1) }.getOrNull()
    }
}
