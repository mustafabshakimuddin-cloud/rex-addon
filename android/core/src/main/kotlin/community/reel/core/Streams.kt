package community.reel.core

import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import java.io.IOException
import kotlin.math.pow

/** Which episode a release is wanted for: its season, when known, and its number. */
@Serializable
data class WantedEpisode(val season: Int? = null, val episode: Int)

/**
 * One release from a Stremio addon (Torrentio, Comet, MediaFusion…), with the facts its free-text
 * fields carry pulled apart.
 */
@Serializable
data class StreamSource(
    val id: String,
    val addon: String,                 // "Torrentio", "Comet", …
    val addonHost: String? = null,     // the addon's own host: links on it redirect to the file
    val quality: String,               // "4K", "1080p", …
    val tags: List<String> = emptyList(), // "DV", "HDR", "HDR10+", "Atmos", …
    val release: String,               // torrent name
    val file: String? = null,          // file inside a pack, when different
    val size: String? = null,
    val sizeBytes: Double = 0.0,
    val seeders: Int? = null,
    val provider: String? = null,
    val languages: String? = null,
    val debridTag: String? = null,     // "RD+", "RD⚡", "RD download", …
    val cached: Boolean = false,
    val url: String? = null,           // debrid resolve link or direct file
    val infoHash: String? = null,
    val fileIndex: Int? = null,
    val bingeGroup: String? = null,
    /** Debrid services that told Reel they have this release ready (TorBox and Premiumize answer). */
    val cachedOn: List<DebridService> = emptyList(),
    /**
     * A bare torrent whose cache Reel can't ask about (Real-Debrid and AllDebrid don't say). Play
     * adds it to find out, and takes it back off when it isn't ready at once.
     */
    val unchecked: Boolean = false,
    /**
     * The episode wanted from this release, set on the sources found for an episode. In a pack that
     * names no file it picks the file, and keeps two episodes of one pack two separate items.
     */
    val wantedEpisode: WantedEpisode? = null,
    /** Services still downloading this torrent for Reel (see [DownloadingMemory]). */
    val downloadingOn: List<DebridService> = emptyList(),
    /** How many episodes a pack holds, when its source says (an extension that counts its files). */
    val episodeCount: Int? = null,
) {
    val isCached: Boolean get() = cached
    val isPlayable: Boolean get() = url != null
    /** Only a torrent: no link of its own, so a debrid account has to turn it into one. */
    val isBareTorrent: Boolean get() = url == null && infoHash != null
    val qualityRank: Int get() = QUALITY_ORDER.indexOf(quality).let { if (it < 0) QUALITY_ORDER.size else it }

    /** Identifies the same file across addons and sessions: the torrent and the file in it. */
    val fileKey: String
        get() = infoHash?.let { hash ->
            val inside = fileIndex?.toString() ?: file ?: wantedEpisode?.let { "s${it.season ?: 0}e${it.episode}" } ?: ""
            "${hash.lowercase()}:$inside"
        } ?: url ?: id

    /** A torrent of many episodes or seasons: marked a batch by its extension, or named like one. */
    val isPack: Boolean get() = "Batch" in tags || AnimeRelease.isBatch(release)
    /** The size given is the whole pack's: nothing names the episode's file. */
    val sizeIsWholePack: Boolean get() = isPack && file == null && fileIndex == null
    /** SeaDex's (or another index's) pick for the best release of a show. */
    val isIndexBest: Boolean get() = "Best" in tags

    /** How many episodes a pack holds: as its source counted them, or the range its name gives ("(01-28)"). */
    val packEpisodes: Int?
        get() = episodeCount?.takeIf { it > 0 } ?: if (isPack) AnimeRelease.episodeSpan(release) else null

    /**
     * The size of one episode, which is what says how good a file is: the file's own size, or a
     * pack's size shared out over its episodes. Null when a pack doesn't say how many it holds.
     */
    val episodeBytes: Double?
        get() {
            if (sizeBytes <= 0) return null
            if (!sizeIsWholePack) return sizeBytes
            val count = packEpisodes?.takeIf { it > 0 } ?: return null
            return sizeBytes / count
        }

    /** The exact size of the file that plays, when known: never a whole pack's. */
    val fileBytes: Double get() = if (sizeIsWholePack) 0.0 else sizeBytes

    /** This release, as found for an episode (nothing changes for a film). */
    fun forEpisode(episode: Episode?): StreamSource =
        if (episode == null) this else copy(wantedEpisode = WantedEpisode(episode.season, episode.number))

    /** The scene group that made the release ("FLUX" in "Movie.2024.2160p.WEB-DL.DV-FLUX.mkv"). */
    val releaseGroup: String?
        get() {
            val name = Patterns.videoExtensionAtEnd.replace(file ?: release, "")
            val group = Patterns.releaseGroup.find(name)?.groupValues?.getOrNull(1)
            return group?.takeIf { it.isNotEmpty() }?.uppercase()
        }

    val hasDolbyVision: Boolean get() = "DV" in tags
    val hasHDR: Boolean get() = tags.any { it in setOf("HDR", "HDR10", "HDR10+", "DV", "HLG") }

    /**
     * A link on the addon's own host (or a `/resolve/` link) answers with a redirect to
     * the real file; anything else already is the file.
     */
    val needsResolve: Boolean
        get() {
            val url = url ?: return false
            val uri = runCatching { java.net.URI(url) }.getOrNull() ?: return false
            if (uri.path?.contains("/resolve/") == true) return true
            if (addonHost != null && uri.host == addonHost) return true
            return false
        }

    companion object {
        val QUALITY_ORDER = listOf("4K", "1080p", "720p", "480p")
    }
}

/**
 * Reads a Stremio `/stream/` response. Torrentio, Comet, MediaFusion and most other addons share
 * the wire format but each writes its own `name`/`title` text, so the parsing is heuristic and only
 * ever adds facts: a field it cannot read stays empty.
 */
object StremioStreams {
    suspend fun fetch(url: String, addon: String): List<StreamSource> {
        val json = HTTP.getJson(url)
        val host = hostOf(url).ifEmpty { null }
        return json["streams"].objects().mapIndexedNotNull { index, raw -> source(RawStream.from(raw), index, addon, host) }
    }

    data class RawStream(
        var name: String? = null,
        var title: String? = null,
        var description: String? = null,
        var url: String? = null,
        var infoHash: String? = null,
        var fileIdx: Int? = null,
        var filename: String? = null,
        var bingeGroup: String? = null,
        var videoSize: Double? = null,
    ) {
        companion object {
            fun from(json: JsonObject) = RawStream(
                name = json["name"].string(),
                title = json["title"].string(),
                description = json["description"].string(),
                url = json["url"].string(),
                infoHash = json["infoHash"].string(),
                fileIdx = json["fileIdx"].int(),
                filename = json["behaviorHints", "filename"].string(),
                bingeGroup = json["behaviorHints", "bingeGroup"].string(),
                videoSize = json["behaviorHints", "videoSize"].double(),
            )
        }
    }

    private val markers = listOf("👤", "💾", "⚙️", "🔎")
    private fun isStats(line: String) = markers.any { line.contains(it) }

    private fun isDecoration(line: String): Boolean =
        line.startsWith("🇬") || line.startsWith("🌐") || line.codePoints().allMatch { !Character.isLetterOrDigit(it) }

    fun source(raw: RawStream, index: Int, addon: String, addonHost: String?): StreamSource? {
        // Torrentio: name "[RD+] Torrentio\n4k DV | HDR", title "Release\nfile.mkv\n👤 12 💾 4.1 GB ⚙️ YTS\n🇬🇧"
        // Comet:     name "[RD⚡] Comet 2160p", description "Release\n💾 15.3 GB 🔎 Provider"
        val name = raw.name ?: ""
        val text = raw.title ?: raw.description ?: ""
        val nameLines = name.split("\n")
        val head = nameLines.firstOrNull() ?: ""
        val debridTag = Regex("\\[([^\\]]+)\\]").find(head)?.groupValues?.get(1)
        val cached = (debridTag?.endsWith("+") ?: false) || name.contains("⚡") || name.contains("cached", ignoreCase = true)

        val lines = text.split("\n").map { it.trim() }.filter { it.isNotEmpty() }
        val statsIndex = lines.indexOfFirst { isStats(it) }.takeIf { it >= 0 }
        val textLines = (statsIndex?.let { lines.subList(0, it) } ?: lines).filter { !isDecoration(it) }
        // The stats run over the lines that carry their markers; what follows (Torrentio's language
        // flags) is separate, or the provider would read "YTS 🇬🇧 / 🇫🇷".
        val statsLines = statsIndex?.let { start -> lines.drop(start).takeWhile { isStats(it) } } ?: emptyList()
        val stats = statsLines.joinToString(" ")
        val afterStats = statsIndex?.let { lines.drop(it + statsLines.size) } ?: emptyList()

        val release = textLines.firstOrNull() ?: raw.filename ?: "Unknown release"
        val file = if (textLines.size > 1) textLines.last() else raw.filename?.takeIf { it != release }
        val haystack = listOf(name, release, file ?: "", raw.filename ?: "").joinToString(" ")

        val size = Patterns.size.find(stats)?.groupValues?.get(1)
        val sizeBytes = size?.let(::bytes) ?: raw.videoSize ?: 0.0
        val shownSize = size ?: if (sizeBytes > 0) formatBytes(sizeBytes.toLong()) else null
        val provider = (Patterns.providerGear.find(stats) ?: Patterns.providerSearch.find(stats))?.groupValues?.get(1)?.trim()

        return StreamSource(
            id = "$addon-$index-${raw.infoHash ?: raw.url ?: name}",
            addon = addon,
            addonHost = addonHost,
            quality = quality(nameLines, haystack),
            tags = tags(haystack),
            release = release,
            file = file,
            size = shownSize,
            sizeBytes = sizeBytes,
            seeders = Patterns.seeders.find(stats)?.groupValues?.get(1)?.toIntOrNull(),
            provider = provider,
            languages = if (afterStats.isEmpty()) null else afterStats.joinToString(" "),
            debridTag = debridTag,
            cached = cached,
            url = raw.url,
            infoHash = (raw.infoHash ?: raw.url?.let(::hashInPath))?.lowercase(),
            fileIndex = raw.fileIdx,
            bingeGroup = raw.bingeGroup,
        )
    }

    /**
     * The torrent's hash, read from a playback link when the addon sends only the link: Torrentio,
     * Comet and MediaFusion all put the 40-character hash in the path. It tells copies of one file
     * apart across addons, and lets Reel fetch the release on another account.
     */
    fun hashInPath(url: String): String? {
        val path = runCatching { java.net.URI(url).rawPath }.getOrNull() ?: return null
        return path.split('/').firstOrNull { Patterns.infoHash.matches(it) }
    }

    fun quality(nameLines: List<String>, haystack: String): String {
        // Torrentio puts the resolution first on the name's second line.
        if (nameLines.size > 1) {
            val first = nameLines[1].split(' ', '|').firstOrNull { it.isNotEmpty() }
            if (first != null) {
                val token = first.lowercase()
                if (token == "4k") return "4K"
                if (token in listOf("1080p", "720p", "480p")) return token
            }
        }
        // A ".ts" extension is a container, not a telesync.
        val lower = Patterns.videoExtension.replace(haystack.lowercase(), " ")
        if (Patterns.uhd.containsMatchIn(lower)) return "4K"
        for (value in listOf("1080p", "720p", "480p")) if (lower.contains(value)) return value
        if (Patterns.cam.containsMatchIn(lower)) return "CAM"
        return "Other"
    }

    fun tags(haystack: String): List<String> {
        val tags = mutableListOf<String>()
        fun add(tag: String) { if (tag !in tags) tags += tag }
        val lower = haystack.lowercase()
        if (Patterns.dolbyVision.containsMatchIn(lower)) add("DV")
        if (Patterns.hdr10Plus.containsMatchIn(lower)) add("HDR10+") else if (Patterns.hdr.containsMatchIn(lower)) add("HDR")
        if (Patterns.hlg.containsMatchIn(lower)) add("HLG")
        if (lower.contains("atmos")) add("Atmos")
        if (Patterns.remux.containsMatchIn(lower)) add("Remux")
        if (Patterns.hevc.containsMatchIn(lower)) add("HEVC") else if (Patterns.av1.containsMatchIn(lower)) add("AV1")
        if (Patterns.threeD.containsMatchIn(lower)) add("3D")
        return tags
    }

    /**
     * "1.4 GB", "1,5 GB", "1,234.56 MB", "700MiB": a comma before exactly three digits groups
     * thousands, any other is a decimal point; KiB, MiB and GiB are KB, MB and GB.
     */
    fun bytes(size: String): Double {
        val text = size.trim()
        val digits = text.takeWhile { it.isDigit() || it == '.' || it == ',' }
        val number = if (digits.contains('.') || Regex("^\\d{1,3}(,\\d{3})+$").matches(digits)) digits.replace(",", "")
            else digits.replace(",", ".")
        val unit = text.drop(digits.length).trim().uppercase()
        val powers = mapOf('B' to 0, 'K' to 1, 'M' to 2, 'G' to 3, 'T' to 4)
        return (number.toDoubleOrNull() ?: 0.0) * 1024.0.pow(unit.firstOrNull()?.let { powers[it] } ?: 0)
    }
}

/** "4.1 GB": decimal units, as file sizes are shown on Apple and Android alike. */
fun formatBytes(bytes: Long): String {
    if (bytes < 1000) return "$bytes bytes"
    val units = listOf("KB" to 0, "MB" to 1, "GB" to 2, "TB" to 2)
    var value = bytes / 1000.0
    var index = 0
    while (value >= 1000 && index < units.size - 1) { value /= 1000; index++ }
    val (unit, decimals) = units[index]
    var text = java.math.BigDecimal(value).setScale(decimals, java.math.RoundingMode.HALF_UP).stripTrailingZeros().toPlainString()
    if (text.contains('E')) text = value.toLong().toString()
    return "$text $unit"
}

// Addons

/** One list an addon offers to browse ("Trending anime", "Netflix new releases"). */
@Serializable
data class AddonCatalog(val id: String, val type: String, val name: String) {
    val kind: MediaKind? get() = MediaKind.of(type)
}

/**
 * A Stremio addon the user added by its manifest address: its streams are where releases come
 * from, and its catalogues appear in Explore. Reel ships none; every source is one you add.
 */
@Serializable
data class StreamAddon(
    val id: String,
    val name: String = id,
    val base: String,            // manifest address without "/manifest.json"
    val types: List<String> = emptyList(),
    val enabled: Boolean = true,
    /** null for addons saved before catalogues were read: those were stream addons. */
    val providesStreams: Boolean? = null,
    val catalogs: List<AddonCatalog>? = null,
    /** Your debrid keys go to this addon with each search (Torrentio-style addons only; off unless chosen). */
    val useDebrid: Boolean? = null,
) {
    val hasStreams: Boolean get() = providesStreams ?: true
    fun supports(kind: MediaKind) = types.isEmpty() || kind.raw in types

    /** How Reel can hand this addon your debrid key, if it can. */
    val keyStyle: Addons.KeyStyle?
        get() {
            val last = base.trimEnd('/').substringAfterLast('/')
            return when {
                // Torrentio, or a copy, at its plain address: options go in the first path segment
                // (`realdebrid=KEY|…`). An address that already carries options is left as it is.
                id.contains("torrentio", ignoreCase = true) -> if (last.contains('=')) null else Addons.KeyStyle.TORRENTIO
                // Comet keeps its settings as base64 JSON in the path: the service and key are
                // swapped in, everything else set on its configure page stays.
                id.contains("comet", ignoreCase = true) || name.contains("comet", ignoreCase = true) ->
                    if (Addons.cometConfig(last) != null) Addons.KeyStyle.COMET else null
                else -> null
            }
        }

    val takesDebridKey: Boolean get() = keyStyle != null

    /** Whether searches send your keys: chosen, and the addon takes them. */
    val sendsDebridKey: Boolean get() = useDebrid == true && takesDebridKey
}

class AddonException(message: String) : IOException(message) {
    companion object {
        val invalidAddress get() = AddonException("That isn't an addon address. Paste the link that ends in manifest.json.")
        val noStreams get() = AddonException("This addon offers neither streams nor catalogues of films and series.")
    }
}

object Addons {
    /** Fetches the manifest at a pasted address (https://… or stremio://…) and describes the addon. */
    suspend fun install(text: String): StreamAddon {
        var address = text.trim()
        if (address.startsWith("stremio://")) address = "https://" + address.removePrefix("stremio://")
        if (address.endsWith("/")) address = address.dropLast(1)
        if (address.endsWith("/manifest.json")) address = address.dropLast("/manifest.json".length)
        val manifestURL = "$address/manifest.json"
        val uri = runCatching { java.net.URI(manifestURL) }.getOrNull()
        if (uri?.scheme?.startsWith("http") != true || uri.host == null) throw AddonException.invalidAddress
        val manifest = HTTP.getJson(manifestURL).obj() ?: throw AddonException.invalidAddress
        val parsed = Manifest.from(manifest)
        val catalogs = parsed.browsableCatalogs
        if (!parsed.providesStreams && catalogs.isEmpty()) throw AddonException.noStreams
        return StreamAddon(id = parsed.id, name = parsed.name, base = address, types = parsed.streamTypes,
            providesStreams = parsed.providesStreams, catalogs = catalogs)
    }

    /** A page of an addon's catalogue. Only titles with an IMDb id are kept. */
    suspend fun catalog(catalog: AddonCatalog, addon: StreamAddon, page: Int = 0): List<MediaItem> {
        val id = HTTP.pathValue(catalog.id)
        val skip = if (page > 0) "/skip=${page * 100}" else ""
        return Cinemeta.items("${addon.base}/catalog/${catalog.type}/$id$skip.json", catalog.kind ?: MediaKind.MOVIE)
    }

    enum class KeyStyle { TORRENTIO, COMET }

    suspend fun streams(addon: StreamAddon, kind: MediaKind, videoID: String, account: DebridLink? = null, cachedOnly: Boolean = false): List<StreamSource> {
        val base = account?.let { keyedBase(addon, it, cachedOnly) } ?: addon.base
        return StremioStreams.fetch("$base/stream/${kind.raw}/${HTTP.idValue(videoID)}.json", addon = addon.name)
    }

    /** The addon's address with one account's key in it, the way its configure page would put it. */
    fun keyedBase(addon: StreamAddon, account: DebridLink, cachedOnly: Boolean): String {
        val base = addon.base.trimEnd('/')
        return when (addon.keyStyle) {
            KeyStyle.TORRENTIO -> "$base/" + keySegment(account, cachedOnly)
            KeyStyle.COMET -> cometSegment(base.substringAfterLast('/'), account)?.let { base.substringBeforeLast('/') + "/" + it } ?: base
            null -> base
        }
    }

    /**
     * Debrid accounts written into addon addresses on their own configure pages: Torrentio's
     * `realdebrid=KEY|…` options and Comet's settings. Those addons download to these accounts,
     * which may not be the ones set in Reel.
     */
    fun linkedAccounts(addons: List<StreamAddon>): List<DebridLink> {
        val found = mutableListOf<DebridLink>()
        for (addon in addons.filter { it.enabled }) {
            val segment = addon.base.trimEnd('/').substringAfterLast('/')
            val config = cometConfig(segment)
            if (config != null) {
                val service = DebridService.of(config["debridService"].string()?.lowercase())
                val key = config["debridApiKey"].string()
                if (service != null && key != null) found += DebridLink(service, key)
                for (entry in config["debridServices"].objects()) {
                    val each = DebridService.of(entry["service"].string()?.lowercase()) ?: continue
                    found += DebridLink(each, entry["apiKey"].string() ?: continue)
                }
                continue
            }
            val text = runCatching { java.net.URLDecoder.decode(segment, "UTF-8") }.getOrDefault(segment)
            for (option in text.split('|')) {
                val parts = option.split('=', limit = 2)
                if (parts.size != 2) continue
                val service = DebridService.of(parts[0].lowercase())?.takeIf { it != DebridService.NONE } ?: continue
                found += DebridLink(service, parts[1])
            }
        }
        return found.filter { it.isSet }
    }

    /** Comet's settings: base64 JSON with a `debridService` field, or null when the segment isn't that. */
    fun cometConfig(segment: String): kotlinx.serialization.json.JsonObject? {
        if (segment.length < 8) return null
        val text = runCatching { java.net.URLDecoder.decode(segment, "UTF-8") }.getOrDefault(segment)
        val normal = text.replace('-', '+').replace('_', '/').let { it + "=".repeat((4 - it.length % 4) % 4) }
        val decoded = runCatching { String(java.util.Base64.getDecoder().decode(normal), Charsets.UTF_8) }.getOrNull() ?: return null
        return parseJson(decoded).obj()?.takeIf { "debridService" in it }
    }

    /**
     * Comet's settings again, with this account's service and key. Newer Comet reads a list of
     * services, which wins over the single one when set, so that list is set to this account too.
     * Comet decodes plain base64, and the result goes in a path: a `/` in it would split the path,
     * so the JSON is shifted by a leading space until there is none.
     */
    fun cometSegment(segment: String, account: DebridLink): String? {
        val config = cometConfig(segment) ?: return null
        val service = kotlinx.serialization.json.JsonPrimitive(account.service.raw)
        val key = kotlinx.serialization.json.JsonPrimitive(account.key.trim())
        val changes = mutableMapOf<String, kotlinx.serialization.json.JsonElement>("debridService" to service, "debridApiKey" to key)
        if ("debridServices" in config) changes["debridServices"] =
            kotlinx.serialization.json.JsonArray(listOf(kotlinx.serialization.json.JsonObject(mapOf("service" to service, "apiKey" to key))))
        val json = kotlinx.serialization.json.JsonObject(config + changes).toString()
        for (pad in 0..2) {
            val encoded = java.util.Base64.getEncoder().encodeToString((" ".repeat(pad) + json).toByteArray(Charsets.UTF_8))
            if ('/' !in encoded) return encoded
        }
        return null
    }

    /**
     * The options segment a Torrentio-style addon reads, with one account's key: `realdebrid=KEY`,
     * plus `debridoptions=nodownloadlinks` when only ready releases are wanted. `|` is encoded, as
     * the addon's own links do.
     */
    fun keySegment(account: DebridLink, cachedOnly: Boolean): String {
        val key = account.key.trim().filter { it != '|' && it != '=' && it != '/' }
        val parts = listOfNotNull(if (cachedOnly) "debridoptions=nodownloadlinks" else null, "${account.service.raw}=${HTTP.pathValue(key)}")
        return parts.joinToString("%7C")
    }

    internal data class Manifest(
        val id: String,
        val name: String,
        val types: List<String>,
        val resources: List<Pair<String, List<String>?>>,
        val catalogs: List<JsonObject>,
    ) {
        val browsableCatalogs: List<AddonCatalog>
            get() = catalogs.mapNotNull { catalog ->
                val type = catalog["type"].string() ?: return@mapNotNull null
                val id = catalog["id"].string() ?: return@mapNotNull null
                // Listable without typing anything: no required search, genre or skip.
                val browsable = catalog["extra"].objects().none { it["isRequired"].bool() == true } &&
                    catalog["extraRequired"].strings().isEmpty()
                if (!browsable || MediaKind.of(type) == null) null
                else AddonCatalog(id = id, type = type, name = catalog["name"].string() ?: id)
            }

        val providesStreams: Boolean get() = resources.any { it.first == "stream" }
        val streamTypes: List<String> get() = resources.firstOrNull { it.first == "stream" }?.second ?: types

        companion object {
            fun from(json: JsonObject): Manifest {
                val resources = (json["resources"] as? kotlinx.serialization.json.JsonArray)?.mapNotNull { element ->
                    val single = (element as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content
                    if (single != null) single to null
                    else element.obj()?.let { o -> o["name"].string()?.let { it to o["types"].strings().ifEmpty { null } } }
                } ?: emptyList()
                return Manifest(
                    id = json["id"].string() ?: java.util.UUID.randomUUID().toString(),
                    name = json["name"].string() ?: "Addon",
                    types = json["types"].strings(),
                    resources = resources,
                    catalogs = json["catalogs"].objects(),
                )
            }
        }
    }
}

// Finding sources

/** What a source search needs from the settings, copied so it can run off the main thread. */
data class SourceQuery(
    val rules: SourceRules,
    val addons: List<StreamAddon>,
    /** The debrid accounts, in your order: the first that can play or fetch a release is used. */
    val accounts: List<DebridLink> = emptyList(),
    /**
     * Releases no service has cached are listed too, to be fetched, with no seeders included: some
     * sources (SeaDex) can't count seeders and report 0. Your minimum seeders setting still applies.
     */
    val includesUncached: Boolean = false,
    /** Source extensions that are on. They are only asked when an account can fetch what they find. */
    val extensions: List<SourceExtension> = emptyList(),
) {
    val hasDebrid: Boolean get() = accounts.any { it.isSet }
    /** Extensions find torrents only, so they need a debrid service that can fetch one. */
    val canUseExtensions: Boolean get() = accounts.any { it.isSet && it.service.canFetch }
}

class TimeoutError : IOException("The addon took too long to answer.")

class NoAddonsException : IOException("There's nowhere to find releases yet. Add a Stremio addon in Settings → Sources.")

/** How long one addon or extension took to answer in a search, shown under the sources list. */
data class SourceTiming(val source: String, val seconds: Double, val answered: Boolean) {
    companion object {
        /** The same addon asked once per account counts once: by its slowest answer. */
        fun adding(timing: SourceTiming, list: List<SourceTiming>): List<SourceTiming> {
            val index = list.indexOfFirst { it.source == timing.source }
            if (index < 0) return list + timing
            val old = list[index]
            return list.toMutableList().also {
                it[index] = old.copy(seconds = maxOf(old.seconds, timing.seconds), answered = old.answered || timing.answered)
            }
        }
    }
}

object SourceFinder {
    /**
     * Every enabled addon at once, merged. One addon failing or timing out never hides the
     * others' results; only when every one of them fails is that an error. Bare torrents are then
     * checked against the debrid accounts that can say what they have cached.
     *
     * Source extensions are asked alongside, when the title is anime they can search for and an
     * account can fetch what they find: they only ever answer with torrents for debrid to fetch.
     */
    suspend fun find(kind: MediaKind, videoID: String, query: SourceQuery, extensionQuery: ExtensionQuery? = null,
                     onUpdate: (suspend (List<StreamSource>) -> Unit)? = null,
                     searchExtension: suspend (SourceExtension, ExtensionQuery) -> List<StreamSource> = { item, q -> ExtensionHost.shared.search(item, q) },
                     onTiming: (suspend (SourceTiming) -> Unit)? = null,
                     checkCache: suspend (List<String>, DebridLink) -> Set<String> = DebridCache::check): List<StreamSource> = coroutineScope {
        val addons = query.addons.filter { it.enabled && it.hasStreams && it.supports(kind) }
        val extensions = if (extensionQuery != null && query.canUseExtensions) query.extensions.filter { it.enabled } else emptyList()
        if (addons.isEmpty() && extensions.isEmpty()) throw NoAddonsException()
        // An addon that takes your keys is asked once per account, in your order: each answer marks
        // what that service has ready, and the merge keeps a ready copy over one that isn't.
        val keyed = query.accounts.filter { it.isSet }
        val asks = addons.flatMap { addon ->
            if (addon.sendsDebridKey && keyed.isNotEmpty()) keyed.map { addon to it } else listOf(addon to null)
        }
        val jobs = asks.map { (addon, account) ->
            async {
                timed(addon.name, onTiming) { runCatchingIO {
                    try {
                        withTimeout(20_000) { Addons.streams(addon, kind, videoID, account, cachedOnly = !query.includesUncached && query.rules.cachedOnly) }
                    } catch (e: kotlinx.coroutines.TimeoutCancellationException) {
                        throw TimeoutError()
                    }
                } }
            }
        }
        val extensionJobs = if (extensionQuery == null) emptyList() else extensions.map { item ->
            async {
                timed(item.name, onTiming) { runCatchingIO {
                    // No time limit here: a slow extension (SeaDex often takes over 12 seconds)
                    // is waited for, while the others' results show as they come in.
                    searchExtension(item, extensionQuery)
                } }
            }
        }
        // The same torrent is asked about once per account, however many times the list is put together.
        val answers = CacheAnswers(checkCache)
        suspend fun finish(lists: List<List<StreamSource>>): List<StreamSource> {
            // Releases from adult-only trackers or named as hentai never reach the list, whatever the title.
            val merged = merge(lists).filter { !ContentPolicy.isAdultRelease(it) }
            return mark(merged, query.accounts, checkCache = answers::check).filter { passes(it, query.rules, query.hasDebrid) }
        }
        val all = jobs + extensionJobs
        if (onUpdate != null && all.size > 1) {
            // The list so far goes out as each addon or extension answers, so a slow one holds nothing up.
            val lock = Mutex()
            val got = mutableListOf<List<StreamSource>>()
            var answered = 0
            all.forEach { job ->
                launch {
                    val list = job.await().getOrNull()
                    lock.withLock {
                        answered++
                        if (!list.isNullOrEmpty()) {
                            got += list
                            if (answered < all.size) onUpdate(finish(got.toList()))
                        }
                    }
                }
            }
        }
        val results = all.awaitAll()
        val lists = results.mapNotNull { it.getOrNull() }
        if (lists.isEmpty()) results.firstNotNullOfOrNull { it.exceptionOrNull() }?.let { throw it }
        finish(lists)
    }

    /** Each account's answers about torrents, so the list can be put together again without asking twice. */
    internal class CacheAnswers(private val ask: suspend (List<String>, DebridLink) -> Set<String>) {
        private val lock = Mutex()
        private val asked = mutableMapOf<String, MutableSet<String>>()
        private val found = mutableMapOf<String, MutableSet<String>>()
        /** One question at a time per account, so two lists put together at once don't both ask. */
        private val asking = mutableMapOf<String, Mutex>()

        suspend fun check(hashes: List<String>, account: DebridLink): Set<String> {
            val key = account.fingerprint
            val gate = lock.withLock { asking.getOrPut(key) { Mutex() } }
            gate.withLock {
                val fresh = lock.withLock { hashes.filter { it !in asked[key].orEmpty() } }
                if (fresh.isNotEmpty()) {
                    val got = ask(fresh, account)
                    lock.withLock {
                        asked.getOrPut(key) { mutableSetOf() } += fresh
                        found.getOrPut(key) { mutableSetOf() } += got
                    }
                }
            }
            return lock.withLock { hashes.filter { it in found[key].orEmpty() }.toSet() }
        }
    }

    /**
     * Asks TorBox and Premiumize which of the torrents they have, and marks those cached, along
     * with torrents Real-Debrid or AllDebrid had ready before (see [ReadyMemory]). Other torrents
     * no account can be asked about are marked unchecked when one of those two could still have them.
     */
    suspend fun mark(sources: List<StreamSource>, accounts: List<DebridLink>,
                     remembered: Map<String, Set<DebridService>> = ReadyMemory.snapshot(),
                     checkCache: suspend (List<String>, DebridLink) -> Set<String>): List<StreamSource> = coroutineScope {
        val set = accounts.filter { it.isSet }
        val hashes = sources.mapNotNull { it.infoHash }.distinct()
        if (set.isEmpty() || hashes.isEmpty()) return@coroutineScope sources
        val answers = set.filter { it.service.canCheckCache }.map { account ->
            async { account.service to (runCatchingIO { checkCache(hashes, account) }.getOrNull() ?: emptySet()) }
        }.awaitAll()
        val blind = set.any { it.service.canFetch && !it.service.canCheckCache }
        // Services that can't be asked: what they had ready before, as seen on this device.
        val blindServices = set.filter { it.service.canFetch && !it.service.canCheckCache }.map { it.service }.toSet()
        sources.map { source ->
            val hash = source.infoHash ?: return@map source
            val asked = answers.filter { hash in it.second }.map { it.first }
            val seen = (remembered[hash] ?: emptySet()).filter { it in blindServices && it !in asked }
            val on = asked + seen
            when {
                on.isNotEmpty() -> source.copy(cachedOn = on, cached = source.cached || source.isBareTorrent)
                source.isBareTorrent && blind -> source.copy(unchecked = true)
                else -> source
            }
        }
    }

    /** Runs one addon's or extension's search and reports how long it took, answered or not. */
    private suspend fun <T> timed(source: String, onTiming: (suspend (SourceTiming) -> Unit)?, work: suspend () -> Result<T>): Result<T> {
        val started = System.nanoTime()
        val result = work()
        onTiming?.invoke(SourceTiming(source, (System.nanoTime() - started) / 1e9, result.isSuccess))
        return result
    }

    private suspend fun <T> runCatchingIO(work: suspend () -> T): Result<T> = try {
        Result.success(work())
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Result.failure(e)
    }

    /** Reel's rules, applied the same way to every addon's results. */
    fun passes(source: StreamSource, rules: SourceRules, hasDebrid: Boolean): Boolean {
        val excluded = rules.excludedQualities.toSet()
        when (source.quality) {
            "4K" -> if ("4k" in excluded) return false
            "1080p", "720p", "480p" -> if (source.quality in excluded) return false
            "CAM" -> if ("cam" in excluded || "scr" in excluded) return false
            "Other" -> if ("unknown" in excluded) return false
        }
        if ("dolbyvision" in excluded && source.hasDolbyVision) return false
        if ("hdrall" in excluded && source.hasHDR) return false
        if ("threed" in excluded && "3D" in source.tags) return false
        // Per episode: a season pack isn't too big because its episodes add up. A pack that doesn't
        // say how many it holds can't be judged, so it stays.
        val episodeBytes = source.episodeBytes
        if (rules.maxSizeGB > 0 && episodeBytes != null && episodeBytes > rules.maxSizeGB * 1_073_741_824.0) return false
        // Unchecked torrents stay: whether they're ready is found out when one is played.
        if (rules.cachedOnly && hasDebrid && !source.isCached && !source.unchecked) return false
        val seeders = source.seeders
        if (rules.minSeeders > 0 && !source.isCached && seeders != null && seeders < rules.minSeeders) return false
        return true
    }

    /**
     * Keeps the first copy of each file (addons in the order they were added),
     * but a cached copy from a later addon replaces an uncached one.
     */
    fun merge(lists: List<List<StreamSource>>): List<StreamSource> {
        val order = mutableListOf<String>()
        val byKey = mutableMapOf<String, StreamSource>()
        for (list in lists) for (source in list) {
            val key = source.fileKey
            val existing = byKey[key]
            if (existing != null) {
                if (!existing.isCached && source.isCached && source.isPlayable) byKey[key] = source
            } else {
                byKey[key] = source
                order += key
            }
        }
        return order.mapNotNull { byKey[it] }
    }
}

/** The release-name patterns, compiled once: parsing a search runs them hundreds of times. */
object Patterns {
    private fun make(pattern: String, ignoreCase: Boolean = true) =
        Regex(pattern, if (ignoreCase) setOf(RegexOption.IGNORE_CASE) else emptySet())

    val videoExtensionAtEnd = make("\\.(mkv|mp4|avi|m4v|ts|webm)$")
    val videoExtension = make("\\.(mkv|mp4|avi|m4v|ts|m2ts|webm)\\b")
    val releaseGroup = make("-([A-Za-z0-9]{2,20})(?:\\[[^\\]]*\\])?$", ignoreCase = false)
    val size = make("💾\\s*([\\d.,]+\\s*[KMGT]?B)")
    val seeders = make("👤\\s*(\\d+)")
    val providerGear = make("⚙️\\s*([^💾👤🔎]+)")
    val providerSearch = make("🔎\\s*([^💾👤⚙️]+)")
    val uhd = make("\\b(2160p|4k|uhd)\\b")
    val cam = make("\\b(cam|camrip|hdcam|ts|hdts|tsrip|telesync)\\b")
    val dolbyVision = make("\\b(dv|dovi|dolby[ .]?vision)\\b")
    val hdr10Plus = make("hdr10(\\+|plus)")
    val hdr = make("\\bhdr(10)?\\b")
    val hlg = make("\\bhlg\\b")
    val remux = make("\\bremux\\b")
    val hevc = make("\\b(x265|hevc|h\\.?265)\\b")
    val av1 = make("\\bav1\\b")
    val infoHash = make("[0-9a-f]{40}")
    val threeD = make("\\b(3d|h-?sbs|half[ .-]?sbs|h-?ou|half[ .-]?ou)\\b")
}
