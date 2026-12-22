package community.reel.core

import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.CacheControl
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody

/** The fetcher for an account, when Reel can drive that service's torrents itself. */
object Fetchers {
    fun make(account: DebridLink): TorrentFetcher? {
        if (!account.isSet) return null
        val key = account.key.trim()
        return when (account.service) {
            DebridService.REALDEBRID -> RealDebridFetcher(RealDebridTorrents(key))
            DebridService.TORBOX -> TorBoxFetcher(key)
            DebridService.ALLDEBRID -> AllDebridFetcher(key)
            DebridService.PREMIUMIZE -> PremiumizeFetcher(key)
            else -> null
        }
    }

    internal fun magnet(hash: String) = "magnet:?xt=urn:btih:${hash.lowercase()}"

    /** Sends a request and reads JSON, turning a refused key or an error answer into a readable failure. */
    internal suspend fun json(request: Request, service: DebridService, failed: (JsonElement?) -> String? = { null }): JsonElement? {
        val answer = HTTP.send(request)
        val json = parseJson(answer.body)
        if (answer.status == 401 || answer.status == 403) throw DebridError("${service.title} refused the API key.", answer.status)
        failed(json)?.let { throw DebridError("${service.title}: $it", answer.status) }
        if (!answer.ok) throw DebridError("${service.title} answered ${answer.status}.", answer.status)
        return json
    }
}

/** Which of these torrents a service already has, ready to stream. Only TorBox and Premiumize say. */
object DebridCache {
    @Volatile var torboxBase = "https://api.torbox.app/v1/api"
    @Volatile var premiumizeBase = "https://www.premiumize.me/api"

    suspend fun check(hashes: List<String>, account: DebridLink): Set<String> {
        val key = account.key.trim()
        val found = mutableSetOf<String>()
        when (account.service) {
            DebridService.TORBOX -> for (batch in hashes.chunked(100)) {
                val request = Request.Builder().cacheControl(CacheControl.FORCE_NETWORK).url("$torboxBase/torrents/checkcached?hash=${batch.joinToString(",")}&format=list&list_files=false")
                    .header("Authorization", "Bearer $key").build()
                found += torboxHashes(Fetchers.json(request, account.service) { if (it["success"].bool() == false) it["detail"].string() ?: "error" else null }["data"])
            }
            DebridService.PREMIUMIZE -> for (batch in hashes.chunked(100)) {
                val items = batch.joinToString("&") { "items%5B%5D=$it" }
                val request = Request.Builder().cacheControl(CacheControl.FORCE_NETWORK).url("$premiumizeBase/cache/check?apikey=${HTTP.queryValue(key)}&$items").build()
                val json = Fetchers.json(request, account.service) { if (it["status"].string() == "error") it["message"].string() ?: "error" else null }
                val answers = (json["response"] as? kotlinx.serialization.json.JsonArray)?.map { it.bool() == true } ?: emptyList()
                batch.zip(answers).filter { it.second }.forEach { found += it.first }
            }
            else -> {}
        }
        return found.map { it.lowercase() }.toSet()
    }

    /** TorBox lists what it has, or keys it by hash, depending on the format asked for. */
    internal fun torboxHashes(data: JsonElement?): Set<String> {
        val list = data.objects().mapNotNull { it["hash"].string() }
        val keyed = (data as? JsonObject)?.keys ?: emptySet()
        return (list + keyed).map { it.lowercase() }.toSet()
    }
}

/**
 * TorBox: a torrent is added whole, its files listed with ids, and a link for one file is asked
 * for once the torrent is in the account.
 */
class TorBoxFetcher(private val key: String) : TorrentFetcher {
    companion object {
        @Volatile var base = "https://api.torbox.app/v1/api"

        fun files(json: JsonElement?): List<DebridFile> = json["files"].objects().mapNotNull { file ->
            val id = file["id"].int() ?: return@mapNotNull null
            // TorBox counts files from 0; the fetch counts from 1, as the addons' indexes are matched.
            DebridFile(id + 1, file["name"].string() ?: file["short_name"].string() ?: "", file["size"].long() ?: 0, true, handle = id.toString())
        }

        fun step(json: JsonElement?): FetchStep {
            val state = (json["download_state"].string() ?: "").lowercase()
            val progress = (json["progress"].double() ?: 0.0) * 100
            return when {
                json["download_present"].bool() == true || json["download_finished"].bool() == true && state in setOf("completed", "cached", "uploading", "seeding") ->
                    FetchStep.Waiting("downloaded", 100.0)
                state.contains("error") || state.contains("failed") -> FetchStep.Failed("TorBox couldn't fetch this release (state: $state). Try another release.")
                state == "downloading" -> FetchStep.Downloading(progress, json["download_speed"].long(), json["seeds"].int())
                else -> FetchStep.Waiting(if (state == "metadl") "magnet_conversion" else state.ifEmpty { "queued" }, progress)
            }
        }
    }

    override val service = DebridService.TORBOX
    private fun request(path: String) = Request.Builder().cacheControl(CacheControl.FORCE_NETWORK).url("$base$path").header("Authorization", "Bearer $key")
    private suspend fun json(request: Request) =
        Fetchers.json(request, service) { if (it["success"].bool() == false) it["detail"].string() ?: it["error"].string() ?: "error" else null }

    override suspend fun existing(hash: String, source: StreamSource, episode: Int?): String? {
        val list = runCatching { json(request("/torrents/mylist?bypass_cache=true").build())["data"].objects() }.getOrNull() ?: return null
        return list.firstOrNull { it["hash"].string()?.lowercase() == hash && step(it) !is FetchStep.Failed }?.get("id").string()
    }

    override suspend fun add(hash: String): String {
        val body = MultipartBody.Builder().setType(MultipartBody.FORM).addFormDataPart("magnet", Fetchers.magnet(hash))
            .addFormDataPart("allow_zip", "false").build()
        val json = json(request("/torrents/createtorrent").post(body).build())
        return json["data", "torrent_id"].string() ?: json["data", "id"].string() ?: throw DebridError("TorBox didn't add the release.")
    }

    override suspend fun poll(id: String, source: StreamSource, episode: Int?): FetchStep {
        val torrent = json(request("/torrents/mylist?id=${HTTP.queryValue(id)}&bypass_cache=true").build())["data"]
        val step = step(torrent)
        if (step !is FetchStep.Waiting || step.status != "downloaded") return step
        val file = DebridFetch.pickFile(files(torrent), source, episode) ?: return FetchStep.Failed("Couldn't find the episode's file in this release.")
        val link = json(request("/torrents/requestdl?token=${HTTP.queryValue(key)}&torrent_id=${HTTP.queryValue(id)}&file_id=${file.handle}&zip_link=false").build())["data"].string()
            ?: return FetchStep.Failed("TorBox finished but gave no link for the file.")
        return FetchStep.Ready(link)
    }

    override suspend fun transfers(): List<DebridTransfer> =
        json(request("/torrents/mylist?bypass_cache=true").build())["data"].objects().mapNotNull { item ->
            val id = item["id"].string() ?: return@mapNotNull null
            DebridTransfer.of(service, id, item["hash"].string() ?: "", item["name"].string() ?: id, item["size"].long() ?: 0,
                item["created_at"].string()?.let(DateParsing::parse), step(item))
        }

    override suspend fun delete(id: String) {
        val body = """{"torrent_id":${id.toLongOrNull() ?: "\"$id\""},"operation":"delete"}""".toRequestBody("application/json".toMediaType())
        json(request("/torrents/controltorrent").post(body).build())
    }
}

/**
 * AllDebrid: a magnet is uploaded and downloaded whole (no file choice), then its files come as a
 * tree of links, each unlocked for a stream.
 */
class AllDebridFetcher(private val key: String) : TorrentFetcher {
    companion object {
        @Volatile var base = "https://api.alldebrid.com"

        /** The magnet's status: one object when asked by id, a list otherwise. */
        fun magnets(json: JsonElement?): List<JsonObject> {
            val magnets = json["data", "magnets"]
            return (magnets as? JsonObject)?.let { listOf(it) } ?: magnets.objects()
        }

        fun step(magnet: JsonElement?): FetchStep {
            val code = magnet["statusCode"].int() ?: 0
            val size = magnet["size"].double() ?: 0.0
            val done = magnet["downloaded"].double() ?: 0.0
            val percent = if (size > 0) done / size * 100 else 0.0
            return when (code) {
                4 -> FetchStep.Waiting("downloaded", 100.0)
                0 -> FetchStep.Waiting("queued", percent)
                1 -> FetchStep.Downloading(percent, magnet["downloadSpeed"].long(), magnet["seeders"].int())
                2, 3 -> FetchStep.Waiting(magnet["status"].string() ?: "uploading", percent)
                else -> FetchStep.Failed("AllDebrid couldn't fetch this release" + (magnet["status"].string()?.let { " ($it)." } ?: "."))
            }
        }

        /**
         * The video files of a magnet's tree: `{n, s, l}` for a file, `{n, e: [...]}` for a folder.
         * Files are counted in the tree's order, those without a link too, so a file keeps the number
         * the addons give it (`fileIdx`) even when one before it can't be streamed.
         */
        fun files(json: JsonElement?): List<DebridFile> {
            val found = mutableListOf<DebridFile>()
            var counted = 0
            fun walk(nodes: List<JsonObject>, folder: String) {
                for (node in nodes) {
                    val name = node["n"].string() ?: continue
                    if (node["e"] != null) { walk(node["e"].objects(), "$folder/$name"); continue }
                    counted += 1
                    val link = node["l"].string() ?: continue
                    found += DebridFile(counted, "$folder/$name", node["s"].long() ?: 0, true, handle = link)
                }
            }
            for (magnet in json["data", "magnets"].objects()) walk(magnet["files"].objects(), "")
            return found
        }
    }

    override val service = DebridService.ALLDEBRID
    private fun url(path: String, query: String = "") = "$base$path?agent=${AppConfig.NAME}&apikey=${HTTP.queryValue(key)}" + (if (query.isEmpty()) "" else "&$query")
    private fun post(path: String, form: String) = Request.Builder().cacheControl(CacheControl.FORCE_NETWORK).url(url(path)).post(formBody(form)).build()
    private suspend fun json(request: Request) =
        Fetchers.json(request, service) { if (it["status"].string() == "error") it["error", "message"].string() ?: "error" else null }

    override suspend fun existing(hash: String, source: StreamSource, episode: Int?): String? {
        val list = runCatching { magnets(json(post("/v4.1/magnet/status", ""))) }.getOrNull() ?: return null
        return list.firstOrNull { it["hash"].string()?.lowercase() == hash && step(it) !is FetchStep.Failed }?.get("id").string()
    }

    override suspend fun add(hash: String): String {
        val json = json(post("/v4/magnet/upload", "magnets%5B%5D=" + HTTP.queryValue(Fetchers.magnet(hash))))
        val magnet = json["data", "magnets"].objects().firstOrNull()
        magnet?.get("error")?.let { throw DebridError("AllDebrid: " + (it["message"].string() ?: "the release wasn't added.")) }
        return magnet?.get("id").string() ?: throw DebridError("AllDebrid didn't add the release.")
    }

    override suspend fun poll(id: String, source: StreamSource, episode: Int?): FetchStep {
        val magnet = magnets(json(post("/v4.1/magnet/status", "id=" + HTTP.queryValue(id)))).firstOrNull()
            ?: return FetchStep.Failed("AllDebrid lost the release.")
        val step = step(magnet)
        if (step !is FetchStep.Waiting || step.status != "downloaded") return step
        val files = files(json(post("/v4/magnet/files", "id%5B%5D=" + HTTP.queryValue(id))))
        val file = DebridFetch.pickFile(files, source, episode) ?: return FetchStep.Failed("Couldn't find the episode's file in this release.")
        val link = json(Request.Builder().cacheControl(CacheControl.FORCE_NETWORK).url(url("/v4/link/unlock", "link=" + HTTP.queryValue(file.handle ?: ""))).build())["data", "link"].string()
            ?: return FetchStep.Failed("AllDebrid finished but gave no link for the file.")
        return FetchStep.Ready(link)
    }

    override suspend fun transfers(): List<DebridTransfer> = magnets(json(post("/v4.1/magnet/status", ""))).mapNotNull { magnet ->
        val id = magnet["id"].string() ?: return@mapNotNull null
        DebridTransfer.of(service, id, magnet["hash"].string() ?: "", magnet["filename"].string() ?: id, magnet["size"].long() ?: 0,
            magnet["uploadDate"].long()?.let { java.time.Instant.ofEpochSecond(it) }, step(magnet))
    }

    override suspend fun delete(id: String) {
        json(post("/v4/magnet/delete", "id=" + HTTP.queryValue(id)))
    }
}

/**
 * Premiumize: a cached release hands out its files at once ("direct download"); anything else
 * becomes a transfer, and once that finishes the same call hands out the files.
 */
class PremiumizeFetcher(private val key: String) : TorrentFetcher {
    companion object {
        @Volatile var base = "https://www.premiumize.me/api"
        private const val DIRECT = "direct:"

        /** The torrent's hash in a magnet link. */
        fun hashIn(magnet: String): String? = Regex("""btih:([0-9A-Za-z]{32,40})""").find(magnet)?.groupValues?.get(1)?.lowercase()

        fun files(json: JsonElement?): List<DebridFile> = json["content"].objects().mapIndexedNotNull { index, file ->
            val link = file["link"].string() ?: file["stream_link"].string() ?: return@mapIndexedNotNull null
            DebridFile(index + 1, file["path"].string() ?: "", file["size"].long() ?: 0, true, handle = link)
        }

        fun step(transfer: JsonElement?): FetchStep {
            val status = transfer["status"].string() ?: ""
            val percent = (transfer["progress"].double() ?: 0.0) * 100
            return when (status) {
                "finished", "seeding" -> FetchStep.Waiting("downloaded", 100.0)
                "running" -> FetchStep.Downloading(percent, null, null)
                "error", "timeout", "deleted", "banned" ->
                    FetchStep.Failed("Premiumize couldn't fetch this release" + (transfer["message"].string()?.let { " ($it)." } ?: "."))
                else -> FetchStep.Waiting(status.ifEmpty { "queued" }, percent)
            }
        }
    }

    override val service = DebridService.PREMIUMIZE
    private fun url(path: String) = "$base$path?apikey=${HTTP.queryValue(key)}"
    private suspend fun json(request: Request) =
        Fetchers.json(request, service) { if (it["status"].string() == "error") it["message"].string() ?: "error" else null }
    private suspend fun direct(hash: String): List<DebridFile> =
        files(json(Request.Builder().cacheControl(CacheControl.FORCE_NETWORK).url(url("/transfer/directdl")).post(formBody("src=" + HTTP.queryValue(Fetchers.magnet(hash)))).build()))
    private suspend fun rawTransfers() = json(Request.Builder().cacheControl(CacheControl.FORCE_NETWORK).url(url("/transfer/list")).build())["transfers"].objects()

    override suspend fun existing(hash: String, source: StreamSource, episode: Int?): String? {
        // Already cached: its files come straight away, and nothing is added to the account.
        if (runCatching { direct(hash) }.getOrNull()?.isNotEmpty() == true) return DIRECT + hash
        val list = runCatching { rawTransfers() }.getOrNull() ?: return null
        return list.firstOrNull { it["src"].string()?.lowercase()?.contains(hash) == true && step(it) !is FetchStep.Failed }?.get("id").string()
    }

    override suspend fun add(hash: String): String =
        json(Request.Builder().cacheControl(CacheControl.FORCE_NETWORK).url(url("/transfer/create")).post(formBody("src=" + HTTP.queryValue(Fetchers.magnet(hash)))).build())["id"].string()
            ?: throw DebridError("Premiumize didn't add the release.")

    override suspend fun poll(id: String, source: StreamSource, episode: Int?): FetchStep {
        val hash = if (id.startsWith(DIRECT)) id.removePrefix(DIRECT) else {
            val transfer = rawTransfers().firstOrNull { it["id"].string() == id } ?: return FetchStep.Failed("Premiumize lost the release.")
            val step = step(transfer)
            if (step !is FetchStep.Waiting || step.status != "downloaded") return step
            source.infoHash ?: return FetchStep.Failed("Premiumize lost the release.")
        }
        val file = DebridFetch.pickFile(direct(hash), source, episode) ?: return FetchStep.Waiting("finishing", 100.0)
        return FetchStep.Ready(file.handle ?: return FetchStep.Failed("Premiumize finished but gave no link for the file."))
    }

    /** Premiumize lists transfers without a date or a speed: their progress and state only. */
    override suspend fun transfers(): List<DebridTransfer> = rawTransfers().mapNotNull { transfer ->
        val id = transfer["id"].string() ?: return@mapNotNull null
        DebridTransfer.of(service, id, hashIn(transfer["src"].string() ?: "") ?: "", transfer["name"].string() ?: id, step = step(transfer))
    }

    override suspend fun delete(id: String) {
        if (id.startsWith(DIRECT)) return
        json(Request.Builder().cacheControl(CacheControl.FORCE_NETWORK).url(url("/transfer/delete")).post(formBody("id=" + HTTP.queryValue(id))).build())
    }
}
