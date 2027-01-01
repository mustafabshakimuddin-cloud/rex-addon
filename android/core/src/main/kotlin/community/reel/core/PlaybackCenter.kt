package community.reel.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.IOException
import java.time.Duration
import java.time.Instant
import java.util.UUID

/** What the player opens with: a resolved, directly playable address. */
data class PlayerSession(
    val target: PlaybackTarget,
    val url: String,
    val source: StreamSource,
    val startAt: Double?,
    /** What to try next, in order, if this source fails before its first picture. Empty for a hand-picked source. */
    val alternates: List<StreamSource> = emptyList(),
    val isLocal: Boolean = false,
    /** Downloaded subtitle files to add as tracks, for offline copies. */
    val localSubtitles: List<String> = emptyList(),
    /** A file from the debrid account's own list: no history, resume point or scrobble. */
    val isCloud: Boolean = false,
    /** Sent to this TV by a phone, which keeps the history and everything it takes to get a link. */
    val cast: community.reel.core.cast.CastPlay? = null,
    val id: String = UUID.randomUUID().toString(),
)

class NoSourcesException(val any: Boolean) : IOException(
    if (any) "Releases were found, but none can stream right now. Try the Sources list or relax the filters in Settings."
    else "No releases were found for this title yet.",
)

object PlaybackErrors {
    /** What to tell the user, with the network named when it is the cause, and no key in sight. */
    fun describe(error: Throwable): String =
        if (HTTP.isOffline(error)) "You seem to be offline. Check your connection and try again." else error.readable()
}

/**
 * Turns "play this" into a running player: find sources across the user's addons,
 * rank them by what has actually played before, resolve the best through the debrid service
 * (falling back to the next if one fails, before or after the player opens), and present it.
 */
class PlaybackCenter(val memory: SourceMemory, val downloads: DownloadStore) : Observed() {
    var session: PlayerSession? = null
        set(value) {
            // An episode playing from a pack: the next one comes from the same pack first.
            val source = value?.source
            if (source != null && source.isPack && value.target.episode != null) source.infoHash?.let { PlayedPacks.note(it) }
            // Connected to a TV: it plays there instead of here.
            if (value != null && playElsewhere?.invoke(value) == true) return
            field = value
            changed()
        }
    /** Takes a video that is ready to play and plays it on a TV. False when none is connected. */
    var playElsewhere: ((PlayerSession) -> Boolean)? = null
    /** Where the player on screen is, in seconds, for moving it to a TV. */
    var playerPosition: (() -> Double)? = null
    var preparing: PlaybackTarget? = null; private set
    var errorMessage: String? = null
        set(value) { field = value; changed() }
    /** Why the release you picked didn't play, shown at the top of the list it reopens. */
    var listNotice: String? = null
        set(value) { field = value; changed() }
    var needsDebridSetup = false
        set(value) { field = value; changed() }
    /** Set to show the source list for a title. */
    var choosingSource: PlaybackTarget? = null
        set(value) { field = value; changed() }
    /** Shown briefly over the player while a failed source is being replaced. */
    var fallbackNotice: String? = null; private set
    /** Whether the source picked from that list should start over rather than resume. */
    var chooseFromStart = false; private set

    /** A release a debrid service is fetching before it can play: what the waiting screen shows. */
    data class Fetching(
        val target: PlaybackTarget,
        val source: StreamSource,
        val state: DebridFetch.State,
        /** The service doing it, for the screen's wording. */
        val service: DebridService = DebridService.REALDEBRID,
        /** "Play when ready": the screen is gone, the fetch carries on, and an alert says when it's done. */
        val hidden: Boolean = false,
        /** Shown when a release stalled or failed and the next one is being tried. */
        val notice: String? = null,
    )

    var fetching: Fetching? = null
        set(value) { field = value; changed() }
    private var fetchJob: Job? = null
    private var currentFetch: DebridFetch? = null
    /** Episodes being prepared ahead, by video id: at most two at once. */
    private val preparing2 = mutableMapOf<String, Job>()
    /** Told when a fetch the user stepped away from is ready (title, playable target). */
    var onFetchReady: ((PlaybackTarget, DebridService) -> Unit)? = null
    /**
     * Told when a fetch the user stepped away from has to give way to something else that plays:
     * the app hands it to the debrid queue, which keeps watching it and says when it's ready.
     */
    var onFetchHandOff: ((PlaybackTarget, StreamSource, DebridService) -> Unit)? = null

    /** Fetches the first bytes of a likely pick, so Play starts at once. The player supplies it. */
    var prewarm: (suspend (String) -> Unit)? = null
    /** Opens a file and reads its real format. The player supplies it. */
    var verifier: (suspend (String) -> SourceVerification)? = null

    private var work: Job? = null
    private val prefetchJobs = mutableMapOf<String, Job>()
    private data class CachedSources(val query: SourceQuery, var sources: List<StreamSource>, val at: Instant)
    // Read and written from more than one coroutine at a time.
    private val sourceCache = java.util.concurrent.ConcurrentHashMap<String, CachedSources>()
    private val resolvedCache = java.util.concurrent.ConcurrentHashMap<String, Pair<String, Instant>>()
    /** Counts searches per title: only the newest one writes its timings and the cache. */
    private val sourceSearches = java.util.concurrent.ConcurrentHashMap<String, Int>()
    /** Run once the player has finished closing, instead of guessing how long that takes. */
    private var afterDismiss: (() -> Unit)? = null
    private val scope get() = Platform.scope

    companion object {
        private const val MAX_ATTEMPTS = 3
        /** How long a release nobody is waiting for at the screen may go without progress. */
        val UNWATCHED_STALL: Duration = Duration.ofMinutes(30)
        private const val READY_RETRIES = 4
        private const val MAX_PREPARING = 2

        /**
         * Whether Reel plays this release through a debrid account's own API rather than the
         * addon's link: a bare torrent, or one the addon's own service hasn't cached, when an
         * account can fetch it.
         */
        fun canFetch(source: StreamSource, settings: AppSettings): Boolean =
            source.infoHash != null && (source.isBareTorrent || !source.isCached) && accountsFor(source, settings).isNotEmpty()

        /** Whether a release can be picked at all: it has a link, or a debrid account can turn its torrent into one. */
        fun canPlay(source: StreamSource, settings: AppSettings): Boolean = source.isPlayable || canFetch(source, settings)

        /**
         * The accounts to try for a release, in order: those that said they have it, then the
         * others that can fetch, in your order.
         */
        fun accountsFor(source: StreamSource, settings: AppSettings): List<DebridLink> {
            val accounts = settings.fetchAccounts
            return accounts.filter { it.service in source.cachedOn } + accounts.filter { it.service !in source.cachedOn }
        }

        /**
         * What a title's sources are searched with. With Instant only off, or for anime in Anime
         * Mode, releases no service has cached yet are listed too, to be fetched; those no one
         * shares are left out.
         */
        fun sourceQuery(target: PlaybackTarget, settings: AppSettings, library: Library): SourceQuery {
            val query = settings.sourceQuery
            val fetches = settings.fetchAccounts.isNotEmpty() && (!settings.cachedOnly || library.animeOnly && library.isAnimeTitle(target.item))
            return if (fetches) query.copy(rules = query.rules.copy(cachedOnly = false), includesUncached = true) else query
        }

        /** Whether this play should wait for releases to download, or only take ones ready now. */
        fun fetchesUncached(query: SourceQuery) = !query.rules.cachedOnly

        /**
         * A picked addon release whose link says it's still downloading can be watched on an account
         * instead: it names its torrent, and an account here can fetch.
         */
        fun canWait(source: StreamSource, accounts: List<DebridLink>): Boolean = source.infoHash != null && accounts.isNotEmpty()

        /** The release as a torrent to watch on the account until it's ready. */
        fun waiting(source: StreamSource): StreamSource = source.copy(cached = false, url = null)

        /**
         * The debrid account an addon's link was made for, read from the link itself: Torrentio-style
         * links name the service and key (`/resolve/realdebrid/KEY/…`), Comet's carry its settings.
         * Used only on this device, to follow that link's download when no account is set up in Reel.
         */
        fun linkAccount(source: StreamSource): DebridLink? {
            val url = source.url ?: return null
            val path = runCatching { java.net.URI(url).rawPath }.getOrNull() ?: return null
            val parts = path.split('/').filter { it.isNotEmpty() }.map { runCatching { java.net.URLDecoder.decode(it.replace("+", "%2B"), "UTF-8") }.getOrDefault(it) }
            val index = parts.indexOf("resolve")
            var found: DebridLink? = null
            if (index >= 0 && parts.size > index + 2) {
                DebridService.of(parts[index + 1].lowercase())?.let { found = DebridLink(it, parts[index + 2]) }
            } else {
                for (part in parts) {
                    val config = Addons.cometConfig(part) ?: continue
                    val service = DebridService.of(config["debridService"].string()?.lowercase()) ?: continue
                    val key = config["debridApiKey"].string() ?: continue
                    found = DebridLink(service, key)
                    break
                }
            }
            return found?.takeIf { it.isSet && Fetchers.make(it) != null }
        }

        /** Where to watch a picked addon release download: your accounts, the addon's own service first, or else the account its link was made for. */
        fun waitAccounts(source: StreamSource, mine: List<DebridLink>): List<DebridLink> {
            val ordered = accounts(mine, preferring = source.debridTag)
            // The account the link was made for is the one already downloading it: watched there
            // first, rather than added again to another service of yours.
            val link = linkAccount(source)
            if (link != null && ordered.none { it.service == link.service }) return listOf(link) + ordered
            return ordered
        }

        /** The account the addon used goes first: it already has the torrent. */
        fun accounts(accounts: List<DebridLink>, preferring: String?): List<DebridLink> {
            val service = DebridService.fromTag(preferring) ?: return accounts
            return accounts.filter { it.service == service } + accounts.filter { it.service != service }
        }

        /** A debrid service won't serve the release because it was taken down after a copyright claim. */
        fun isRefusal(e: Throwable): Boolean =
            (e is DebridError && e.isRefusedFile) || (e is ResolveException && e.error == ResolveError.Infringement)
        private val SOURCE_LIFETIME = Duration.ofMinutes(10)
        private val RESOLVED_LIFETIME = Duration.ofMinutes(30)
    }

    private fun setPreparing(value: PlaybackTarget?) { preparing = value; changed() }
    private fun setNotice(value: String?) { fallbackNotice = value; changed() }

    // Sources

    /**
     * Every source for a title, from a ten-minute cache when the same search ran recently. With
     * [onUpdate], the list so far is passed on as each addon or extension answers. Releases every
     * service that could play them has refused are left out.
     */
    suspend fun sources(target: PlaybackTarget, query: SourceQuery, refresh: Boolean = false,
                        onTiming: ((List<SourceTiming>) -> Unit)? = null,
                        onUpdate: (suspend (List<StreamSource>) -> Unit)? = null): List<StreamSource> {
        if (!refresh) cachedSources(target, query)?.let { return it }
        val lookup = target.sourceLookup
        val extensionQuery = if (query.extensions.isEmpty()) null else ExtensionQuery.make(target)
        // Each release carries the episode it was found for, so a pack's file is that episode's.
        val episode = target.episode
        val partial: (suspend (List<StreamSource>) -> Unit)? = onUpdate?.let { report ->
            { list -> report(DownloadingMemory.mark(withoutRefused(list).map { it.forEpisode(episode) })) }
        }
        val key = target.videoID
        val search = sourceSearches.merge(key, 1) { a, b -> a + b } ?: 1
        sourceTimings[key] = emptyList()
        val timing: suspend (SourceTiming) -> Unit = { entry ->
            // An older search still answering doesn't mix its times into the newer one's.
            if (sourceSearches[key] == search) {
                val list = sourceTimings.compute(key) { _, old -> SourceTiming.adding(entry, old ?: emptyList()) } ?: emptyList()
                onTiming?.invoke(list)
            }
        }
        val found = withoutRefused(SourceFinder.find(lookup.kind, lookup.videoID, query, extensionQuery, onUpdate = partial, onTiming = timing))
            .map { it.forEpisode(episode) }
        if (sourceSearches[key] == search) {
            sourceCache[target.videoID] = CachedSources(query, found, now())
            if (sourceCache.size > 40) sourceCache.minByOrNull { it.value.at }?.key?.let { sourceCache.remove(it) }
        }
        return DownloadingMemory.mark(found)
    }

    /** How long each addon and extension took in the latest search for a title (by video ID). */
    private val sourceTimings = java.util.concurrent.ConcurrentHashMap<String, List<SourceTiming>>()

    fun sourceTimings(target: PlaybackTarget): List<SourceTiming> = sourceTimings[target.videoID] ?: emptyList()

    fun cachedSources(target: PlaybackTarget, query: SourceQuery): List<StreamSource>? {
        val cached = sourceCache[target.videoID] ?: return null
        if (cached.query != query || Duration.between(cached.at, now()) >= SOURCE_LIFETIME) return null
        return DownloadingMemory.mark(withoutRefused(cached.sources))
    }

    private fun withoutRefused(list: List<StreamSource>) = RefusedReleases.filter(list, fetchAccounts().map { it.service })

    /** A debrid service refused this release over a copyright claim: it isn't offered on that service again. */
    private fun noteRefused(source: StreamSource, service: DebridService?) {
        val hash = source.infoHash ?: return
        service ?: return
        RefusedReleases.note(hash, service)
        refusedHere()
    }

    /** Takes refused releases out of the lists already found, so the source list doesn't offer them again. */
    private fun refusedHere() {
        val refused = RefusedReleases.snapshot()
        val services = fetchAccounts().map { it.service }
        sourceCache.values.forEach { it.sources = RefusedReleases.filter(it.sources, services, refused) }
    }

    /**
     * The final address of a source, reused for half an hour on the same debrid account: resolving
     * twice adds the same torrent to the account twice.
     */
    suspend fun resolve(source: StreamSource, account: String, fresh: Boolean = false): String {
        val key = account + "|" + source.fileKey
        val hit = resolvedCache[key]
        if (!fresh && hit != null && Duration.between(hit.second, now()) < RESOLVED_LIFETIME) return hit.first
        val url = if (source.isBareTorrent) instant(source, fetchAccounts()) else resolveLink(source)
        resolvedCache[key] = url to now()
        return url
    }

    /** How long to wait between asks when a ready release is still being moved into the account. */
    var readyRetryDelay = 2_000L

    /**
     * An addon's link, followed to the file. A release marked ready can still answer "downloading"
     * for a moment while the service moves it into the account (Real-Debrid does, now and then):
     * it is asked again a few times, about 8 seconds in all, before that counts.
     */
    private suspend fun resolveLink(source: StreamSource): String {
        var tries = 0
        while (true) {
            try {
                val url = StreamResolver.resolve(source)
                // Remembered, so the same torrent shows as ready from an addon that can't say.
                if (source.isCached) source.infoHash?.let { hash -> DebridService.fromTag(source.debridTag)?.let { ReadyMemory.note(hash, it) } }
                return url
            } catch (e: ResolveException) {
                if (e.error == ResolveError.Infringement) noteRefused(source, DebridService.fromTag(source.debridTag))
                if (e.error == ResolveError.Downloading && source.isCached && tries >= READY_RETRIES) {
                    // Marked ready, but the service is still downloading it: don't show it as ready again.
                    source.infoHash?.let { hash -> DebridService.fromTag(source.debridTag)?.let { ReadyMemory.forget(hash, it) } }
                }
                if (e.error != ResolveError.Downloading || !source.isCached || tries >= READY_RETRIES) throw e
                tries++
                delay(readyRetryDelay)
            }
        }
    }

    /** The accounts that can turn a bare torrent into a link, in your order. The app supplies them from the settings. */
    var fetchAccounts: () -> List<DebridLink> = { emptyList() }

    /** A bare torrent that's ready on an account: its link, without waiting for a download. */
    private suspend fun instant(source: StreamSource, accounts: List<DebridLink>): String {
        val ordered = accounts.filter { it.service in source.cachedOn } + accounts.filter { it.service !in source.cachedOn }
        var last: Exception = ResolveException(ResolveError.NotCached)
        for (account in ordered) {
            val fetcher = Fetchers.make(account) ?: continue
            try {
                return DebridFetch(fetcher, source, instantOnly = true).run()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (isRefusal(e)) noteRefused(source, account.service)
                last = e
            }
        }
        throw last
    }

    private fun forgetResolved(source: StreamSource) {
        resolvedCache.keys.filter { it.endsWith("|" + source.fileKey) }.forEach { resolvedCache.remove(it) }
    }

    /**
     * Called by a title page: look up its sources now so Play and the source list don't wait.
     * With "Get streams ready" on, also resolve the likely pick and fetch its first bytes. A second
     * after the page opens, so flicking through titles doesn't search for each one.
     */
    fun prefetch(target: PlaybackTarget, settings: AppSettings, library: Library, immediately: Boolean = false, prepare: Boolean? = null,
                 preferPack: String? = null) {
        if (!settings.canFindSources) return
        // The same search Play and the source list run, so they find it cached.
        val query = sourceQuery(target, settings, library)
        val shouldPrepare = prepare ?: settings.prepareAhead
        val account = settings.accountFingerprint
        val preferences = settings.sourcePreferences(AnimeCatalog.anilistID(target.item) != null)
        prefetchJobs.remove(target.videoID)?.cancel()
        prefetchJobs[target.videoID] = scope.launch {
            if (!immediately) delay(1000)
            val all = runCatching { sources(target, query) }.getOrNull() ?: return@launch
            if (!shouldPrepare) return@launch
            val top = SourceRanker.rank(all, memory, preferences = preferences, preferPack = preferPack).firstOrNull { it.isCached } ?: return@launch
            val url = runCatching { resolve(top, account) }.getOrNull() ?: return@launch
            runCatching { prewarm?.invoke(url) }
        }
    }

    /** The title page closed before its prefetch ran: don't search for it. */
    fun cancelPrefetch(target: PlaybackTarget) {
        prefetchJobs.remove(target.videoID)?.cancel()
    }

    /** Opens the file and reads its real format, then remembers the answer for the source list. */
    suspend fun verify(source: StreamSource, settings: AppSettings): SourceVerification {
        val verifier = verifier ?: throw IOException("Checking a file isn't available on this device.")
        val url = resolve(source, settings.accountFingerprint)
        val verification = verifier(url)
        memory.store(verification, source)
        return verification
    }

    // Downloading

    /** Saves a title for offline viewing: the source given, or the one Play would have picked under the download size limit. */
    fun download(target: PlaybackTarget, settings: AppSettings, source: StreamSource? = null) {
        if (!settings.canFindSources) { needsDebridSetup = true; return }
        val query = settings.downloadQuery
        val account = settings.accountFingerprint
        val preferences = settings.sourcePreferences
        val options = DownloadStore.Options.from(settings)
        scope.launch {
            try {
                val candidates = if (source != null) listOf(source) else
                    SourceRanker.rank(sources(target, query), memory, preferences = preferences).filter { it.isCached }
                downloads.checkSpace(candidates.firstOrNull())
                var lastError: Throwable = NoSourcesException(any = candidates.isNotEmpty())
                for (candidate in candidates.take(3)) {
                    try {
                        val url = resolve(candidate, account)
                        downloads.start(target, candidate, url, options)
                        return@launch
                    } catch (e: NoSpaceException) {
                        throw e
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        lastError = e
                    }
                }
                throw lastError
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                errorMessage = e.readable()
            }
        }
    }

    /** Downloads several episodes in order (a season, or the next few), skipping those saved. */
    fun download(episodes: List<Episode>, item: MediaItem, settings: AppSettings) {
        val targets = episodes.filter { it.hasAired }.map { PlaybackTarget(item, it) }.filter { downloads.item(it) == null }
        if (targets.isEmpty()) return
        scope.launch {
            for (target in targets) {
                download(target, settings)
                // One search at a time is kinder to the addons and the debrid service.
                delay(1500)
            }
        }
    }

    /** Retry from Downloads: carry on where it stopped, or resolve the same release again for a fresh link. */
    fun retryDownload(item: DownloadItem, settings: AppSettings) {
        if (downloads.canResumeInPlace(item)) {
            downloads.resume(item)
            return
        }
        val account = settings.accountFingerprint
        scope.launch {
            try {
                forgetResolved(item.source)
                downloads.restart(item, resolve(item.source, account, fresh = true))
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                errorMessage = e.readable()
            }
        }
    }

    // Playing

    fun play(target: PlaybackTarget, settings: AppSettings, library: Library, source: StreamSource? = null,
             fromStart: Boolean = false, automatic: Boolean = false, preferGroup: String? = null, preferPack: String? = null) {
        val startAt = if (fromStart) null else library.resumePosition(target)
        // A finished download plays from the device, with no network and no debrid service.
        if (source == null) downloads.completedFile(target)?.let { local ->
            errorMessage = null
            session = PlayerSession(target, local.file.toURI().toString(), local.source, startAt, isLocal = true,
                localSubtitles = local.subtitles.map { it.toURI().toString() })
            return
        }
        if (!settings.canFindSources) { needsDebridSetup = true; return }
        // Unless "play the best source automatically" is on, Play opens the source list.
        if (source == null && !settings.autoPlayBest && !automatic) {
            chooseSource(target, fromStart)
            return
        }
        releaseFetch()
        work?.cancel()
        setPreparing(target)
        errorMessage = null
        val query = sourceQuery(target, settings, library)
        val account = settings.accountFingerprint
        val preferences = settings.sourcePreferences(library.isAnimeTitle(target.item))
        val fetchable = { candidate: StreamSource -> canFetch(candidate, settings) }
        val accountsFor = { candidate: StreamSource -> accountsFor(candidate, settings) }
        val waitForDownloads = fetchesUncached(query)
        work = scope.launch {
            suspend fun start(candidates: List<StreamSource>, picked: Boolean, notice: String? = null) {
                val fetchFirst = fetchable(candidates.first())
                val fetchables = candidates.filter(fetchable)
                val direct = candidates.filterNot(fetchable)
                try {
                    if (fetchFirst) {
                        // A torrent for a debrid account: Reel adds it and plays it when ready, with its own
                        // waiting screen when it has to download first.
                        setPreparing(null)
                        fetch(target, fetchables.take(if (!picked) MAX_ATTEMPTS else 1), startAt, accountsFor,
                            instantOnly = !waitForDownloads && !picked, firstNotice = notice, picked = picked)
                    } else {
                        if (notice != null) setNotice(notice)
                        open(target, direct, startAt, account, if (!picked) MAX_ATTEMPTS else 1, keepAlternates = !picked)
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    // Play's pick: when the best kind of source fails (every torrent, or every addon
                    // link), the other kind is tried before giving up.
                    val other = if (fetchFirst) direct else fetchables
                    if (picked || other.isEmpty() || HTTP.isOffline(e)) throw e
                    AppLog.record("Play ${target.displayTitle}", e)
                    if (fetchFirst) open(target, direct, startAt, account, MAX_ATTEMPTS, keepAlternates = true)
                    else {
                        setPreparing(null)
                        fetch(target, fetchables.take(MAX_ATTEMPTS), startAt, accountsFor, instantOnly = !waitForDownloads)
                    }
                }
            }
            try {
                val candidates = if (source != null) listOf(source) else {
                    val all = sources(target, query)
                    SourceRanker.rank(all, memory, preferGroup, preferences, preferPack).ifEmpty { throw NoSourcesException(any = all.isNotEmpty()) }
                }
                try {
                    start(candidates, picked = source != null)
                } catch (e: Exception) {
                    if (source != null && e is ResolveException && e.error == ResolveError.Downloading && canWait(source, waitAccounts(source, accountsFor(source)))) {
                        // The addon handed the release you picked to your debrid service, which is still
                        // downloading it: wait for it here, with its progress, rather than turning back.
                        setPreparing(null)
                        val waitOn = waitAccounts(source, accountsFor(source))
                        fetch(target, listOf(waiting(source)), startAt, { waitOn })
                        return@launch
                    }
                    // Anything else, a refusal over a copyright claim included, goes back to the list
                    // with why: you picked this release, so another isn't played in its place.
                    throw e
                }
            } catch (e: CancellationException) {
                setPreparing(null)
                throw e
            } catch (e: Exception) {
                setPreparing(null)
                AppLog.record("Play ${target.displayTitle}", e)
                if (source != null) {
                    // A release you picked: back to the list, with why, to pick another.
                    listNotice = PlaybackErrors.describe(e)
                    chooseSource(target, fromStart)
                } else {
                    errorMessage = PlaybackErrors.describe(e)
                }
            }
        }
    }

    /**
     * Fetches releases in turn until one is ready, then plays it. Each is tried on the accounts
     * that can take it, in order: when an account refuses (a bad key, a full account, a limit),
     * the next one gets the same release. A release that stalls or fails is removed (if Reel
     * added it) and the next is tried, saying so on the waiting screen. With [instantOnly], only
     * releases an account has ready play; the rest are passed over.
     */
    private suspend fun fetch(target: PlaybackTarget, candidates: List<StreamSource>, startAt: Double?,
                              accountsFor: (StreamSource) -> List<DebridLink>, instantOnly: Boolean = false,
                              firstNotice: String? = null,
                              /** A release you picked: downloaded when it isn't ready, even if it was marked instant. */
                              picked: Boolean = false) {
        var notice: String? = firstNotice
        var lastError: Throwable? = null
        val refused = mutableSetOf<DebridService>()
        var lastJob: DebridFetch? = null
        // Clears the waiting screen only while it is still this fetch's: a fetch that was replaced
        // leaves the next one's alone.
        fun clearOwn() {
            if (currentFetch != null && currentFetch !== lastJob) return
            fetching = null
            currentFetch = null
        }
        for (candidate in candidates) {
            for (account in accountsFor(candidate).filter { it.service !in refused }) {
                val fetcher = Fetchers.make(account) ?: continue
                val hidden = fetching?.hidden == true
                val job = DebridFetch(fetcher, candidate, episode = target.episode?.number,
                    stallAfter = if (hidden) UNWATCHED_STALL else Duration.ofMinutes(3), instantOnly = instantOnly || (candidate.isCached && !picked))
                currentCoroutineContext().ensureActive()
                lastJob = job
                currentFetch = job
                fetching = Fetching(target, candidate, DebridFetch.State.Adding, account.service, hidden = hidden, notice = notice)
                candidate.infoHash?.let { FetchOrigins.note(it, target, candidate) }
                try {
                    // Only this fetch's own steps reach the screen: one that was replaced keeps quiet.
                    val url = job.run { state ->
                        if (currentFetch === job) fetching = fetching?.copy(source = candidate, state = state, service = account.service)
                    }
                    if (currentFetch !== job) throw CancellationException("The fetch was replaced.")
                    val hidden = fetching?.hidden == true
                    fetching = null
                    currentFetch = null
                    if (hidden) onFetchReady?.invoke(target, account.service)
                    else session = PlayerSession(target, url, candidate.copy(cached = true, url = url), startAt)
                    return
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    if (HTTP.isOffline(e)) { clearOwn(); throw e }
                    lastError = e
                    AppLog.record("Fetch ${candidate.releaseGroup ?: candidate.addon} on ${account.service.title}", e)
                    if (isRefusal(e)) {
                        // Taken down after a copyright claim: Reel doesn't try to get round it. The
                        // release isn't offered on this service again; another service may still have it.
                        noteRefused(candidate, account.service)
                        val next = accountsFor(candidate).firstOrNull { it.service !in refused && it.service != account.service && it != account }
                        notice = "%s Trying %s.".format(e.readable(), next?.service?.title ?: "the next release")
                        if (next != null) continue
                        break
                    }
                    if (e is DebridError && e.isAccountProblem) {
                        // The account, not the release: try the same release on the next account.
                        refused += account.service
                        notice = "%s Trying %s.".format(e.readable(), accountsFor(candidate).firstOrNull { it.service !in refused }?.service?.title ?: "the next release")
                        continue
                    }
                    if (!(e is DebridError && e.code == DebridFetch.NOT_CACHED)) memory.noteFailure(candidate, e.readable())
                    notice = "%s Trying the next release.".format(e.readable())
                    break
                }
            }
        }
        clearOwn()
        throw lastError ?: NoSourcesException(any = true)
    }

    /**
     * "Play when ready": the waiting screen goes, the fetch carries on, and a slow release gets as
     * long as one sent to the queue before it counts as stalled.
     */
    fun hideFetch() {
        fetching = fetching?.copy(hidden = true)
        currentFetch?.allowLonger(UNWATCHED_STALL)
    }

    /** Brings the waiting screen back for the fetch that's still going (from Downloads). */
    fun showFetch() {
        if (fetching == null || session != null) return
        fetching = fetching?.copy(hidden = false)
    }

    /**
     * Something else is about to play, which ends the current fetch. One you stepped away from
     * (Play When Ready) isn't lost: its torrent stays and the debrid queue carries on watching it.
     * One still on screen is stopped as Cancel would. Either way the next play starts clean, with
     * its own waiting screen.
     */
    private fun releaseFetch() {
        val current = fetching ?: return
        val job = currentFetch
        fetching = null
        currentFetch = null
        if (current.hidden) onFetchHandOff?.invoke(current.target, current.source, current.service)
        else if (job != null) scope.launch { job.forget() }
    }

    /** Stops the fetch and removes the release, if Reel added it. */
    fun cancelFetch() {
        val job = currentFetch
        work?.cancel()
        fetching = null
        currentFetch = null
        if (job != null) scope.launch { job.forget() }
    }

    /** Leaves this release and opens the list to pick another. */
    fun fetchAnother() {
        val target = fetching?.target ?: return
        cancelFetch()
        chooseSource(target)
    }

    /**
     * Halfway through an episode, when uncached releases are being fetched (Instant only off, or
     * Anime Mode), has the first account that can fetch the next one's best release if nothing
     * is cached, so Up Next plays at once. Quiet, and no more than two at a time.
     */
    fun prepareAhead(next: PlaybackTarget, settings: AppSettings, library: Library) {
        val query = sourceQuery(next, settings, library)
        if (!fetchesUncached(query)) return
        if (preparing2.containsKey(next.videoID) || preparing2.values.count { it.isActive } >= MAX_PREPARING) return
        preparing2[next.videoID] = scope.launch {
            try {
                val all = sources(next, query)
                if (all.any { it.isCached }) return@launch
                val best = SourceRanker.rank(all, memory).firstOrNull { canFetch(it, settings) } ?: return@launch
                val account = accountsFor(best, settings).first()
                val fetcher = Fetchers.make(account) ?: return@launch
                DebridFetch(fetcher, best, episode = next.episode?.number, interval = 15_000).run()
                AppLog.record("Prepare", "${next.displayTitle} is ready on ${account.service.title}")
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                AppLog.record("Prepare ${next.displayTitle}", e)
            } finally {
                preparing2.remove(next.videoID)
            }
        }
    }

    /** Plays a file straight from the debrid account's list. */
    fun playCloudFile(name: String, size: Long, url: String) {
        val item = MediaItem(id = "cloud:${url.substringAfterLast('/')}", kind = MediaKind.MOVIE, name = name)
        val source = StreamSource(
            id = url, addon = "Debrid", quality = StremioStreams.quality(emptyList(), name), tags = StremioStreams.tags(name),
            release = name, size = if (size > 0) formatBytes(size) else null, sizeBytes = size.toDouble(), cached = true, url = url,
        )
        errorMessage = null
        session = PlayerSession(PlaybackTarget(item), url, source, null, isLocal = true, isCloud = true)
    }

    /** Resolves candidates in order until one gives an address, then presents the player. */
    private suspend fun open(target: PlaybackTarget, candidates: List<StreamSource>, startAt: Double?, account: String,
                             attempts: Int, keepAlternates: Boolean) {
        var lastError: Throwable? = null
        for ((index, candidate) in candidates.take(attempts).withIndex()) {
            try {
                val url = resolve(candidate, account)
                setPreparing(null)
                val rest = if (keepAlternates) candidates.drop(index + 1).take(4) else emptyList()
                session = PlayerSession(target, url, candidate, startAt, rest)
                return
            } catch (e: ResolveException) {
                if (e.error == ResolveError.AccessDenied) throw e  // every source will fail the same way
                // Not ready yet isn't the release's fault: it says nothing about whether it plays.
                if (e.error != ResolveError.Downloading) memory.noteFailure(candidate, e.readable())
                AppLog.record("Resolve ${candidate.releaseGroup ?: candidate.addon}", e)
                lastError = e
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // No network: the source isn't at fault, and the next one won't fare better.
                if (HTTP.isOffline(e)) throw e
                memory.noteFailure(candidate, e.readable())
                AppLog.record("Resolve ${candidate.releaseGroup ?: candidate.addon}", e)
                lastError = e
            }
        }
        throw lastError ?: NoSourcesException(any = true)
    }

    /** The player reports its first picture: this source works. */
    fun playerStarted(session: PlayerSession) { if (!session.isLocal) memory.noteSuccess(session.source) }

    fun playerStalled(session: PlayerSession) { if (!session.isLocal) memory.noteStall(session.source) }

    /** The player has finished closing. */
    fun playerDismissed() {
        val next = afterDismiss
        afterDismiss = null
        next?.invoke()
    }

    /** Closes the player, then runs `next` once it is off screen. */
    private fun closePlayer(next: () -> Unit) {
        if (session == null) next() else { afterDismiss = next; session = null }
    }

    /**
     * The player could not open its source. Remember that, and when the source was picked
     * automatically, quietly move on to the next one. Returns whether a replacement is coming.
     */
    fun playerFailed(failed: PlayerSession, reason: String, position: Double?, offline: Boolean, settings: AppSettings): Boolean {
        if (failed.isLocal) return false
        forgetResolved(failed.source)
        if (!offline) memory.noteFailure(failed.source, reason)
        AppLog.record("Player ${failed.target.displayTitle}", reason)
        if (failed.alternates.isEmpty() || offline) return false
        setNotice("That source didn't open. Trying the next one…")
        val startAt = position?.takeIf { it > 5 } ?: failed.startAt
        val account = settings.accountFingerprint
        releaseFetch()
        work?.cancel()
        setPreparing(failed.target)
        closePlayer {
            work = scope.launch {
                try {
                    open(failed.target, failed.alternates, startAt, account, MAX_ATTEMPTS, keepAlternates = true)
                } catch (e: CancellationException) {
                    setPreparing(null)
                    throw e
                } catch (e: Exception) {
                    setPreparing(null)
                    errorMessage = PlaybackErrors.describe(e)
                } finally {
                    setNotice(null)
                }
            }
        }
        return true
    }

    /**
     * The next episode ready to play without opening it: the release [playNext] would pick, from
     * those that are ready at once. [check] turns its address into the one to use, or throws to
     * pass over the release.
     */
    suspend fun readyNext(target: PlaybackTarget, current: PlayerSession, settings: AppSettings, library: Library,
                          check: suspend (String, StreamSource) -> String): PlayerSession? {
        if (!settings.canFindSources) return null
        val all = sources(target, sourceQuery(target, settings, library))
        val ranked = SourceRanker.rank(all, memory, current.source.bingeGroup, settings.sourcePreferences(library.isAnimeTitle(target.item)), current.source.infoHash)
        val cached = ranked.filter { it.isCached }
        for ((index, candidate) in cached.take(MAX_ATTEMPTS).withIndex()) {
            try {
                // What comes after it, should the player not open it.
                return PlayerSession(target, check(resolve(candidate, settings.accountFingerprint), candidate), candidate, null,
                    alternates = cached.drop(index + 1).take(MAX_ATTEMPTS))
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (HTTP.isOffline(e)) throw e
                AppLog.record("Next ${candidate.releaseGroup ?: candidate.addon}", e)
            }
        }
        return null
    }

    /** A release that can't be sent to the TV: the next one Play would try, or the list with why. */
    fun passOver(session: PlayerSession, reason: String, settings: AppSettings) {
        if (session.alternates.isEmpty()) {
            listNotice = reason
            chooseSource(session.target)
            return
        }
        releaseFetch()
        work?.cancel()
        setPreparing(session.target)
        work = scope.launch {
            try {
                open(session.target, session.alternates, session.startAt, settings.accountFingerprint, MAX_ATTEMPTS, keepAlternates = true)
            } catch (e: CancellationException) {
                setPreparing(null)
                throw e
            } catch (e: Exception) {
                setPreparing(null)
                listNotice = reason
                chooseSource(session.target)
            }
        }
    }

    /** The link of a source that was playing stopped working: resolve the same release again. */
    suspend fun reconnect(session: PlayerSession, settings: AppSettings): String {
        if (session.isLocal) return session.url
        forgetResolved(session.source)
        return resolve(session.source, settings.accountFingerprint, fresh = true)
    }

    fun chooseSource(target: PlaybackTarget, fromStart: Boolean = false) {
        chooseFromStart = fromStart
        choosingSource = target
    }

    /** From the player: close it (its progress is saved on the way out), then offer the list. */
    fun switchSource(target: PlaybackTarget) = closePlayer { chooseSource(target) }

    /** Up Next: close this episode and start the next from the same pack, or the same kind of release. */
    fun playNext(target: PlaybackTarget, current: PlayerSession, settings: AppSettings, library: Library) = closePlayer {
        play(target, settings, library, fromStart = true, automatic = true, preferGroup = current.source.bingeGroup,
            preferPack = current.source.infoHash)
    }

    fun cancel() {
        releaseFetch()
        work?.cancel()
        work = null
        preparing = null
        fallbackNotice = null
        changed()
    }
}
