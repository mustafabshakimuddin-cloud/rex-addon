package community.reel.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import java.time.Instant

/**
 * Releases sent to a debrid account without playing them: it fetches each in turn, and an alert
 * says when one is ready to play instantly. Two at a time; the rest wait. Kept on disk, and picked
 * up again after a restart (the service keeps fetching meanwhile, and the same torrent is found
 * again). Each goes to the first account that can fetch, unless it's already cached on another.
 */
class DebridQueue(
    private val fetcher: (DebridLink) -> TorrentFetcher? = Fetchers::make,
    private val sleep: suspend (Long) -> Unit = { kotlinx.coroutines.delay(it) },
) : Observed() {
    @Serializable enum class Status { WAITING, FETCHING, READY, FAILED }

    @Serializable
    data class Item(
        val id: String,
        val target: PlaybackTarget,
        val source: StreamSource,
        val status: Status = Status.WAITING,
        /** 0–100 while fetching. */
        val percent: Double = 0.0,
        val speed: Long? = null,
        val error: String? = null,
        val addedAt: Date = now(),
        /** The account fetching it, chosen when it starts. */
        val service: DebridService? = null,
    )

    var items: List<Item> = load(); private set
    /** Told when an item is ready to play. */
    var onReady: ((Item) -> Unit)? = null

    private var accounts: List<DebridLink> = emptyList()
    private val jobs = mutableMapOf<String, Job>()
    private val fetches = mutableMapOf<String, DebridFetch>()
    private val scope get() = Platform.scope

    val active: List<Item> get() = items.filter { it.status == Status.WAITING || it.status == Status.FETCHING }

    /** Starts any waiting items (after launch, or once an account is set), with these accounts. */
    fun resume(fetchAccounts: List<DebridLink>) {
        accounts = fetchAccounts.filter { it.isSet && it.service.canFetch }
        pump()
    }

    /** The account a release would go to: one that has it cached, else the first. */
    fun accountFor(source: StreamSource): DebridLink? = accounts.firstOrNull { it.service in source.cachedOn } ?: accounts.firstOrNull()

    /**
     * Adds a release; the same file twice is one item. Two episodes of one pack are two files. With
     * [service], it goes to that account: the one already fetching it.
     */
    fun add(target: PlaybackTarget, source: StreamSource, service: DebridService? = null) {
        if (items.any { it.source.fileKey == source.fileKey && it.status != Status.FAILED }) return
        items = listOf(Item("${source.fileKey}@${Instant.now().toEpochMilli()}", target, source, service = service)) +
            items.filterNot { it.source.fileKey == source.fileKey }
        save()
        pump()
    }

    /**
     * A release the waiting screen was fetching (Play When Ready) when something else started
     * playing: the queue carries on watching it on the same account, and says when it's ready.
     */
    fun adopt(target: PlaybackTarget, source: StreamSource, service: DebridService, fetchAccounts: List<DebridLink>) {
        if (accounts.isEmpty()) resume(fetchAccounts)
        add(target, source, service)
    }

    /** Stops an item, and removes the torrent if Reel added it and it isn't finished. */
    fun remove(id: String) {
        val item = items.firstOrNull { it.id == id } ?: return
        jobs.remove(id)?.cancel()
        val fetch = fetches.remove(id)
        items = items.filterNot { it.id == id }
        save()
        // A release that isn't ready yet goes from the account too, if Reel added it.
        if (item.status != Status.READY && fetch != null) scope.launch { runCatching { fetch.forget() } }
        pump()
    }

    fun retry(id: String) {
        update(id) { it.copy(status = Status.WAITING, error = null, percent = 0.0) }
        pump()
    }

    /** Ready and failed items go; what's still fetching stays. */
    fun clearFinished() {
        items = items.filter { it.status == Status.WAITING || it.status == Status.FETCHING }
        save()
    }

    private fun pump() {
        if (accounts.isEmpty()) return
        val running = items.count { it.status == Status.FETCHING && jobs[it.id]?.isActive == true }
        val startable = items.filter { (it.status == Status.WAITING || it.status == Status.FETCHING) && jobs[it.id]?.isActive != true }
            .sortedBy { it.addedAt }.take(maxOf(0, MAX_AT_ONCE - running))
        for (item in startable) start(item)
    }

    private fun start(item: Item) {
        // An item keeps the account it started on, so a restart finds the same torrent again.
        val account = item.service?.let { service -> accounts.firstOrNull { it.service == service } } ?: accountFor(item.source)
        val api = account?.let(fetcher)
        if (account == null || api == null) {
            update(item.id) { it.copy(status = Status.FAILED, error = "%s isn't set up any more.".format(item.service?.title ?: "The debrid service")) }
            return
        }
        update(item.id) { it.copy(status = Status.FETCHING, error = null, service = account.service) }
        item.source.infoHash?.let { FetchOrigins.note(it, item.target, item.source) }
        // Nobody is waiting at a screen: a slow release gets half an hour before it counts as stalled.
        val fetch = DebridFetch(api, item.source, episode = item.target.episode?.number,
            stallAfter = java.time.Duration.ofMinutes(30), interval = 10_000, sleep = sleep)
        fetches[item.id] = fetch
        jobs[item.id] = scope.launch {
            try {
                fetch.run { state ->
                    if (state is DebridFetch.State.Downloading) update(item.id) { it.copy(percent = state.percent, speed = state.speed) }
                }
                update(item.id) { it.copy(status = Status.READY, percent = 100.0, speed = null) }
                items.firstOrNull { it.id == item.id }?.let { onReady?.invoke(it) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                update(item.id) { it.copy(status = Status.FAILED, error = e.readable(), speed = null) }
            } finally {
                jobs.remove(item.id)
                fetches.remove(item.id)
                pump()
            }
        }
    }

    private fun update(id: String, change: (Item) -> Item) {
        items = items.map { if (it.id == id) change(it) else it }
        save()
    }

    private fun save() {
        Platform.defaults.putString(KEY, ReelJson.encodeToString(items.take(100)))
        changed()
    }

    private fun load(): List<Item> = Platform.defaults.string(KEY)?.let {
        runCatching { ReelJson.decodeFromString<List<Item>>(it) }.getOrNull()
    } ?: emptyList()

    companion object {
        const val MAX_AT_ONCE = 2
        private const val KEY = "debrid.queue"
    }
}
