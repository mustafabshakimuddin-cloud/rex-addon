package community.reel.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import java.time.Instant

/**
 * Releases sent to Real-Debrid without playing them: it fetches each in turn, and an alert says
 * when one is ready to play instantly. Two at a time; the rest wait. Kept on disk, and picked up
 * again after a restart (Real-Debrid keeps fetching meanwhile, and the same torrent is found again).
 */
class DebridQueue(
    private val api: (String) -> DebridTorrents = { RealDebridTorrents(it) },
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
    )

    var items: List<Item> = load(); private set
    /** Told when an item is ready to play. */
    var onReady: ((Item) -> Unit)? = null

    private var key: String = ""
    private val jobs = mutableMapOf<String, Job>()
    private val fetches = mutableMapOf<String, DebridFetch>()
    private val scope get() = Platform.scope

    val active: List<Item> get() = items.filter { it.status == Status.WAITING || it.status == Status.FETCHING }

    /** Starts any waiting items (after launch, or once a key is set). */
    fun resume(debridKey: String) {
        key = debridKey.trim()
        if (key.isNotEmpty()) pump()
    }

    /** Adds a release; the same file twice is one item. */
    fun add(target: PlaybackTarget, source: StreamSource) {
        if (items.any { it.source.fileKey == source.fileKey && it.status != Status.FAILED }) return
        items = listOf(Item("${source.fileKey}@${Instant.now().toEpochMilli()}", target, source)) + items.filterNot { it.source.fileKey == source.fileKey }
        save()
        pump()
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
        if (key.isEmpty()) return
        val running = items.count { it.status == Status.FETCHING && jobs[it.id]?.isActive == true }
        val startable = items.filter { (it.status == Status.WAITING || it.status == Status.FETCHING) && jobs[it.id]?.isActive != true }
            .sortedBy { it.addedAt }.take(maxOf(0, MAX_AT_ONCE - running))
        for (item in startable) start(item)
    }

    private fun start(item: Item) {
        update(item.id) { it.copy(status = Status.FETCHING, error = null) }
        // Nobody is waiting at a screen: a slow release gets half an hour before it counts as stalled.
        val fetch = DebridFetch(api(key), item.source, episode = item.target.episode?.number,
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
