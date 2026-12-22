package community.reel.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable

/**
 * What the debrid accounts are downloading right now, straight from each service, for the Downloads
 * screen: refreshed every few seconds while a screen is watching, and not at all otherwise.
 * Real-Debrid, AllDebrid, Premiumize and TorBox are read.
 */
class DebridTransfers(
    private val fetcher: (DebridLink) -> TorrentFetcher? = Fetchers::make,
    private val sleep: suspend (Long) -> Unit = { kotlinx.coroutines.delay(it) },
) : Observed() {
    var transfers: List<DebridTransfer> = emptyList(); private set
    /** An account that couldn't be read on the last look, and why. */
    var problems: Map<DebridService, String> = emptyMap(); private set
    /** Whether the accounts have answered at least once. */
    var loaded = false; private set

    /** The accounts to read: the app supplies them from the settings. */
    var accounts: () -> List<DebridLink> = { emptyList() }

    private var watchers = 0
    private var loop: Job? = null

    /** Every account once, of any service: yours, and any an addon's link downloads to. */
    val readable: List<DebridLink>
        get() {
            val seen = mutableSetOf<String>()
            return accounts().filter { it.isSet && fetcher(it) != null && seen.add(it.fingerprint) }
        }

    /** What the screen lists: everything still on its way or failed, and what finished lately. */
    val visible: List<DebridTransfer> get() = DebridTransfer.visible(transfers, known = FetchOrigins.hashes())

    /** A screen starts watching: the first one starts the refreshes. */
    fun watch() {
        watchers += 1
        if (loop?.isActive == true) return
        loop = Platform.scope.launch {
            while (isActive) {
                refresh()
                sleep(INTERVAL)
            }
        }
    }

    /** A screen stops watching: the last one stops the refreshes. */
    fun unwatch() {
        watchers = maxOf(0, watchers - 1)
        if (watchers > 0) return
        loop?.cancel()
        loop = null
    }

    /** One look at every account. An account that fails this once keeps what it showed before. */
    suspend fun refresh() {
        val accounts = readable
        val answers = coroutineScope {
            accounts.map { account ->
                async {
                    val api = fetcher(account)
                    account to try {
                        Result.success((api?.transfers() ?: emptyList()).map { it.copy(account = account.fingerprint) })
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        Result.failure(e)
                    }
                }
            }.awaitAll()
        }
        withContext(Platform.main) {
            val found = mutableListOf<DebridTransfer>()
            val failed = mutableMapOf<DebridService, String>()
            // Two keys for one account list the same torrents: each once.
            val seen = mutableSetOf<String>()
            for ((account, result) in answers) {
                result.onSuccess { list -> found += list.filter { seen.add(it.id) } }.onFailure { error ->
                    failed[account.service] = error.readable()
                    found += transfers.filter { it.account == account.fingerprint && seen.add(it.id) }
                }
            }
            // What the services say is done or failed is no longer downloading, whoever was watching it.
            found.filter { !it.isActive && it.hash.isNotEmpty() }.forEach {
                DownloadingMemory.clear(it.hash, it.service)
                // Finished on the account: it shows as ready from now on.
                if (it.isReady) ReadyMemory.note(it.hash, it.service)
            }
            transfers = found
            problems = failed
            loaded = true
            changed()
        }
    }

    /** Removes a torrent from its account. */
    suspend fun remove(transfer: DebridTransfer) {
        val account = readable.firstOrNull { it.fingerprint == transfer.account }
            ?: readable.firstOrNull { it.service == transfer.service } ?: return
        val api = fetcher(account) ?: return
        api.delete(transfer.torrentID)
        AddedTorrents.remove(AddedTorrents.mark(transfer.torrentID, transfer.service))
        withContext(Platform.main) {
            transfers = transfers.filterNot { it.id == transfer.id }
            changed()
        }
    }

    companion object {
        const val INTERVAL = 3_000L
    }
}

/**
 * The episode and release behind each torrent Reel fetched, by the torrent's hash, so Downloads can
 * say what a torrent is for and play it. The newest 100 are kept.
 */
object FetchOrigins {
    @Serializable
    data class Origin(val target: PlaybackTarget, val source: StreamSource, val at: Date)

    private const val KEY = "debrid.fetchOrigins"
    const val LIMIT = 100

    fun all(): Map<String, Origin> = Platform.defaults.string(KEY)?.let {
        runCatching { ReelJson.decodeFromString<Map<String, Origin>>(it) }.getOrNull()
    } ?: emptyMap()

    fun hashes(): Set<String> = all().keys

    fun note(hash: String, target: PlaybackTarget, source: StreamSource, at: java.time.Instant = now()) {
        var origins = all() + (hash.lowercase() to Origin(target, source, at))
        if (origins.size > LIMIT) origins = origins.entries.sortedByDescending { it.value.at }.take(LIMIT).associate { it.key to it.value }
        Platform.defaults.putString(KEY, ReelJson.encodeToString(origins))
    }

    fun origin(hash: String): Origin? = all()[hash.lowercase()]
}
