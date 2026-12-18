package community.reel.core

import java.time.Year
import kotlin.properties.ReadWriteProperty
import kotlin.reflect.KProperty

enum class SubtitleStyle(val raw: String, val title: String) {
    OUTLINE("outline", "Outline"), SHADOW("shadow", "Drop shadow"), BOX("box", "Dark box");
    companion object { fun of(raw: String?) = entries.firstOrNull { it.raw == raw } }
}

enum class SubtitleColor(val raw: String, val argb: Long) {
    WHITE("white", 0xFFFFFFFF), YELLOW("yellow", 0xFFFFE14D), CYAN("cyan", 0xFF5CE1E6), GREEN("green", 0xFF7CF29A), PINK("pink", 0xFFFF8FD1);
    val title: String get() = raw.replaceFirstChar { it.uppercase() }
    companion object { fun of(raw: String?) = entries.firstOrNull { it.raw == raw } }
}

enum class PosterSize(val raw: String, val scale: Float) {
    SMALL("small", 0.84f), MEDIUM("medium", 1f), LARGE("large", 1.2f);
    val title: String get() = raw.replaceFirstChar { it.uppercase() }
    companion object { fun of(raw: String?) = entries.firstOrNull { it.raw == raw } }
}

/** The app's accent colour, and the deeper shade its gradients run to. The same choices as on iOS. */
enum class AccentChoice(val raw: String, val title: String, val argb: Long, val deep: Long) {
    ROSE("rose", "Rose", 0xFFF46BA8, 0xFF7542DB),
    VIOLET("violet", "Violet", 0xFFA885FF, 0xFF5233C7),
    OCEAN("ocean", "Ocean", 0xFF4CA8FF, 0xFF2942CC),
    MINT("mint", "Mint", 0xFF4CDBB2, 0xFF14738C),
    AMBER("amber", "Amber", 0xFFFFB247, 0xFFD94C33),
    CRIMSON("crimson", "Crimson", 0xFFFF5C61, 0xFF8C1A66);
    companion object { fun of(raw: String?) = entries.firstOrNull { it.raw == raw } }
}

/** The parts Home is built from. Each can be hidden or moved under Settings → Home Screen. */
enum class HomeSection(val raw: String, val title: String) {
    HERO("hero", "Featured"),
    WAITING("waiting", "Waiting on You"),
    CONTINUE_WATCHING("continueWatching", "Continue Watching"),
    NEW_EPISODES("newEpisodes", "New Episodes"),
    MY_LIST("myList", "My List"),
    POPULAR_MOVIES("popularMovies", "Popular Movies"),
    POPULAR_SERIES("popularSeries", "Popular Series"),
    NEW_MOVIES("newMovies", "New Movies"),
    TOP_MOVIES("topMovies", "Top Rated Movies"),
    TOP_SERIES("topSeries", "Top Rated Series"),
    NEW_SERIES("newSeries", "New Series"),
    SCI_FI("sciFi", "Sci-Fi"),
    ANIMATION("animation", "Animation"),
    CRIME_SERIES("crimeSeries", "Crime Series"),
    COMEDY("comedy", "Comedy"),
    TRENDING_MOVIES("trendingMovies", "Trending Movies"),
    TRENDING_SERIES("trendingSeries", "Trending Series"),
    RECOMMENDED_MOVIES("recommendedMovies", "Movies for You"),
    RECOMMENDED_SERIES("recommendedSeries", "Series for You"),
    TRENDING_ANIME("trendingAnime", "Trending Anime"),
    SEASON_ANIME("seasonAnime", "Anime This Season");

    /** What an anime row lists, from AniList. */
    val animeQuery: AnimeQuery?
        get() = when (this) {
            TRENDING_ANIME -> AnimeQuery(AniList.Sort.TRENDING)
            SEASON_ANIME -> AniList.Season.of().let { (season, year) -> AnimeQuery(AniList.Sort.POPULARITY, season, year) }
            else -> null
        }

    /** Sections that start hidden, for new and existing installs alike, until turned on. */
    val offByDefault: Boolean get() = animeQuery != null

    /** What a Trakt row lists; these show once Trakt is connected. */
    val traktList: Pair<Trakt.Discovery, MediaKind>?
        get() = when (this) {
            TRENDING_MOVIES -> Trakt.Discovery.TRENDING to MediaKind.MOVIE
            TRENDING_SERIES -> Trakt.Discovery.TRENDING to MediaKind.SERIES
            RECOMMENDED_MOVIES -> Trakt.Discovery.RECOMMENDED to MediaKind.MOVIE
            RECOMMENDED_SERIES -> Trakt.Discovery.RECOMMENDED to MediaKind.SERIES
            else -> null
        }

    data class CatalogueRow(val kind: MediaKind, val catalog: Cinemeta.Catalog, val genre: String?)

    /** What a catalogue row lists; null for the sections built from your own library. */
    val catalogue: CatalogueRow?
        get() {
            val year = Year.now().value.toString()
            return when (this) {
                POPULAR_MOVIES -> CatalogueRow(MediaKind.MOVIE, Cinemeta.Catalog.POPULAR, null)
                POPULAR_SERIES -> CatalogueRow(MediaKind.SERIES, Cinemeta.Catalog.POPULAR, null)
                NEW_MOVIES -> CatalogueRow(MediaKind.MOVIE, Cinemeta.Catalog.NEWEST, year)
                NEW_SERIES -> CatalogueRow(MediaKind.SERIES, Cinemeta.Catalog.NEWEST, year)
                TOP_MOVIES -> CatalogueRow(MediaKind.MOVIE, Cinemeta.Catalog.TOP_RATED, null)
                TOP_SERIES -> CatalogueRow(MediaKind.SERIES, Cinemeta.Catalog.TOP_RATED, null)
                SCI_FI -> CatalogueRow(MediaKind.MOVIE, Cinemeta.Catalog.POPULAR, "Sci-Fi")
                ANIMATION -> CatalogueRow(MediaKind.MOVIE, Cinemeta.Catalog.POPULAR, "Animation")
                CRIME_SERIES -> CatalogueRow(MediaKind.SERIES, Cinemeta.Catalog.POPULAR, "Crime")
                COMEDY -> CatalogueRow(MediaKind.MOVIE, Cinemeta.Catalog.POPULAR, "Comedy")
                else -> null
            }
        }

    companion object { fun of(raw: String?) = entries.firstOrNull { it.raw == raw } }
}

/** The settings, stored under the same keys as on iOS so backups move between platforms. */
class AppSettings : Observed() {
    private val defaults = Platform.defaults

    // Property delegates: read once at launch, written back and published on every change.
    private fun bool(key: String, default: Boolean) = Setting(defaults.bool(key) ?: default) { defaults.putBool(key, it) }
    private fun int(key: String, default: Int) = Setting(defaults.int(key) ?: default) { defaults.putInt(key, it) }
    private fun double(key: String, default: Double) = Setting(defaults.double(key) ?: default) { defaults.putDouble(key, it) }
    private fun string(key: String, default: String) = Setting(defaults.string(key) ?: default) { defaults.putString(key, it) }
    private fun strings(key: String, default: List<String>) = Setting(defaults.strings(key) ?: default) { defaults.putStrings(key, it) }
    private fun <E> choice(key: String, default: E, raw: (E) -> String, of: (String?) -> E?) =
        Setting(of(defaults.string(key)) ?: default) { defaults.putString(key, raw(it)) }

    private inner class Setting<T>(private var value: T, private val write: (T) -> Unit) : ReadWriteProperty<Any?, T> {
        override fun getValue(thisRef: Any?, property: KProperty<*>) = value
        override fun setValue(thisRef: Any?, property: KProperty<*>, value: T) {
            if (this.value == value) return
            this.value = value
            write(value)
            changed()
        }
    }

    /**
     * Your debrid accounts, in order: the first that has a release ready plays it, and the first
     * that can fetch one fetches it. The services are kept with the settings; each key is kept
     * encrypted, under its service.
     */
    var debridAccounts: List<DebridLink> = loadDebridAccounts()
        set(value) {
            val kept = value.filter { it.service != DebridService.NONE }.distinctBy { it.service }
            for (old in field) if (kept.none { it.service == old.service }) Platform.secrets.write("", keyName(old.service))
            for (account in kept) Platform.secrets.write(account.key.trim(), keyName(account.service))
            field = kept.map { it.copy(key = it.key.trim()) }
            defaults.putStrings(ACCOUNTS, field.map { it.service.raw })
            changed()
        }

    /** The first account's service: what setup chooses, and what the account pages show. */
    var debridService: DebridService
        get() = debridAccounts.firstOrNull()?.service ?: DebridService.NONE
        set(value) {
            if (value == debridService) return
            val rest = debridAccounts.drop(1).filter { it.service != value }
            debridAccounts = if (value == DebridService.NONE) rest
                else listOf(DebridLink(value, Platform.secrets.read(keyName(value)) ?: "")) + rest
        }
    var debridKey: String
        get() = debridAccounts.firstOrNull()?.key ?: ""
        set(value) {
            val first = debridAccounts.firstOrNull() ?: return
            debridAccounts = listOf(first.copy(key = value)) + debridAccounts.drop(1)
        }

    private fun keyName(service: DebridService) = "debrid.key.${service.raw}"

    /** Reads the list, or builds it once from the main and second service the app had before. */
    private fun loadDebridAccounts(): List<DebridLink> {
        defaults.strings(ACCOUNTS)?.let { saved ->
            return saved.mapNotNull(DebridService::of).filter { it != DebridService.NONE }.distinct()
                .map { DebridLink(it, Platform.secrets.read(keyName(it)) ?: "") }
        }
        val found = mutableListOf<DebridLink>()
        DebridService.of(defaults.string("debrid.service"))?.takeIf { it != DebridService.NONE }?.let { found += DebridLink(it, Platform.secrets.read("debrid.key") ?: "") }
        DebridService.of(defaults.string("debrid.secondaryService"))?.takeIf { it != DebridService.NONE && found.none { f -> f.service == it } }?.let {
            found += DebridLink(it, Platform.secrets.read("debrid.secondaryKey") ?: "")
        }
        for (account in found) Platform.secrets.write(account.key.trim(), keyName(account.service))
        defaults.putStrings(ACCOUNTS, found.map { it.service.raw })
        return found
    }

    var excludedQualities by strings("torrentio.excludedQualities", listOf("scr", "cam"))
    var maxSizeGB by int("torrentio.maxSizeGB", 0)
    var cachedOnly by bool("torrentio.cachedOnly", true)
    var preferredSubtitleLanguage by string("player.subtitleLanguage", Languages.deviceDefault)
    /** ISO 639-2 code; empty keeps each file's default track. */
    var preferredAudioLanguage by string("player.audioLanguage", "")
    var autoplaySubtitles by bool("player.autoplaySubtitles", false)
    var autoPlayBest by bool("playback.autoPlayBest", false)
    /** The Stremio addons releases come from, and whose catalogues appear in Explore. */
    var addons: List<StreamAddon> = defaults.string("sources.addons")?.let { text ->
        runCatching { parseJson(text).lossyList<StreamAddon>() }.getOrNull()
    } ?: emptyList()
        set(value) { field = value; defaults.putString("sources.addons", ReelJson.encodeToString(value)); changed() }
    /** Source extensions you installed. They find torrents that your debrid service fetches and plays. */
    var sourceExtensions: List<SourceExtension> = defaults.string("sources.extensions")?.let { text ->
        runCatching { parseJson(text).lossyList<SourceExtension>() }.getOrNull()
    } ?: emptyList()
        set(value) { field = value; defaults.putString("sources.extensions", ReelJson.encodeToString(value)); changed() }
    /** The extension lists you added, by address. */
    var extensionRepositories: List<ExtensionRepository> = defaults.string("sources.extensionLists")?.let { text ->
        runCatching { parseJson(text).lossyList<ExtensionRepository>() }.getOrNull()
    } ?: emptyList()
        set(value) { field = value; defaults.putString("sources.extensionLists", ReelJson.encodeToString(value)); changed() }
    /** Resolve the likely pick on a title page and fetch its first bytes. Off unless chosen. */
    var prepareAhead by bool("playback.prepareAhead", false)
    var subtitleScale by double("subtitles.scale", 1.0)
    var subtitleStyle by choice("subtitles.style", SubtitleStyle.OUTLINE, { it.raw }, SubtitleStyle::of)
    var subtitleColor by choice("subtitles.color", SubtitleColor.WHITE, { it.raw }, SubtitleColor::of)
    /** How far above the bottom of the picture subtitles sit, in points beyond the default. */
    var subtitleLift by double("subtitles.lift", 0.0)
    var subtitleBoxOpacity by double("subtitles.boxOpacity", 0.72)
    /** Grow subtitles with the system font size. */
    var subtitleFollowsTextSize by bool("subtitles.dynamicType", false)
    var searchOnlineSubtitles by bool("subtitles.online", true)
    var showSkipButtons by bool("player.skipButtons", true)
    var autoPlayNext by bool("player.autoPlayNext", true)
    var autoSkipIntro by bool("player.autoSkipIntro", false)
    var autoSkipRecap by bool("player.autoSkipRecap", false)
    /** Night mode: loud scenes come down and quiet ones up. */
    var nightMode by bool("player.nightMode", false)
    /** Extra level on the dialogue, in dB (0 is off). */
    var dialogueBoostDB by double("player.dialogueBoost", 0.0)
    var liftQuietSources by bool("player.liftQuiet", false)
    var minSeeders by int("torrentio.minSeeders", 0)
    var preferHDR by choice("prefer.hdr", Leaning.NEUTRAL, { it.raw }, Leaning::of)
    var preferDolbyVision by choice("prefer.dolbyVision", Leaning.NEUTRAL, { it.raw }, Leaning::of)
    var preferAtmos by choice("prefer.atmos", Leaning.NEUTRAL, { it.raw }, Leaning::of)
    var preferRemux by choice("prefer.remux", Leaning.NEUTRAL, { it.raw }, Leaning::of)
    var preferredGroups by strings("prefer.groups", emptyList())
    var preferAudioLanguageReleases by bool("prefer.audioLanguageReleases", true)
    var matchDevice by bool("prefer.matchDevice", true)
    var debridAccount: DebridAccountInfo? = defaults.string("debrid.account")?.let { runCatching { ReelJson.decodeFromString<DebridAccountInfo>(it) }.getOrNull() }
        set(value) { field = value; defaults.putString("debrid.account", value?.let { ReelJson.encodeToString(it) }); changed() }
    var downloadsOverCellular by bool("downloads.cellular", false)
    /** The largest release a download picks, in GB; 0 follows the streaming limit. */
    var downloadMaxSizeGB by int("downloads.maxSizeGB", 0)
    /** Delete finished downloads this many days after they were watched; 0 keeps them. */
    var deleteWatchedDownloadsAfterDays by int("downloads.deleteWatchedAfterDays", 0)
    var downloadSubtitles by bool("downloads.subtitles", true)
    var notifyNewEpisodes by bool("notify.episodes", false)
    var notifyDownloads by bool("notify.downloads", true)
    /** Leave watched films out of Explore and catalogue rows. */
    var hideWatched by bool("browse.hideWatched", false)
    var accent by choice("appearance.accent", AccentChoice.ROSE, { it.raw }, AccentChoice::of)
    var posterSize by choice("appearance.posterSize", PosterSize.MEDIUM, { it.raw }, PosterSize::of)
    var showRatings by bool("appearance.showRatings", true)
    var heroAutoAdvance by bool("appearance.heroAutoAdvance", true)

    /** Every Home section in the order chosen, shown or not. Sections added later join the end. */
    var homeOrder: List<HomeSection> = run {
        val saved = (defaults.strings("home.order") ?: emptyList()).mapNotNull(HomeSection::of)
        saved + HomeSection.entries.filter { it !in saved }
    }
        set(value) { field = value; defaults.putStrings("home.order", value.map { it.raw }); changed() }
    var homeHidden: Set<HomeSection> = run {
        val hidden = (defaults.strings("home.hidden") ?: emptyList()).mapNotNull(HomeSection::of).toSet()
        // Sections this install hasn't met yet that start hidden (the anime rows) are hidden once, here.
        val known = (defaults.strings("home.known") ?: emptyList()).toSet()
        val fresh = HomeSection.entries.filter { it.offByDefault && it.raw !in known }
        defaults.putStrings("home.known", HomeSection.entries.map { it.raw })
        (hidden + fresh).also { if (fresh.isNotEmpty()) defaults.putStrings("home.hidden", it.map { section -> section.raw }) }
    }
        set(value) { field = value; defaults.putStrings("home.hidden", value.map { it.raw }); changed() }

    /** Anime is also sent to Trakt (scrobbles, watched marks, My List); off leaves anime to AniList. */
    var animeToTrakt by bool("anime.sendToTrakt", true)

    /** ASS/SSA subtitles drawn with their own styles, positions, signs and fonts (libass). Beta. */
    var styledSubtitles by bool("player.styledSubtitles", true)

    /** Up Next passes over anime filler and recap episodes (MyAnimeList's flags). */
    var skipFiller by bool("anime.skipFiller", false)

    /** Anime with Japanese audio and subtitles, or an English dub: tracks and release ranking follow it. */
    var animeAudio: AnimeAudio
        get() = AnimeAudio.of(defaults.string("anime.audio"))
        set(value) { defaults.putString("anime.audio", value.raw); changed() }

    /** Anime Mode's Home: its own order and hidden sections. Sections added later join the end. */
    var animeHomeOrder: List<AnimeHomeSection> = run {
        val saved = (defaults.strings("anime.home.order") ?: emptyList()).mapNotNull(AnimeHomeSection::of)
        saved + AnimeHomeSection.entries.filter { it !in saved }
    }
        set(value) { field = value; defaults.putStrings("anime.home.order", value.map { it.raw }); changed() }
    var animeHomeHidden: Set<AnimeHomeSection> = (defaults.strings("anime.home.hidden") ?: emptyList()).mapNotNull(AnimeHomeSection::of).toSet()
        set(value) { field = value; defaults.putStrings("anime.home.hidden", value.map { it.raw }); changed() }
    val visibleAnimeHomeSections: List<AnimeHomeSection> get() = animeHomeOrder.filter { it !in animeHomeHidden }

    fun resetAnimeHomeLayout() {
        animeHomeOrder = AnimeHomeSection.entries.toList()
        animeHomeHidden = emptySet()
    }

    /** Set once first-run setup has been finished or skipped; Settings can open it again. */
    var setupFinished by bool("setup.finished",
        // Someone who already set the app up before setup existed shouldn't be walked through it.
        (DebridService.of(defaults.string("debrid.service"))?.let { it != DebridService.NONE } ?: false) || addons.isNotEmpty())
    var recentSearches by strings("search.recent", emptyList()); private set

    /** Home's sections in order, without the hidden ones. */
    val visibleHomeSections: List<HomeSection> get() = homeOrder.filter { it !in homeHidden }

    fun resetHomeLayout() {
        homeOrder = HomeSection.entries.toList()
        homeHidden = HomeSection.entries.filter { it.offByDefault }.toSet()
    }

    fun rememberSearch(text: String) {
        val trimmed = text.trim()
        if (trimmed.length < 2) return
        recentSearches = listOf(trimmed) + recentSearches.filter { !it.equals(trimmed, ignoreCase = true) }.take(9)
    }

    fun forgetSearch(text: String) { recentSearches = recentSearches.filter { it != text } }
    fun clearRecentSearches() { recentSearches = emptyList() }

    /** Reel's rules for which releases are listed, for every addon alike. */
    val rules: SourceRules get() = SourceRules(excludedQualities, maxSizeGB, cachedOnly, minSeeders)

    /** What decides between releases of the same quality. */
    val sourcePreferences: SourcePreferences
        get() = SourcePreferences(preferHDR, preferDolbyVision, preferAtmos, preferRemux, preferredGroups,
            if (preferAudioLanguageReleases) preferredAudioLanguage else "", matchDevice, Platform.device)

    /** The same, with the anime audio preference for an anime title. */
    fun sourcePreferences(anime: Boolean): SourcePreferences = sourcePreferences.copy(animeAudio = if (anime) animeAudio else null)

    /** The rules for a download: the same as streaming, with its own size ceiling when one is set. */
    val downloadQuery: SourceQuery
        get() {
            var rules = rules
            if (downloadMaxSizeGB > 0) rules = rules.copy(maxSizeGB = if (rules.maxSizeGB > 0) minOf(rules.maxSizeGB, downloadMaxSizeGB) else downloadMaxSizeGB)
            // A download needs a file that's ready now.
            return SourceQuery(rules.copy(cachedOnly = true), addons, usableAccounts, extensions = enabledExtensions)
        }

    /** Accounts with a key. */
    val usableAccounts: List<DebridLink> get() = debridAccounts.filter { it.isSet }

    val isDebridConfigured: Boolean get() = usableAccounts.isNotEmpty()

    /** Releases come from addons, and from source extensions when a debrid service can fetch what they find. */
    val canFindSources: Boolean get() = addons.any { it.enabled && it.hasStreams } || (fetchAccounts.isNotEmpty() && enabledExtensions.isNotEmpty())

    val sourceQuery: SourceQuery get() = SourceQuery(rules, addons, usableAccounts, extensions = enabledExtensions)

    val enabledExtensions: List<SourceExtension> get() = sourceExtensions.filter { it.enabled }

    /** Identifies the accounts in use, so a link resolved through one set is never reused with another. */
    val accountFingerprint: String get() = usableAccounts.joinToString(",") { it.fingerprint }.ifEmpty { "none" }

    /** The accounts that can fetch a release, in your order. */
    val fetchAccounts: List<DebridLink> get() = usableAccounts.filter { it.service.canFetch }

    /** Every settings key that belongs in a backup. */
    companion object {
        private const val ACCOUNTS = "debrid.accounts"
        val backupPrefixes = listOf(
            "debrid.accounts", "torrentio.", "player.", "playback.", "sources.", "subtitles.", "appearance.", "home.",
            "prefer.", "downloads.", "notify.", "browse.", "explore.", "library.", "search.", "setup.",
        )
    }
}
