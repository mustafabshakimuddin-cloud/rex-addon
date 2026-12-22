package community.reel.core

import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.put
import java.io.File
import java.io.IOException
import java.net.URI

/** A value an extension's setting holds: text, a number or a switch. */
@Serializable(with = ExtensionValue.Serializer::class)
sealed class ExtensionValue {
    data class Text(val value: String) : ExtensionValue()
    data class Number(val value: Double) : ExtensionValue()
    data class Flag(val value: Boolean) : ExtensionValue()

    val json: JsonPrimitive
        get() = when (this) {
            is Text -> JsonPrimitive(value)
            is Number -> JsonPrimitive(value)
            is Flag -> JsonPrimitive(value)
        }

    val text: String
        get() = when (this) {
            is Text -> value
            is Number -> if (value == Math.rint(value) && !value.isInfinite()) value.toLong().toString() else value.toString()
            is Flag -> if (value) "true" else "false"
        }

    companion object {
        /** Read from a manifest's loose JSON. */
        fun of(json: JsonElement?): ExtensionValue? {
            val p = json as? JsonPrimitive ?: return null
            if (p is JsonNull) return null
            if (p.isString) return Text(p.content)
            p.booleanOrNull?.let { return Flag(it) }
            p.doubleOrNull?.let { return Number(it) }
            return null
        }
    }

    object Serializer : KSerializer<ExtensionValue> {
        override val descriptor: SerialDescriptor = PrimitiveSerialDescriptor("ExtensionValue", PrimitiveKind.STRING)
        override fun serialize(encoder: Encoder, value: ExtensionValue) {
            (encoder as? JsonEncoder)?.encodeJsonElement(value.json) ?: encoder.encodeString(value.text)
        }
        override fun deserialize(decoder: Decoder): ExtensionValue {
            val element = (decoder as? JsonDecoder)?.decodeJsonElement() ?: return Text(decoder.decodeString())
            return of(element) ?: Text("")
        }
    }
}

/** One setting an extension declares in its manifest, shown on its settings page. */
@Serializable
data class ExtensionOption(
    val key: String,
    val kind: Kind = Kind.STRING,
    val label: String = key,
    val choices: List<String> = emptyList(),
    val defaultValue: ExtensionValue? = null,
) {
    @Serializable
    enum class Kind { STRING, NUMBER, BOOLEAN, SELECT }
}

/**
 * A source extension: a small script, installed from a list you add, that searches for releases
 * and answers with torrent hashes. Reel never downloads or shares the torrents themselves: each
 * hash goes to your debrid service, which gives back a link to play. Without a debrid service
 * that can fetch, extensions are never asked.
 */
@Serializable
data class SourceExtension(
    val id: String,
    val name: String,
    val version: String = "0",
    val summary: String? = null,
    val deprecated: Boolean = false,
    /** How well its results match the episode asked for, as the extension rates itself: low, medium or high. */
    val accuracy: String? = null,
    val icon: String? = null,
    /** sub, dub or both. */
    val media: String? = null,
    val languages: List<String> = emptyList(),
    val code: String,
    /** Where a newer manifest for this extension is published, when it names one. */
    val update: String? = null,
    val homepage: String? = null,
    val options: List<ExtensionOption> = emptyList(),
    /** The list it was installed from. */
    val source: String,
    val enabled: Boolean = true,
    val settings: Map<String, ExtensionValue> = emptyMap(),
) {
    /** The value each option has: yours where you set one, else the extension's default. */
    val effectiveSettings: Map<String, ExtensionValue>
        get() = options.mapNotNull { option -> (settings[option.key] ?: option.defaultValue)?.let { option.key to it } }.toMap()

    /** Imported from a file on this device rather than from a list: there's nowhere to check for updates. */
    val isFromFile: Boolean get() = code.startsWith(ExtensionManifest.FILE_SCHEME + ":")

    val languageFlags: String get() = languages.mapNotNull(ExtensionManifest::flag).joinToString(" ")
}

/** A list of extensions you added by its address: the manifest that lists them. */
@Serializable
data class ExtensionRepository(
    val url: String,
    val added: Date = now(),
    val lastChecked: Date? = null,
)

sealed class ExtensionException(message: String) : IOException(message) {
    class InvalidAddress : ExtensionException("That isn't a web address. Paste the full link to a manifest.json.")
    class NotAList : ExtensionException("That address doesn't answer with an extension list.")
    class NoTorrentExtensions : ExtensionException("The list has no torrent extensions. Reel only runs extensions that find torrents for your debrid service.")
    class CodeTooLarge : ExtensionException("The extension's script is too large to run.")
    class CodeMissing : ExtensionException("The extension's script isn't on this device. Check for updates to download it again, or import its file again.")
    class NotAScript : ExtensionException("That file isn't an extension's script. Choose the extension's .js file; a list (manifest.json) is added by its web address.")
    class LoadFailed(detail: String) : ExtensionException("The extension didn't start: $detail")
    class SearchFailed(detail: String) : ExtensionException("The extension's search failed: $detail")
    class TimedOut : ExtensionException("The extension took too long to answer.")
}

/**
 * Reads extension lists: a JSON array of extensions (or one extension on its own), each naming
 * the script it runs. Only torrent extensions are kept.
 */
object ExtensionManifest {
    const val MAX_MANIFEST_BYTES = 2 * 1_048_576
    const val MAX_CODE_BYTES = 5 * 1_048_576
    /** Marks the script address of an extension imported from a file. */
    const val FILE_SCHEME = "reel-file"

    fun address(text: String): String {
        val trimmed = text.trim()
        val uri = runCatching { URI(trimmed) }.getOrNull() ?: throw ExtensionException.InvalidAddress()
        val scheme = uri.scheme?.lowercase()
        if ((scheme != "https" && scheme != "http") || uri.host.isNullOrEmpty()) throw ExtensionException.InvalidAddress()
        return trimmed
    }

    fun parse(text: String, source: String): List<SourceExtension> {
        val root = parseJson(text) ?: throw ExtensionException.NotAList()
        val objects: List<JsonObject> = when (root) {
            is JsonArray -> root.objects()
            is JsonObject -> (root["extensions"] as? JsonArray)?.objects() ?: listOf(root)
            else -> throw ExtensionException.NotAList()
        }
        if (objects.isEmpty() || objects.none { it["code"] != null }) throw ExtensionException.NotAList()
        val all = objects.mapNotNull { entry(it, source) }
        if (all.isEmpty()) throw ExtensionException.NoTorrentExtensions()
        val seen = HashSet<String>()
        return all.filter { seen.add(it.id) }
    }

    fun entry(json: JsonObject, source: String): SourceExtension? {
        val type = (json["type"].string() ?: "torrent").lowercase()
        if (type != "torrent") return null
        val id = json["id"].string()?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val code = link(json["code"], source) ?: return null
        val accuracy = json["accuracy"].string()?.lowercase()?.takeIf { it in listOf("low", "medium", "high") }
        return SourceExtension(
            id = id,
            name = json["name"].string()?.takeIf { it.isNotEmpty() } ?: id,
            version = json["version"].string() ?: "0",
            summary = (json["description"] as? JsonPrimitive)?.takeIf { it.isString }?.content,
            deprecated = json["deprecated"].bool() ?: false,
            accuracy = accuracy,
            icon = link(json["icon"], source),
            media = json["media"].string()?.lowercase(),
            languages = json["languages"].strings(),
            code = code,
            update = link(json["update"], source),
            homepage = link(json["url"], source),
            options = options(json["options"]),
            source = source,
        )
    }

    fun options(json: JsonElement?): List<ExtensionOption> {
        val map = json as? JsonObject ?: return emptyList()
        return map.keys.sorted().mapNotNull { key ->
            val entry = map[key] as? JsonObject ?: return@mapNotNull null
            val kind = runCatching { ExtensionOption.Kind.valueOf((entry["type"].string() ?: "").uppercase()) }.getOrNull() ?: ExtensionOption.Kind.STRING
            val choices = (entry["values"] as? JsonArray)?.mapNotNull { ExtensionValue.of(it)?.text } ?: emptyList()
            ExtensionOption(
                key = key,
                kind = if (kind == ExtensionOption.Kind.SELECT && choices.isEmpty()) ExtensionOption.Kind.STRING else kind,
                label = (entry["description"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: key,
                choices = choices,
                defaultValue = ExtensionValue.of(entry["default"]),
            )
        }
    }

    /** An http(s) address, read relative to the list's own address when it is relative. */
    fun link(value: JsonElement?, base: String): String? {
        val text = (value as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val resolved = runCatching { URI(base).resolve(URI(text.replace(" ", "%20"))) }.getOrNull() ?: return null
        val scheme = resolved.scheme?.lowercase()
        if (scheme != "https" && scheme != "http") return null
        return resolved.toString()
    }

    /** Whether [candidate] is a newer version than [current], comparing numbers part by part. */
    fun isNewer(candidate: String, current: String): Boolean {
        fun parts(version: String) = version.split(Regex("[^0-9]+")).filter { it.isNotEmpty() }.map { it.toIntOrNull() ?: 0 }
        val new = parts(candidate)
        val old = parts(current)
        for (index in 0 until maxOf(new.size, old.size)) {
            val lhs = new.getOrElse(index) { 0 }
            val rhs = old.getOrElse(index) { 0 }
            if (lhs != rhs) return lhs > rhs
        }
        return false
    }

    private val regions = mapOf(
        "en" to "GB", "ja" to "JP", "zh" to "CN", "ko" to "KR", "es" to "ES", "pt" to "PT", "fr" to "FR", "de" to "DE",
        "it" to "IT", "ru" to "RU", "ar" to "SA", "hi" to "IN", "pl" to "PL", "tr" to "TR", "vi" to "VN", "th" to "TH",
        "id" to "ID", "nl" to "NL", "sv" to "SE", "uk" to "UA", "cs" to "CZ", "hu" to "HU", "ro" to "RO", "he" to "IL",
        "el" to "GR", "fi" to "FI", "da" to "DK", "no" to "NO", "ms" to "MY",
    )

    /** A flag for a language or country code ("en", "ja", "pt-BR"), or null when there is none to show. */
    fun flag(code: String): String? {
        val lower = code.lowercase()
        val parts = lower.split('-')
        val region = when {
            parts.size > 1 -> parts[1].uppercase()
            regions[parts.first()] != null -> regions[parts.first()]
            lower.length == 2 -> lower.uppercase()
            else -> null
        } ?: return null
        if (region.length != 2 || !region.all { it in 'A'..'Z' }) return null
        val builder = StringBuilder()
        for (c in region) builder.appendCodePoint(127_397 + c.code)
        return builder.toString()
    }
}

/**
 * The extensions' scripts, kept as files on this device. A script is downloaded once when an
 * extension is installed or updated, and run from here.
 */
object ExtensionStore {
    val folder: File get() = File(JSONFile.folder, "Extensions").also { it.mkdirs() }

    fun file(id: String, folder: File = this.folder): File {
        val safe = id.map { if (it.isLetterOrDigit() && it.code < 128 || it == '-' || it == '_') it else '_' }.joinToString("").take(80)
        return File(folder, "$safe-${stableHash(id)}.js")
    }

    fun code(id: String, folder: File = this.folder): String {
        val file = file(id, folder)
        return runCatching { file.readText() }.getOrNull() ?: throw ExtensionException.CodeMissing()
    }

    fun save(code: ByteArray, id: String, folder: File = this.folder) {
        if (code.size > ExtensionManifest.MAX_CODE_BYTES) throw ExtensionException.CodeTooLarge()
        folder.mkdirs()
        val target = file(id, folder)
        val temp = File(folder, ".${target.name}.tmp")
        temp.writeBytes(code)
        if (!temp.renameTo(target)) { target.delete(); temp.renameTo(target) }
    }

    fun remove(id: String, folder: File = this.folder) {
        file(id, folder).delete()
    }

    /** The same on every launch and on iOS, so a backup's files keep their names. */
    fun stableHash(text: String): Long {
        var hash = 5381UL
        for (byte in text.toByteArray(Charsets.UTF_8)) hash = (hash * 33UL) xor byte.toUByte().toULong()
        return (hash and 0x7FFF_FFFF_FFFFUL).toLong()
    }
}

/**
 * Installs, updates and removes extensions. Downloads go through a plain client that keeps no
 * cookies; nothing about your accounts is ever sent.
 */
object ExtensionInstaller {
    fun interface Loader { suspend fun load(url: String): ByteArray }

    val defaultLoader = Loader { url -> ExtensionNetwork.download(url, ExtensionManifest.MAX_CODE_BYTES) }

    /** The extensions a list offers, with each one's script downloaded and saved. */
    suspend fun install(text: String, loader: Loader = defaultLoader, folder: File = ExtensionStore.folder): List<SourceExtension> {
        val url = ExtensionManifest.address(text)
        val data = loader.load(url)
        if (data.size > ExtensionManifest.MAX_MANIFEST_BYTES) throw ExtensionException.NotAList()
        val found = ExtensionManifest.parse(data.toString(Charsets.UTF_8), url)
        val installed = mutableListOf<SourceExtension>()
        var firstError: Exception? = null
        for (item in found) {
            try {
                ExtensionStore.save(loader.load(item.code), item.id, folder)
                installed += item
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                if (firstError == null) firstError = e
            }
        }
        if (installed.isEmpty() && firstError != null) throw firstError
        return installed
    }

    /**
     * An extension from a script file you chose, saved like a downloaded one. Its id comes from the
     * file's name, so importing a file of the same name again replaces it. It runs under the same
     * limits as any other extension.
     */
    fun importFile(data: ByteArray, fileName: String, folder: File = ExtensionStore.folder): SourceExtension {
        if (data.size > ExtensionManifest.MAX_CODE_BYTES) throw ExtensionException.CodeTooLarge()
        val code = runCatching { Charsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(data)).toString() }
            .getOrElse { throw ExtensionException.NotAScript() }
        val trimmed = code.trim()
        // A list is JSON; it names scripts on the web, so it's added by its address instead.
        if (trimmed.startsWith("{") || trimmed.startsWith("[") || fileName.lowercase().endsWith(".json")) throw ExtensionException.NotAScript()
        if (!ExtensionRunner.prepare(code).contains("__reelExtension")) throw ExtensionException.NotAScript()
        val base = fileName.substringAfterLast('/').let { if (it.contains('.')) it.substringBeforeLast('.') else it }.trim()
        // Letters that don't fit an id (日本語, é) still tell files apart: a short mark of the whole
        // name follows, so two such files don't replace each other.
        val lost = base.lowercase().any { it.isLetterOrDigit() && it.code >= 128 }
        val mark = if (lost) "%08x".format(ExtensionStore.stableHash(base) and 0xFFFF_FFFFL) else null
        val stem = base.lowercase().map { if (it.isLetterOrDigit() && it.code < 128) it else '-' }.joinToString("")
            .split('-').filter { it.isNotEmpty() }.joinToString("-").ifEmpty { "extension" }.take(if (mark == null) 60 else 51)
        val slug = if (mark == null) stem else "$stem-$mark"
        val id = "file.$slug"
        val digest = "%08x".format(ExtensionStore.stableHash(code) and 0xFFFF_FFFFL)
        ExtensionStore.save(data, id, folder)
        return SourceExtension(
            id = id,
            name = base.ifEmpty { "Extension" },
            version = digest,
            summary = "Imported from a file on this device.",
            code = "${ExtensionManifest.FILE_SCHEME}:///$slug.js#$digest",
            source = "${ExtensionManifest.FILE_SCHEME}:///",
        )
    }

    data class UpdateResult(val extensions: List<SourceExtension>, val updated: Int, val failed: Int)

    /**
     * The installed list with newer versions from each extension's own list put in, keeping
     * whether each is on and its settings.
     */
    suspend fun update(installed: List<SourceExtension>, loader: Loader = defaultLoader, folder: File = ExtensionStore.folder): UpdateResult {
        val lists = HashMap<String, List<SourceExtension>>()
        val result = installed.toMutableList()
        var updated = 0
        var failed = 0
        for ((index, current) in installed.withIndex()) {
            // One imported from a file has no list to check: it changes only when you import it again.
            if (current.isFromFile) continue
            val listURL = current.update ?: current.source
            val list = lists.getOrPut(listURL) {
                try {
                    ExtensionManifest.parse(loader.load(listURL).toString(Charsets.UTF_8), listURL)
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (e: Exception) {
                    emptyList()
                }
            }
            val fresh = list.firstOrNull { it.id == current.id }
            if (fresh == null) {
                if (list.isEmpty()) failed += 1
                continue
            }
            val missing = runCatching { ExtensionStore.code(current.id, folder) }.isFailure
            if (!missing && !ExtensionManifest.isNewer(fresh.version, current.version)) continue
            try {
                ExtensionStore.save(loader.load(fresh.code), fresh.id, folder)
                result[index] = fresh.copy(
                    source = current.source,
                    enabled = current.enabled,
                    settings = current.settings.filterKeys { key -> fresh.options.any { it.key == key } },
                )
                updated += 1
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                failed += 1
            }
        }
        return UpdateResult(result, updated, failed)
    }
}

/**
 * What an extension is asked: the title, the episode, and its ids in the anime catalogues.
 * Extensions only run for anime that has an AniList id.
 */
data class ExtensionQuery(
    val anilistID: Int,
    val malID: Int? = null,
    val kitsuID: Int? = null,
    val anidbID: Int? = null,
    val tvdbID: Int? = null,
    val imdbID: String? = null,
    val titles: List<String> = emptyList(),
    val episode: Int? = null,
    val episodeCount: Int? = null,
    val format: String? = null,
    val status: String? = null,
    val resolution: String = "1080",
    val methods: List<String> = listOf("single"),
) {
    /** The query as an extension reads it. */
    val json: JsonObject
        get() = buildJsonObject {
            put("anilistId", anilistID)
            put("media", buildJsonObject {
                put("id", anilistID)
                put("title", buildJsonObject {
                    put("romaji", titles.firstOrNull() ?: "")
                    put("english", titles.getOrNull(1) ?: titles.firstOrNull() ?: "")
                    put("userPreferred", titles.firstOrNull() ?: "")
                })
                put("synonyms", buildJsonArray { titles.drop(1).forEach { add(JsonPrimitive(it)) } })
                malID?.let { put("idMal", it) }
                episodeCount?.let { put("episodes", it) }
                format?.let { put("format", it) }
                status?.let { put("status", it) }
            })
            put("titles", buildJsonArray { titles.forEach { add(JsonPrimitive(it)) } })
            put("resolution", resolution)
            put("exclusions", JsonArray(emptyList()))
            anidbID?.let { put("anidbAid", it) }
            tvdbID?.let { put("tvdbId", it) }
            imdbID?.let { put("imdbId", it) }
            episode?.let {
                put("episode", it)
                put("absoluteEpisodeNumber", it)
            }
            episodeCount?.let { put("episodeCount", it) }
        }

    companion object {
        fun make(target: PlaybackTarget, index: AnimeMappingIndex? = AnimeMappingStore.current): ExtensionQuery? {
            val item = target.item
            var anilist = AnimeCatalog.anilistID(item)
            var number = target.episode?.number
            var mapping: AnimeMappingEntry? = null
            // A Cinemeta title numbers episodes by IMDb season; extensions want AniList's own numbering.
            val episode = target.episode
            if (item.id.startsWith("tt") && episode != null) {
                index?.entryFor(item.id, episode.season, episode.number)?.let { (entry, own) ->
                    mapping = entry
                    anilist = entry.anilistID ?: anilist
                    number = own
                }
            }
            val id = anilist ?: return null
            if (mapping == null) mapping = index?.anilist(id)
            val anime = item.anime
            val sameEntry = anime?.anilistID == null || anime.anilistID == id
            val seen = HashSet<String>()
            val titles = ((if (sameEntry) listOf(anime?.titleRomaji, anime?.titleEnglish, anime?.titleNative) else emptyList()) + item.name)
                .mapNotNull { it?.trim()?.takeIf { t -> t.isNotEmpty() } }
                .filter { seen.add(it.lowercase()) }
            val format = if (sameEntry) anime?.format else mapping?.type
            val isFilm = format?.uppercase() == "MOVIE" || (item.kind == MediaKind.MOVIE && episode == null)
            val episodes = if (sameEntry) anime?.episodes else null
            val methods = mutableListOf(if (isFilm) "movie" else "single")
            if (!isFilm && sameEntry && anime?.status?.uppercase() == "FINISHED" && (episodes ?: 0) > 1) methods += "batch"
            return ExtensionQuery(
                anilistID = id,
                malID = if (sameEntry) anime?.malID ?: mapping?.malID else mapping?.malID,
                kitsuID = if (sameEntry) anime?.kitsuID ?: mapping?.kitsuID else mapping?.kitsuID,
                anidbID = mapping?.anidbID,
                tvdbID = mapping?.tvdbID,
                imdbID = (if (sameEntry) anime?.imdbID else null) ?: mapping?.imdbIDs?.firstOrNull() ?: item.id.takeIf { it.startsWith("tt") },
                titles = titles,
                episode = if (isFilm) null else (number ?: 1),
                episodeCount = episodes,
                format = format,
                status = if (sameEntry) anime?.status else null,
                methods = methods,
            )
        }
    }
}

/**
 * Turns what an extension answers into releases. A result without a torrent hash is left out:
 * the hash is all Reel hands to the debrid service.
 */
object ExtensionResults {
    fun sources(json: JsonElement?, item: SourceExtension): List<StreamSource> {
        val list = json as? JsonArray ?: return emptyList()
        val seen = HashSet<String>()
        return list.mapNotNull { it as? JsonObject }.mapNotNull { result ->
            val hash = infoHash(result) ?: return@mapNotNull null
            if (!seen.add(hash)) return@mapNotNull null
            val title = (result["title"].string() ?: "").trim()
            val release = title.ifEmpty { hash }
            val bytes = result["size"].double() ?: 0.0
            val tags = StremioStreams.tags(release).toMutableList()
            // "best": the index's own pick (SeaDex's best release); "batch", or more than one
            // episode counted, a pack.
            val type = result["type"].string()?.lowercase()
            val episodes = result["episodes"].int()
            if (type == "best") tags += "Best"
            if (type == "batch" || (episodes ?: 0) > 1) tags += "Batch"
            StreamSource(
                id = "ext:${item.id}:$hash",
                addon = item.name,
                quality = StremioStreams.quality(emptyList(), release),
                tags = tags,
                release = release,
                size = if (bytes > 0) formatBytes(bytes.toLong()) else null,
                sizeBytes = bytes,
                seeders = result["seeders"].int(),
                languages = item.languageFlags.ifEmpty { null },
                cached = false,
                url = null,
                infoHash = hash,
                episodeCount = episodes?.takeIf { it > 1 },
            )
        }
    }

    /** The 40-character hex hash, from the result's hash, a magnet link or a bare hash link. */
    fun infoHash(result: JsonObject): String? {
        for (candidate in listOfNotNull(result["hash"].string(), result["link"].string())) {
            normalized(candidate)?.let { return it }
            val at = candidate.indexOf("urn:btih:", ignoreCase = true)
            if (at >= 0) {
                val rest = candidate.substring(at + 9).takeWhile { it.isLetterOrDigit() }
                normalized(rest)?.let { return it }
            }
        }
        return null
    }

    /** A hex hash as is, or a base32 one converted. */
    fun normalized(text: String): String? {
        val trimmed = text.trim()
        if (trimmed.length == 40 && trimmed.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }) return trimmed.lowercase()
        if (trimmed.length != 32) return null
        val alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
        var bits = 0
        var value = 0
        val bytes = mutableListOf<Int>()
        for (character in trimmed.uppercase()) {
            val index = alphabet.indexOf(character)
            if (index < 0) return null
            value = (value shl 5) or index
            bits += 5
            if (bits >= 8) {
                bytes += (value shr (bits - 8)) and 0xFF
                bits -= 8
            }
        }
        if (bytes.size != 20) return null
        return bytes.joinToString("") { String.format(java.util.Locale.ROOT, "%02x", it) }
    }
}
