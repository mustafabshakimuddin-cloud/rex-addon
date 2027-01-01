package community.reel.core

import kotlinx.coroutines.launch

/**
 * The app's long-lived stores, built in dependency order once. The Android app adds what only it
 * can do (notifications, the download service, widgets) through the hooks here.
 */
class AppStores {
    val settings = AppSettings()
    val library = Library()
    val memory = SourceMemory()
    val downloads = DownloadStore()
    val trakt = TraktStore()
    val anilist = TrackerStore(AniListAccount)
    val kitsu = TrackerStore(KitsuAccount)
    val mal = TrackerStore(MALAccount)
    val debridQueue = DebridQueue()
    val debridTransfers = DebridTransfers()
    val releaseFeeds = ReleaseFeeds()
    /** The anime list services, in the order their shelves win in Anime Mode: AniList, MyAnimeList, Kitsu. */
    val trackers get() = listOf(anilist, mal, kitsu)
    val alerts = AlertCenter()
    val upcoming = UpcomingStore()
    val lists = ListsStore()
    val profiles = ProfileStore()
    val playback = PlaybackCenter(memory, downloads)
    val health = HealthModel()
    /** Playing on a TV from this phone; null on a TV. */
    var cast: community.reel.core.cast.CastCenter? = null; private set
    /** Playing on this TV from phones; null on a phone. */
    var receiver: community.reel.core.cast.CastReceiver? = null; private set

    /** Called once at launch: a TV takes videos from phones, a phone sends them. */
    fun setUpCasting(isTelevision: Boolean, deviceName: () -> String) {
        if (isTelevision) receiver = community.reel.core.cast.CastReceiver(deviceName)
        else cast = community.reel.core.cast.CastCenter(playback, library, settings, trakt::scrobble)
    }

    /** Platform hooks. */
    var onDownloadFinished: ((DownloadItem) -> Unit)? = null
    var onDownloadEnded: ((DownloadItem, Boolean) -> Unit)? = null

    init {
        // The shipped content blocklists, until a refresh replaces them.
        ContentBlocklist.bundled()?.let { ContentBlocklist.current = it }
        // Anime that reaches a list through Cinemeta gets AniList's labels, so the content rules can judge it.
        val labels = AnimeLabelLookup(Platform.scope) { learned -> Platform.scope.launch(Platform.main) { library.learnAnime(learned) } }
        library.onUnknownAnime = labels::request
        // A release fetched while the waiting screen was away: say so; Play now finds it cached.
        playback.onFetchReady = { target, service ->
            alerts.post("Ready to play", "%s is ready on %s now. Press Play.".format(target.displayTitle, service.title), AppAlert.Level.SUCCESS)
        }
        playback.fetchAccounts = { settings.fetchAccounts }
        // Your accounts, and any an addon's own link downloads to: what Torrentio fetches goes there.
        debridTransfers.accounts = { settings.fetchAccounts + Addons.linkedAccounts(settings.addons).filter { it.service.canFetch } }
        // A Play When Ready fetch that gives way to something else keeps going in the queue.
        playback.onFetchHandOff = { target, source, service -> debridQueue.adopt(target, source, service, settings.fetchAccounts) }
        // Releases sent to a debrid account from the source list: the same alert when each is ready.
        debridQueue.onReady = { item ->
            alerts.post("Ready to play", "%s is ready on %s now. Press Play.".format(item.target.displayTitle, item.service?.title ?: "your debrid service"), AppAlert.Level.SUCCESS)
        }
        // The profile in use is settled before Trakt syncs, so its account fills its library.
        if (!profiles.current.isDefault) switchProfile(profiles.current) else applyProfile(profiles.current)
        trakt.attach(library)
        anilist.attach(library)
        kitsu.attach(library)
        mal.attach(library)
        // Anime can go to AniList only, leaving Trakt to films and series (Settings → Sync and Services).
        val traktWatched = library.onWatchedChange
        val traktListed = library.onWatchlistChange
        library.onWatchedChange = { targets, watched ->
            val sent = if (settings.animeToTrakt) targets else targets.filterNot { library.isAnimeTitle(it.item) }
            if (sent.isNotEmpty()) traktWatched?.invoke(sent, watched)
        }
        library.onWatchlistChange = { item, included ->
            if (settings.animeToTrakt || !library.isAnimeTitle(item)) traktListed?.invoke(item, included)
        }
        downloads.onEvent = { event ->
            when (event) {
                is DownloadStore.Event.Finished -> {
                    onDownloadEnded?.invoke(event.item, true)
                    alerts.post("Downloaded", event.item.target.displayTitle, AppAlert.Level.SUCCESS, AppAlert.Action.OPEN_DOWNLOADS)
                    if (settings.notifyDownloads) onDownloadFinished?.invoke(event.item)
                }
                is DownloadStore.Event.Failed -> {
                    onDownloadEnded?.invoke(event.item, false)
                    alerts.post("Download failed", "${event.item.target.displayTitle}: ${event.message}", AppAlert.Level.PROBLEM, AppAlert.Action.OPEN_DOWNLOADS)
                }
            }
        }
        if (JSONFile.unreadableFiles.isNotEmpty()) {
            alerts.post("Some saved data couldn't be read",
                "It was kept aside, not deleted. Restore a backup in Settings if anything is missing.",
                AppAlert.Level.WARNING, AppAlert.Action.OPEN_STATUS)
        }
        current = this
    }

    /** Becomes someone else: their library, lists, player choices and Trakt account. */
    fun switchProfile(profile: Profile) {
        cast?.leave()
        playback.session = null
        playback.cancel()
        profiles.select(profile)
        library.load(profile.file("library"))
        applyProfile(profile)
        lists.load(profile.file("lists"))
        trakt.switchProfile(profile)
        anilist.switchProfile(profile)
        kitsu.switchProfile(profile)
        mal.switchProfile(profile)
    }

    /** Saves a profile's changes; the one in use applies its content settings at once. */
    fun updateProfile(profile: Profile) {
        profiles.update(profile)
        if (profiles.current.id == profile.id) applyProfile(profiles.current)
    }

    /** What a profile decides about lists: its content settings and Anime Mode. */
    private fun applyProfile(profile: Profile) {
        library.contentFilter = profile.contentFilter
        library.animeOnly = profile.animeMode
    }

    /** Back in the foreground: sync, tidy downloads, and look at the debrid plan once a day. */
    /** The queue carries on with the accounts that can fetch. */
    fun resumeDebridQueue() = debridQueue.resume(settings.fetchAccounts)

    /**
     * Release feeds, at most every half hour: anything new of what you follow (My List and what
     * your anime lists say you're watching) brings an alert.
     */
    fun checkReleaseFeeds(force: Boolean = false) {
        val last = releaseFeeds.lastChecked
        if (releaseFeeds.feeds.isEmpty() || (!force && last != null && java.time.Duration.between(last, now()).toMinutes() < 30)) return
        val following = (library.watchlist.filter(library::isAnimeTitle) +
            trackers.flatMap { tracker -> tracker.entries.values.filter { it.status == "CURRENT" || it.status == "REPEATING" }.map { it.item } })
            .distinctBy { it.id }
        Platform.scope.launch {
            for (release in releaseFeeds.check(following)) {
                val what = release.episode?.let { "%s %d".format(release.item.name, it) } ?: release.item.name
                alerts.post("New release", release.group?.let { "%s is out from %s.".format(what, it) } ?: "%s is out.".format(what), AppAlert.Level.INFO)
            }
        }
    }

    fun becameActive() {
        resumeDebridQueue()
        checkReleaseFeeds()
        Platform.scope.launch { trakt.sync() }
        Platform.scope.launch { AnimeMappingStore.prepare() }
        Platform.scope.launch { anilist.sync() }
        Platform.scope.launch { kitsu.sync() }
        Platform.scope.launch { mal.sync() }
        downloads.pruneWatched(settings.deleteWatchedDownloadsAfterDays) { target ->
            library.progress(target)?.takeIf { it.isFinished }?.updatedAt
        }
        refreshDebridAccount()
    }

    fun wentToBackground() {
        library.saveNow()
        lists.saveNow()
        memory.saveNow()
    }

    private fun refreshDebridAccount() {
        val config = settings.usableAccounts.firstOrNull() ?: return
        if (!DebridAccount.supports(config.service)) return
        val checked = settings.debridAccount?.checkedAt
        if (checked != null && java.time.Duration.between(checked, now()).toHours() < 24) return
        Platform.scope.launch {
            runCatching { DebridAccount.info(config.service, config.key) }.onSuccess { settings.debridAccount = it }
        }
    }

    /** Opens what a link names: `reel://title/tt0111161?type=movie`, an IMDb title link, or `reel://resume/<video id>`. */
    fun open(url: String, router: (MediaItem) -> Unit, resume: (PlaybackProgress) -> Unit) {
        if (url.startsWith("reel://resume/")) {
            val videoID = java.net.URLDecoder.decode(url.removePrefix("reel://resume/").substringBefore('?'), "UTF-8")
            library.continueWatching.firstOrNull { it.id == videoID }?.let { resume(it); return }
        }
        val (id, kind) = title(url) ?: return
        router(MediaItem.placeholder(id, kind))
    }

    companion object {
        @Volatile var current: AppStores? = null

        fun title(url: String): Pair<String, MediaKind>? {
            // Reel's own links name the title as it is, an AniList or Kitsu one included.
            val own = if (url.startsWith("reel://title/"))
                java.net.URLDecoder.decode(url.removePrefix("reel://title/").substringBefore('?').substringBefore('/'), "UTF-8").takeIf { it.isNotBlank() }
            else null
            val id = own ?: Regex("tt\\d{5,10}").find(url)?.value ?: return null
            val type = Regex("[?&]type=([a-z]+)").find(url)?.groupValues?.get(1)
            val kind = MediaKind.of(type) ?: if (url.contains("/series/") || url.contains("/tv/")) MediaKind.SERIES else MediaKind.MOVIE
            return id to kind
        }
    }
}
