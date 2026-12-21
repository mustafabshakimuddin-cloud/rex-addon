package community.reel.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import java.io.IOException
import java.time.Instant

/** The anime list services Reel keeps in step: each has its own ids, sign-in and API. */
enum class Tracker(val key: String, val title: String) {
    ANILIST("anilist", "AniList"),
    KITSU("kitsu", "Kitsu"),
    MAL("mal", "MyAnimeList");

    /** This service's id in a mapping entry. */
    fun id(entry: AnimeMappingEntry): Int? = when (this) {
        ANILIST -> entry.anilistID
        KITSU -> entry.kitsuID
        MAL -> entry.malID
    }

    /** This service's id for a title: from its anime info, its AniList id, or the mapping for a Cinemeta title. */
    fun mediaID(item: MediaItem): Int? {
        val index = AnimeMappingStore.current
        val anilist = AnimeCatalog.anilistID(item)
        return when (this) {
            ANILIST -> anilist
            KITSU -> item.anime?.kitsuID ?: anilist?.let { index?.anilist(it)?.kitsuID }
            MAL -> item.anime?.malID ?: anilist?.let { index?.anilist(it)?.malID }
        } ?: index?.imdb(item.id)?.let(AnimeLabelLookup::mainEntry)?.let(::id)
    }

    /**
     * The entry and its own episode number for anything played: anime titles directly, Cinemeta
     * episodes through the mapping (`S03E13` of a show can be episode 1 of a later entry). A film
     * has no number.
     */
    fun episode(target: PlaybackTarget): Pair<Int, Int?>? {
        val item = target.item
        val episode = target.episode
        if (AnimeCatalog.anilistID(item) != null) {
            val id = mediaID(item) ?: return null
            return if (episode == null || item.anime?.isFilm == true) id to null else id to episode.number
        }
        val index = AnimeMappingStore.current ?: return null
        if (episode == null) return index.imdb(item.id).firstOrNull { it.type == "MOVIE" }?.let(::id)?.let { it to null }
        val (entry, number) = index.entryFor(item.id, episode.season, episode.number) ?: return null
        return (id(entry) ?: return null) to number
    }
}

/** A signed-in account's token. AniList's lasts a year with no refresh; Kitsu's a month, refreshed. */
@Serializable
data class TrackerToken(val accessToken: String, val expiresAt: Date, val refreshToken: String? = null) {
    fun expiresWithin(days: Long, at: Instant = now()): Boolean = expiresAt.isBefore(at.plus(java.time.Duration.ofDays(days)))
}

@Serializable
data class TrackerViewer(val id: Int, val name: String, val avatar: String? = null)

/** One title on someone's list. */
@Serializable
data class TrackerEntry(
    /** The service's own id for the title. */
    val mediaID: Int,
    /** AniList's words for every service: CURRENT, PLANNING, COMPLETED, DROPPED, PAUSED, REPEATING. */
    val status: String,
    val progress: Int = 0,
    /** 0–100, whatever scale the account shows. */
    val score: Int = 0,
    val item: MediaItem,
)

/** The service refused the token: signed out, or it expired. */
class TrackerSignedOut(tracker: Tracker) : IOException("${tracker.title} signed this app out. Connect again in Settings.")

/** What [TrackerStore] asks of a service; tests stand in for it. */
interface TrackerAccount {
    val tracker: Tracker
    suspend fun viewer(token: String): TrackerViewer
    suspend fun list(token: String, userID: Int): List<TrackerEntry>
    suspend fun save(token: String, userID: Int, mediaID: Int, status: String?, progress: Int?, score: Int?)
    /** A fresh token before this one ends, for services that hand out refresh tokens. */
    suspend fun refresh(token: TrackerToken): TrackerToken? = null
}

object AniListAccount : TrackerAccount {
    override val tracker = Tracker.ANILIST
    override suspend fun viewer(token: String) = AniList.viewer(token)
    override suspend fun list(token: String, userID: Int) = AniList.list(token, userID)
    override suspend fun save(token: String, userID: Int, mediaID: Int, status: String?, progress: Int?, score: Int?) =
        AniList.save(token, mediaID, status, progress, score)
}

/** A change to send: only the fields set change. Kept on disk until the service has it. */
@Serializable
data class TrackerChange(val mediaID: Int, val status: String? = null, val progress: Int? = null, val score: Int? = null) {
    /** This change followed by a later one for the same title. */
    fun then(next: TrackerChange) = TrackerChange(mediaID, next.status ?: status,
        listOfNotNull(progress, next.progress).maxOrNull(), next.score ?: score)
}

/**
 * An anime list account per profile: its list, read on every sync, and changes made here (episodes
 * watched, titles listed, scores) sent back, queued while offline. Statuses come from the service;
 * the library's Anime Mode shelves use them once connected.
 */
class TrackerStore(private val api: TrackerAccount = AniListAccount) : Observed() {
    val tracker: Tracker get() = api.tracker
    var viewer: TrackerViewer? = null; private set
    var entries: Map<Int, TrackerEntry> = emptyMap(); private set
    var lastSync: Instant? = null; private set
    var syncError: String? = null; private set
    var isSyncing = false; private set
    var pending: List<TrackerChange> = emptyList(); private set
    var token: TrackerToken? = null; private set
    val isConnected: Boolean get() = token != null

    private var library: Library? = null
    private var profile = Profile.default
    private val lock = Mutex()
    /** Moves on every profile switch and sign-out, so work begun for one account never lands in another's. */
    private var generation = 0
    private val scope get() = Platform.scope
    private val defaults get() = Platform.defaults

    private val tokenKey get() = profile.key("${tracker.key}.token")
    private val viewerKey get() = profile.key("${tracker.key}.viewer")
    private val queueKey get() = profile.key("${tracker.key}.queue")
    private val listFile get() = profile.file("${tracker.key}-list")

    init { load() }

    /** Another profile's account, list and queue. */
    fun switchProfile(profile: Profile) {
        generation++
        isSyncing = false
        this.profile = profile
        load()
        changed()
    }

    private fun load() {
        token = Platform.secrets.read(tokenKey)?.let { runCatching { ReelJson.decodeFromString<TrackerToken>(it) }.getOrNull() }
        viewer = defaults.string(viewerKey)?.let { runCatching { ReelJson.decodeFromString<TrackerViewer>(it) }.getOrNull() }
        pending = defaults.string(queueKey)?.let { runCatching { ReelJson.decodeFromString<List<TrackerChange>>(it) }.getOrNull() } ?: emptyList()
        entries = runCatching { if (listFile.exists()) ReelJson.decodeFromString<List<TrackerEntry>>(listFile.readText()) else emptyList() }
            .getOrDefault(emptyList()).associateBy { it.mediaID }
        lastSync = null
        syncError = null
    }

    /** Listens to the library, beside any other tracker: episodes finished and titles listed are sent. */
    fun attach(library: Library) {
        this.library = library
        val watchedBefore = library.trackerWatched
        val listedBefore = library.trackerWatchlistChange
        library.trackerWatched = { targets, watched -> watchedBefore?.invoke(targets, watched); if (watched) watched(targets) }
        library.trackerWatchlistChange = { item, included -> listedBefore?.invoke(item, included); if (included) listed(item) }
    }

    // Connecting

    /** Finishes sign-in with the token the service gave. */
    suspend fun connect(token: TrackerToken) {
        val generation = generation
        val viewer = api.viewer(token.accessToken)
        // The profile changed while the service answered: this sign-in isn't the new profile's.
        if (generation != this.generation) return
        store(token)
        this.viewer = viewer
        defaults.putString(viewerKey, ReelJson.encodeToString(viewer))
        syncError = null
        changed()
        sync()
    }

    private fun store(token: TrackerToken) {
        this.token = token
        Platform.secrets.write(ReelJson.encodeToString(token), tokenKey)
    }

    fun disconnect() {
        generation++
        isSyncing = false
        token = null
        viewer = null
        entries = emptyMap()
        pending = emptyList()
        lastSync = null
        Platform.secrets.write("", tokenKey)
        defaults.remove(viewerKey)
        defaults.remove(queueKey)
        listFile.delete()
        changed()
    }

    /** The token to use: refreshed first when it ends within a day and the service can refresh it. */
    private suspend fun usableToken(): String? {
        val token = token ?: return null
        if (token.refreshToken != null && token.expiresWithin(1)) {
            val generation = generation
            val fresh = api.refresh(token)
            if (fresh != null && generation == this.generation) { store(fresh); return fresh.accessToken }
        }
        return token.accessToken
    }

    // Syncing

    /** Sends what's queued, then reads the list; titles in progress join My List. */
    suspend fun sync() {
        if (token == null) return
        val userID = viewer?.id ?: return
        lock.withLock {
            val generation = generation
            isSyncing = true
            changed()
            try {
                val token = usableToken() ?: return@withLock
                send(token, userID, generation)
                val list = api.list(token, userID)
                // Another profile or a sign-out since: this list isn't for the account now in use.
                if (generation != this.generation) return@withLock
                entries = list.associateBy { it.mediaID }
                runCatching { listFile.writeText(ReelJson.encodeToString(list)) }
                lastSync = now()
                syncError = null
                library?.importAnime(list.filter { it.status in IN_PROGRESS }.map { it.item })
            } catch (e: CancellationException) {
                throw e
            } catch (e: TrackerSignedOut) {
                if (generation == this.generation) {
                    disconnect()
                    syncError = e.readable()
                }
            } catch (e: Exception) {
                if (generation == this.generation) syncError = e.readable()
            } finally {
                if (generation == this.generation) isSyncing = false
                changed()
            }
        }
    }

    /** Sends the queue in order; a change the service refuses outright is dropped, one that couldn't be sent waits. */
    private suspend fun send(token: String, userID: Int, generation: Int = this.generation) {
        while (generation == this.generation && pending.isNotEmpty()) {
            val change = pending.first()
            try {
                api.save(token, userID, change.mediaID, change.status, change.progress, change.score)
            } catch (e: CancellationException) {
                throw e
            } catch (e: TrackerSignedOut) {
                throw e
            } catch (e: Exception) {
                if (HTTP.isOffline(e) || HTTP.isTransient(e)) throw e
                AppLog.record(tracker.title, e)
            }
            if (generation != this.generation) return
            // A newer change for the same title merged in while this one was sent stays, to go next.
            if (pending.firstOrNull() == change) pending = pending.drop(1)
            saveQueue()
        }
    }

    private fun enqueue(change: TrackerChange) {
        if (!isConnected) return
        val index = pending.indexOfFirst { it.mediaID == change.mediaID }
        pending = if (index >= 0) pending.toMutableList().apply { this[index] = this[index].then(change) } else pending + change
        saveQueue()
        // What's sent is shown at once; the service's answer at the next sync has the last word.
        entries[change.mediaID]?.let { entry ->
            entries = entries + (change.mediaID to entry.copy(status = change.status ?: entry.status,
                progress = maxOf(entry.progress, change.progress ?: 0), score = change.score ?: entry.score))
        }
        changed()
        scope.launch { flush() }
    }

    /** Sends the queue now, outside a full sync. */
    suspend fun flush() {
        if (token == null) return
        val userID = viewer?.id ?: return
        lock.withLock {
            val generation = generation
            try {
                send(usableToken() ?: return@withLock, userID, generation)
            } catch (e: CancellationException) {
                throw e
            } catch (e: TrackerSignedOut) {
                if (generation == this.generation) {
                    disconnect()
                    syncError = e.readable()
                }
            } catch (e: Exception) {
                if (generation == this.generation) {
                    syncError = e.readable()
                    changed()
                }
            }
        }
    }

    private fun saveQueue() = defaults.putString(queueKey, ReelJson.encodeToString(pending))

    // What the library says

    /** Episodes (or a film) watched here: progress moves forward, never back. */
    fun watched(targets: List<PlaybackTarget>) {
        for (target in targets) {
            val (mediaID, number) = tracker.episode(target) ?: continue
            val entry = entries[mediaID]
            val anime = target.item.anime
            if (number == null) {
                if (entry?.status != "COMPLETED") enqueue(TrackerChange(mediaID, status = "COMPLETED"))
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
            enqueue(TrackerChange(mediaID, status = status, progress = number))
        }
    }

    /** A title added to My List goes on the list as Planning, unless it's already there. */
    fun listed(item: MediaItem) {
        val mediaID = tracker.mediaID(item) ?: return
        if (entries.containsKey(mediaID) || !isConnected) return
        enqueue(TrackerChange(mediaID, status = "PLANNING"))
        entries = entries + (mediaID to TrackerEntry(mediaID, "PLANNING", item = item))
    }

    /** A score out of 10 (0 removes it). */
    fun rate(item: MediaItem, score: Int) {
        val mediaID = tracker.mediaID(item) ?: return
        enqueue(TrackerChange(mediaID, score = score.coerceIn(0, 10) * 10))
    }

    fun entry(item: MediaItem): TrackerEntry? = tracker.mediaID(item)?.let { entries[it] }

    fun canTrack(item: MediaItem): Boolean = isConnected && tracker.mediaID(item) != null

    /** The service's own statuses, for Anime Mode's Library once connected; each list follows the content rules. */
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
