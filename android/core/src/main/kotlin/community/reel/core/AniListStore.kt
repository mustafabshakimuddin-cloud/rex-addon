package community.reel.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import java.time.Instant

/** What [AniListStore] asks of AniList; tests stand in for it. */
interface AniListAccount {
    suspend fun viewer(token: String): AniList.Viewer
    suspend fun list(token: String, userID: Int): List<AniList.ListEntry>
    suspend fun save(token: String, mediaID: Int, status: String?, progress: Int?, score: Int?)
}

object LiveAniListAccount : AniListAccount {
    override suspend fun viewer(token: String) = AniList.viewer(token)
    override suspend fun list(token: String, userID: Int) = AniList.list(token, userID)
    override suspend fun save(token: String, mediaID: Int, status: String?, progress: Int?, score: Int?) =
        AniList.save(token, mediaID, status, progress, score)
}

/** A change to send to AniList: only the fields set change. Kept on disk until AniList has it. */
@Serializable
data class AniListChange(val mediaID: Int, val status: String? = null, val progress: Int? = null, val score: Int? = null) {
    /** This change followed by a later one for the same title. */
    fun then(next: AniListChange) = AniListChange(mediaID, next.status ?: status,
        listOfNotNull(progress, next.progress).maxOrNull(), next.score ?: score)
}

/**
 * An AniList account per profile: its list, read on every sync, and changes made here (episodes
 * watched, titles listed, scores) sent back, queued while offline. Statuses come from AniList; the
 * library's Anime Mode shelves use them once connected.
 */
class AniListStore(private val api: AniListAccount = LiveAniListAccount) : Observed() {
    var viewer: AniList.Viewer? = null; private set
    var entries: Map<Int, AniList.ListEntry> = emptyMap(); private set
    var lastSync: Instant? = null; private set
    var syncError: String? = null; private set
    var isSyncing = false; private set
    var pending: List<AniListChange> = emptyList(); private set
    var token: AniList.Token? = null; private set
    val isConnected: Boolean get() = token != null

    private var library: Library? = null
    private var profile = Profile.default
    private val lock = Mutex()
    private val scope get() = Platform.scope
    private val defaults get() = Platform.defaults

    private val tokenKey get() = profile.key("anilist.token")
    private val viewerKey get() = profile.key("anilist.viewer")
    private val queueKey get() = profile.key("anilist.queue")
    private val listFile get() = profile.file("anilist-list")

    @Serializable private data class SavedViewer(val id: Int, val name: String, val avatar: String? = null)

    init { load() }

    /** Another profile's account, list and queue. */
    fun switchProfile(profile: Profile) {
        this.profile = profile
        load()
        changed()
    }

    private fun load() {
        token = Platform.secrets.read(tokenKey)?.let { runCatching { ReelJson.decodeFromString<AniList.Token>(it) }.getOrNull() }
        viewer = defaults.string(viewerKey)?.let { runCatching { ReelJson.decodeFromString<SavedViewer>(it) }.getOrNull() }
            ?.let { AniList.Viewer(it.id, it.name, it.avatar) }
        pending = defaults.string(queueKey)?.let { runCatching { ReelJson.decodeFromString<List<AniListChange>>(it) }.getOrNull() } ?: emptyList()
        entries = runCatching { if (listFile.exists()) ReelJson.decodeFromString<List<AniList.ListEntry>>(listFile.readText()) else emptyList() }
            .getOrDefault(emptyList()).associateBy { it.mediaID }
    }

    /** Listens to the library: episodes finished and titles listed are sent to AniList. */
    fun attach(library: Library) {
        this.library = library
        library.trackerWatched = { targets, watched -> if (watched) watched(targets) }
        library.trackerWatchlistChange = { item, included -> if (included) listed(item) }
    }

    // Connecting

    /** Finishes sign-in from the address AniList sent back. */
    suspend fun connect(redirect: String) {
        val token = AniList.token(redirect) ?: throw java.io.IOException("AniList didn't send a sign-in. Try again.")
        val viewer = api.viewer(token.accessToken)
        this.token = token
        this.viewer = viewer
        Platform.secrets.write(ReelJson.encodeToString(token), tokenKey)
        defaults.putString(viewerKey, ReelJson.encodeToString(SavedViewer(viewer.id, viewer.name, viewer.avatar)))
        syncError = null
        changed()
        sync()
    }

    fun disconnect() {
        token = null
        viewer = null
        entries = emptyMap()
        pending = emptyList()
        Platform.secrets.write("", tokenKey)
        defaults.remove(viewerKey)
        defaults.remove(queueKey)
        listFile.delete()
        changed()
    }

    // Syncing

    /** Sends what's queued, then reads the list; titles in progress join My List. */
    suspend fun sync() {
        val token = token ?: return
        val userID = viewer?.id ?: return
        lock.withLock {
            isSyncing = true
            changed()
            try {
                send(token.accessToken)
                val list = api.list(token.accessToken, userID)
                entries = list.associateBy { it.mediaID }
                runCatching { listFile.writeText(ReelJson.encodeToString(list)) }
                lastSync = now()
                syncError = null
                library?.importAnime(list.filter { it.status in IN_PROGRESS }.map { it.item })
            } catch (e: CancellationException) {
                throw e
            } catch (e: AniList.SignedOut) {
                syncError = e.readable()
                disconnect()
            } catch (e: Exception) {
                syncError = e.readable()
            } finally {
                isSyncing = false
                changed()
            }
        }
    }

    /** Sends the queue in order; a change AniList refuses outright is dropped, one that couldn't be sent waits. */
    private suspend fun send(token: String) {
        while (pending.isNotEmpty()) {
            val change = pending.first()
            try {
                api.save(token, change.mediaID, change.status, change.progress, change.score)
            } catch (e: CancellationException) {
                throw e
            } catch (e: AniList.SignedOut) {
                throw e
            } catch (e: Exception) {
                val retry = HTTP.isOffline(e) || HTTP.isTransient(e)
                if (retry) throw e
                AppLog.record("AniList", e)
            }
            pending = pending.drop(1)
            saveQueue()
        }
    }

    private fun enqueue(change: AniListChange) {
        if (!isConnected) return
        val index = pending.indexOfFirst { it.mediaID == change.mediaID }
        pending = if (index >= 0) pending.toMutableList().apply { this[index] = this[index].then(change) } else pending + change
        saveQueue()
        // What's sent is shown at once; AniList's answer at the next sync has the last word.
        entries[change.mediaID]?.let { entry ->
            entries = entries + (change.mediaID to entry.copy(status = change.status ?: entry.status,
                progress = maxOf(entry.progress, change.progress ?: 0), score = change.score ?: entry.score))
        }
        changed()
        scope.launch { flush() }
    }

    /** Sends the queue now, outside a full sync. */
    suspend fun flush() {
        val token = token ?: return
        lock.withLock {
            try {
                send(token.accessToken)
            } catch (e: CancellationException) {
                throw e
            } catch (e: AniList.SignedOut) {
                syncError = e.readable()
                disconnect()
            } catch (e: Exception) {
                syncError = e.readable()
                changed()
            }
        }
    }

    private fun saveQueue() = defaults.putString(queueKey, ReelJson.encodeToString(pending))

    // What the library says

    /** Episodes (or a film) watched here: AniList's progress moves forward, never back. */
    fun watched(targets: List<PlaybackTarget>) {
        for (target in targets) {
            val (mediaID, number) = anilistEpisode(target) ?: continue
            val entry = entries[mediaID]
            val anime = target.item.anime
            if (number == null) {
                if (entry?.status != "COMPLETED") enqueue(AniListChange(mediaID, status = "COMPLETED"))
                continue
            }
            if (entry != null && entry.progress >= number) continue
            val total = anime?.episodes ?: entry?.item?.anime?.episodes
            val finished = total != null && number >= total && (anime?.status ?: entry?.item?.anime?.status) == "FINISHED"
            val status = when {
                finished -> "COMPLETED"
                entry?.status == "REPEATING" -> "REPEATING"
                else -> "CURRENT"
            }
            enqueue(AniListChange(mediaID, status = status, progress = number))
        }
    }

    /** A title added to My List goes on AniList as Planning, unless it's already there. */
    fun listed(item: MediaItem) {
        val mediaID = anilistID(item) ?: return
        if (entries.containsKey(mediaID)) return
        enqueue(AniListChange(mediaID, status = "PLANNING"))
        if (!entries.containsKey(mediaID)) entries = entries + (mediaID to AniList.ListEntry(mediaID, "PLANNING", item = item))
    }

    /** A score out of 10 (0 removes it). */
    fun rate(item: MediaItem, score: Int) {
        val mediaID = anilistID(item) ?: return
        enqueue(AniListChange(mediaID, score = score.coerceIn(0, 10) * 10))
    }

    fun entry(item: MediaItem): AniList.ListEntry? = anilistID(item)?.let { entries[it] }

    /** The AniList entry and its own episode number for anything played: AniList titles directly, Cinemeta episodes through the mapping. */
    fun anilistEpisode(target: PlaybackTarget): Pair<Int, Int?>? {
        val item = target.item
        val episode = target.episode
        AnimeCatalog.anilistID(item)?.let { id ->
            if (episode == null || item.anime?.isFilm == true) return id to null
            return id to episode.number
        }
        val index = AnimeMappingStore.current ?: return null
        if (episode == null) return index.imdb(item.id).firstOrNull { it.type == "MOVIE" }?.anilistID?.let { it to null }
        val (entry, number) = index.entryFor(item.id, episode.season, episode.number) ?: return null
        return (entry.anilistID ?: return null) to number
    }

    fun anilistID(item: MediaItem): Int? = AnimeCatalog.anilistID(item)
        ?: AnimeMappingStore.current?.imdb(item.id)?.let(AnimeLabelLookup::mainEntry)?.anilistID

    /** AniList's own statuses, for Anime Mode's Library once connected; each list follows the content rules. */
    data class Shelves(val watching: List<MediaItem>, val planning: List<MediaItem>, val completed: List<MediaItem>,
                       val paused: List<MediaItem>, val dropped: List<MediaItem>)

    fun shelves(library: Library): Shelves {
        val all = entries.values.sortedBy { it.item.name.lowercase() }
        fun of(vararg statuses: String) = library.shown(all.filter { it.status in statuses }.map { it.item }, false)
        return Shelves(of("CURRENT", "REPEATING"), of("PLANNING"), of("COMPLETED"), of("PAUSED"), of("DROPPED"))
    }

    companion object {
        /** Statuses whose titles join My List, so Calendar and the timetable follow them. */
        val IN_PROGRESS = setOf("CURRENT", "REPEATING", "PAUSED")
    }
}
