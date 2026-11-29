import Foundation
import Observation
import Combine
import AVFoundation
import VideoToolbox
import AetherEngine

@MainActor
@Observable
final class AppSettings {
    private let defaults = UserDefaults.standard

    var debridService: DebridService { didSet { defaults.set(debridService.rawValue, forKey: Keys.service) } }
    var debridKey: String { didSet { Keychain.write(debridKey.trimmingCharacters(in: .whitespacesAndNewlines), for: Keys.debridKey) } }
    /// A second debrid service whose cached releases fill in what the first hasn't got.
    var secondaryService: DebridService { didSet { defaults.set(secondaryService.rawValue, forKey: Keys.secondaryService) } }
    var secondaryKey: String { didSet { Keychain.write(secondaryKey.trimmingCharacters(in: .whitespacesAndNewlines), for: Keys.secondaryKey) } }
    var providers: [String] { didSet { defaults.set(providers, forKey: Keys.providers) } }
    var excludedQualities: [String] { didSet { defaults.set(excludedQualities, forKey: Keys.excluded) } }
    var sort: TorrentioSort { didSet { defaults.set(sort.rawValue, forKey: Keys.sort) } }
    var maxSizeGB: Int { didSet { defaults.set(maxSizeGB, forKey: Keys.maxSize) } }
    var cachedOnly: Bool { didSet { defaults.set(cachedOnly, forKey: Keys.cachedOnly) } }
    var preferredSubtitleLanguage: String { didSet { defaults.set(preferredSubtitleLanguage, forKey: Keys.subtitleLanguage) } }
    /// ISO 639-2 code; empty keeps each file's default track.
    var preferredAudioLanguage: String { didSet { defaults.set(preferredAudioLanguage, forKey: Keys.audioLanguage) } }
    var autoplaySubtitles: Bool { didSet { defaults.set(autoplaySubtitles, forKey: Keys.autoplaySubtitles) } }
    var autoPlayBest: Bool { didSet { defaults.set(autoPlayBest, forKey: Keys.autoPlayBest) } }
    /// Stremio addons whose streams are merged with Torrentio's.
    var addons: [StreamAddon] { didSet { defaults.set(try? JSONEncoder().encode(addons), forKey: Keys.addons) } }
    /// Resolve the likely pick on a title page and fetch its first bytes. Adds that release to the
    /// debrid account before Play is pressed, so it is off unless chosen.
    var prepareAhead: Bool { didSet { defaults.set(prepareAhead, forKey: Keys.prepareAhead) } }
    var subtitleScale: Double { didSet { defaults.set(subtitleScale, forKey: Keys.subtitleScale) } }
    /// ASS/SSA subtitles drawn with their own styles, positions, signs and fonts (libass). Beta.
    var styledSubtitles: Bool { didSet { defaults.set(styledSubtitles, forKey: Keys.styledSubtitles) } }
    /// Up Next passes over anime filler and recap episodes (MyAnimeList's flags).
    var skipFiller: Bool { didSet { defaults.set(skipFiller, forKey: Keys.skipFiller) } }
    var subtitleStyle: SubtitleStyle { didSet { defaults.set(subtitleStyle.rawValue, forKey: Keys.subtitleStyle) } }
    var subtitleColor: SubtitleColor { didSet { defaults.set(subtitleColor.rawValue, forKey: Keys.subtitleColor) } }
    /// How far above the bottom of the picture text subtitles sit, in points beyond the default.
    var subtitleLift: Double { didSet { defaults.set(subtitleLift, forKey: Keys.subtitleLift) } }
    /// How dark the box is behind text subtitles in the "Dark box" style.
    var subtitleBoxOpacity: Double { didSet { defaults.set(subtitleBoxOpacity, forKey: Keys.subtitleBoxOpacity) } }
    /// Grow subtitles with the system text size.
    var subtitleFollowsTextSize: Bool { didSet { defaults.set(subtitleFollowsTextSize, forKey: Keys.subtitleDynamicType) } }

    var subtitleAppearance: SubtitleAppearance {
        SubtitleAppearance(scale: subtitleScale, style: subtitleStyle, color: subtitleColor, lift: subtitleLift,
                           boxOpacity: subtitleBoxOpacity, followsTextSize: subtitleFollowsTextSize)
    }
    /// Search OpenSubtitles when a file has no subtitles in the preferred language.
    var searchOnlineSubtitles: Bool { didSet { defaults.set(searchOnlineSubtitles, forKey: Keys.onlineSubtitles) } }
    /// Show Skip Intro / Skip Credits when the file's chapters name them.
    var showSkipButtons: Bool { didSet { defaults.set(showSkipButtons, forKey: Keys.skipButtons) } }
    /// Offer the next episode near the end of one, and start it after a countdown.
    var autoPlayNext: Bool { didSet { defaults.set(autoPlayNext, forKey: Keys.autoPlayNext) } }
    /// Skip intros and recaps without a tap, when the file's chapters name them.
    var autoSkipIntro: Bool { didSet { defaults.set(autoSkipIntro, forKey: Keys.autoSkipIntro) } }
    var autoSkipRecap: Bool { didSet { defaults.set(autoSkipRecap, forKey: Keys.autoSkipRecap) } }
    /// Night mode: loud scenes come down and quiet ones up, for late evenings and thin walls.
    var nightMode: Bool { didSet { defaults.set(nightMode, forKey: Keys.nightMode) } }
    /// Extra level on the dialogue, in dB (0 is off).
    var dialogueBoostDB: Double { didSet { defaults.set(dialogueBoostDB, forKey: Keys.dialogueBoost) } }
    /// Raise sources mixed quietly to a common loudness.
    var liftQuietSources: Bool { didSet { defaults.set(liftQuietSources, forKey: Keys.liftQuiet) } }

    // MARK: HDR on this display (Mac)
    /// Map HDR10 brighter than the display down to its peak, with the engine's BT.2390 tone map,
    /// instead of leaving it to the monitor.
    var toneMapHDR: Bool { didSet { defaults.set(toneMapHDR, forKey: Keys.toneMapHDR) } }
    /// The display's peak brightness in nit; 0 estimates it from the display.
    var displayPeakNits: Double { didSet { defaults.set(displayPeakNits, forKey: Keys.displayPeakNits) } }
    /// Send Dolby Vision to Apple's own Dolby Vision mapping on any HDR display, rather than only
    /// its HDR10 base layer.
    var mapDolbyVision: Bool { didSet { defaults.set(mapDolbyVision, forKey: Keys.mapDolbyVision) } }

    /// The engine's audio shaping for these settings; inactive when all are off.
    var audioShaping: AudioShaping {
        AudioShaping(dialogueGainDB: dialogueBoostDB, compressor: nightMode ? .night : nil,
                     loudnessTargetLUFS: liftQuietSources ? -16 : nil)
    }

    // MARK: Torrentio
    var torrentioServer: String { didSet { defaults.set(torrentioServer, forKey: Keys.torrentioServer) } }
    /// Torrentio's language names ("french"), listed first in its results.
    var priorityLanguages: [String] { didSet { defaults.set(priorityLanguages, forKey: Keys.priorityLanguages) } }
    var perQualityLimit: Int { didSet { defaults.set(perQualityLimit, forKey: Keys.perQualityLimit) } }
    var minSeeders: Int { didSet { defaults.set(minSeeders, forKey: Keys.minSeeders) } }

    // MARK: Source preferences
    var preferHDR: Leaning { didSet { defaults.set(preferHDR.rawValue, forKey: Keys.preferHDR) } }
    var preferDolbyVision: Leaning { didSet { defaults.set(preferDolbyVision.rawValue, forKey: Keys.preferDV) } }
    var preferAtmos: Leaning { didSet { defaults.set(preferAtmos.rawValue, forKey: Keys.preferAtmos) } }
    var preferRemux: Leaning { didSet { defaults.set(preferRemux.rawValue, forKey: Keys.preferRemux) } }
    var preferredGroups: [String] { didSet { defaults.set(preferredGroups, forKey: Keys.preferredGroups) } }
    /// Favour releases that carry the preferred audio language.
    var preferAudioLanguageReleases: Bool { didSet { defaults.set(preferAudioLanguageReleases, forKey: Keys.preferAudioReleases) } }
    var matchDevice: Bool { didSet { defaults.set(matchDevice, forKey: Keys.matchDevice) } }

    // MARK: Debrid account
    /// What the service said about the account at the last check: plan end, user name.
    var debridAccount: DebridAccountInfo? {
        didSet { defaults.set(try? JSONEncoder().encode(debridAccount), forKey: Keys.debridAccount) }
    }

    // MARK: Offline copies
    var downloadsOverCellular: Bool { didSet { defaults.set(downloadsOverCellular, forKey: Keys.downloadsCellular) } }
    /// The largest release a download picks, in GB; 0 follows the streaming limit.
    var downloadMaxSizeGB: Int { didSet { defaults.set(downloadMaxSizeGB, forKey: Keys.downloadMaxSize) } }
    /// Delete finished downloads this many days after they were watched; 0 keeps them.
    var deleteWatchedDownloadsAfterDays: Int { didSet { defaults.set(deleteWatchedDownloadsAfterDays, forKey: Keys.deleteWatchedAfter) } }
    /// Save the preferred-language subtitles from OpenSubtitles with each download.
    var downloadSubtitles: Bool { didSet { defaults.set(downloadSubtitles, forKey: Keys.downloadSubtitles) } }

    // MARK: Notifications
    var notifyNewEpisodes: Bool { didSet { defaults.set(notifyNewEpisodes, forKey: Keys.notifyEpisodes) } }
    var notifyDownloads: Bool { didSet { defaults.set(notifyDownloads, forKey: Keys.notifyDownloads) } }

    // MARK: Browsing
    /// Leave watched films out of Explore and catalogue rows.
    var hideWatched: Bool { didSet { defaults.set(hideWatched, forKey: Keys.hideWatched) } }

    // MARK: Appearance
    var accent: AccentChoice {
        didSet { Theme.choice = accent; defaults.set(accent.rawValue, forKey: Keys.accent) }
    }
    var posterSize: PosterSize { didSet { defaults.set(posterSize.rawValue, forKey: Keys.posterSize) } }
    var showRatings: Bool { didSet { defaults.set(showRatings, forKey: Keys.showRatings) } }
    var heroAutoAdvance: Bool { didSet { defaults.set(heroAutoAdvance, forKey: Keys.heroAutoAdvance) } }

    // MARK: Home screen
    /// Every Home section in the order chosen, shown or not.
    var homeOrder: [HomeSection] { didSet { defaults.set(homeOrder.map(\.rawValue), forKey: Keys.homeOrder) } }
    var homeHidden: Set<HomeSection> { didSet { defaults.set(homeHidden.map(\.rawValue), forKey: Keys.homeHidden) } }
    /// Anime Mode's Home: its own order and hidden sections.
    /// Anime is also sent to Trakt (scrobbles, watched marks, My List); off leaves anime to AniList.
    var animeToTrakt: Bool { didSet { defaults.set(animeToTrakt, forKey: Keys.animeToTrakt) } }
    /// Anime with Japanese audio and subtitles, or an English dub: tracks and release ranking follow it.
    var animeAudio: AnimeAudio { didSet { defaults.set(animeAudio.rawValue, forKey: Keys.animeAudio) } }
    var animeHomeOrder: [AnimeHomeSection] { didSet { defaults.set(animeHomeOrder.map(\.rawValue), forKey: Keys.animeHomeOrder) } }
    var animeHomeHidden: Set<AnimeHomeSection> { didSet { defaults.set(animeHomeHidden.map(\.rawValue), forKey: Keys.animeHomeHidden) } }

    // MARK: Setup and search
    /// Set once the first-run setup has been finished or skipped; Settings can open it again.
    var setupFinished: Bool { didSet { defaults.set(setupFinished, forKey: Keys.setupFinished) } }
    private(set) var recentSearches: [String] { didSet { defaults.set(recentSearches, forKey: Keys.recentSearches) } }

    init() {
        debridService = DebridService(rawValue: defaults.string(forKey: Keys.service) ?? "") ?? .none
        debridKey = Keychain.read(Keys.debridKey) ?? ""
        secondaryService = DebridService(rawValue: defaults.string(forKey: Keys.secondaryService) ?? "") ?? .none
        secondaryKey = Keychain.read(Keys.secondaryKey) ?? ""
        providers = defaults.stringArray(forKey: Keys.providers) ?? []
        excludedQualities = defaults.stringArray(forKey: Keys.excluded) ?? ["scr", "cam"]
        sort = TorrentioSort(rawValue: defaults.string(forKey: Keys.sort) ?? "") ?? .quality
        maxSizeGB = defaults.object(forKey: Keys.maxSize) as? Int ?? 0
        cachedOnly = defaults.object(forKey: Keys.cachedOnly) as? Bool ?? true
        preferredSubtitleLanguage = defaults.string(forKey: Keys.subtitleLanguage) ?? Languages.deviceDefault
        preferredAudioLanguage = defaults.string(forKey: Keys.audioLanguage) ?? ""
        autoplaySubtitles = defaults.object(forKey: Keys.autoplaySubtitles) as? Bool ?? false
        autoPlayBest = defaults.object(forKey: Keys.autoPlayBest) as? Bool ?? false
        let savedAddons = (defaults.data(forKey: Keys.addons)).flatMap { try? JSONDecoder().decode([StreamAddon].self, from: $0) } ?? []
        addons = savedAddons
        prepareAhead = defaults.object(forKey: Keys.prepareAhead) as? Bool ?? false
        subtitleScale = defaults.object(forKey: Keys.subtitleScale) as? Double ?? 1
        subtitleStyle = SubtitleStyle(rawValue: defaults.string(forKey: Keys.subtitleStyle) ?? "") ?? .outline
        subtitleColor = SubtitleColor(rawValue: defaults.string(forKey: Keys.subtitleColor) ?? "") ?? .white
        subtitleLift = defaults.object(forKey: Keys.subtitleLift) as? Double ?? 0
        subtitleBoxOpacity = defaults.object(forKey: Keys.subtitleBoxOpacity) as? Double ?? 0.72
        subtitleFollowsTextSize = defaults.object(forKey: Keys.subtitleDynamicType) as? Bool ?? false
        searchOnlineSubtitles = defaults.object(forKey: Keys.onlineSubtitles) as? Bool ?? true
        showSkipButtons = defaults.object(forKey: Keys.skipButtons) as? Bool ?? true
        autoPlayNext = defaults.object(forKey: Keys.autoPlayNext) as? Bool ?? true
        autoSkipIntro = defaults.object(forKey: Keys.autoSkipIntro) as? Bool ?? false
        autoSkipRecap = defaults.object(forKey: Keys.autoSkipRecap) as? Bool ?? false
        nightMode = defaults.object(forKey: Keys.nightMode) as? Bool ?? false
        dialogueBoostDB = defaults.object(forKey: Keys.dialogueBoost) as? Double ?? 0
        liftQuietSources = defaults.object(forKey: Keys.liftQuiet) as? Bool ?? false
        toneMapHDR = defaults.object(forKey: Keys.toneMapHDR) as? Bool ?? true
        displayPeakNits = defaults.object(forKey: Keys.displayPeakNits) as? Double ?? 0
        mapDolbyVision = defaults.object(forKey: Keys.mapDolbyVision) as? Bool ?? true
        torrentioServer = defaults.string(forKey: Keys.torrentioServer) ?? Torrentio.base
        priorityLanguages = defaults.stringArray(forKey: Keys.priorityLanguages) ?? []
        perQualityLimit = defaults.object(forKey: Keys.perQualityLimit) as? Int ?? 0
        minSeeders = defaults.object(forKey: Keys.minSeeders) as? Int ?? 0
        preferHDR = Leaning(rawValue: defaults.string(forKey: Keys.preferHDR) ?? "") ?? .neutral
        preferDolbyVision = Leaning(rawValue: defaults.string(forKey: Keys.preferDV) ?? "") ?? .neutral
        preferAtmos = Leaning(rawValue: defaults.string(forKey: Keys.preferAtmos) ?? "") ?? .neutral
        preferRemux = Leaning(rawValue: defaults.string(forKey: Keys.preferRemux) ?? "") ?? .neutral
        preferredGroups = defaults.stringArray(forKey: Keys.preferredGroups) ?? []
        preferAudioLanguageReleases = defaults.object(forKey: Keys.preferAudioReleases) as? Bool ?? true
        matchDevice = defaults.object(forKey: Keys.matchDevice) as? Bool ?? true
        debridAccount = defaults.data(forKey: Keys.debridAccount).flatMap { try? JSONDecoder().decode(DebridAccountInfo.self, from: $0) }
        downloadsOverCellular = defaults.object(forKey: Keys.downloadsCellular) as? Bool ?? false
        downloadMaxSizeGB = defaults.object(forKey: Keys.downloadMaxSize) as? Int ?? 0
        deleteWatchedDownloadsAfterDays = defaults.object(forKey: Keys.deleteWatchedAfter) as? Int ?? 0
        downloadSubtitles = defaults.object(forKey: Keys.downloadSubtitles) as? Bool ?? true
        notifyNewEpisodes = defaults.object(forKey: Keys.notifyEpisodes) as? Bool ?? false
        notifyDownloads = defaults.object(forKey: Keys.notifyDownloads) as? Bool ?? true
        hideWatched = defaults.object(forKey: Keys.hideWatched) as? Bool ?? false
        let accent = AccentChoice(rawValue: defaults.string(forKey: Keys.accent) ?? "") ?? .rose
        self.accent = accent
        Theme.choice = accent
        posterSize = PosterSize(rawValue: defaults.string(forKey: Keys.posterSize) ?? "") ?? .medium
        showRatings = defaults.object(forKey: Keys.showRatings) as? Bool ?? true
        heroAutoAdvance = defaults.object(forKey: Keys.heroAutoAdvance) as? Bool ?? true
        // Sections added in later versions join the end of a saved order.
        let saved = (defaults.stringArray(forKey: Keys.homeOrder) ?? []).compactMap(HomeSection.init(rawValue:))
        homeOrder = saved + HomeSection.allCases.filter { !saved.contains($0) }
        var hidden = Set((defaults.stringArray(forKey: Keys.homeHidden) ?? []).compactMap(HomeSection.init(rawValue:)))
        // Sections this install hasn't met yet that start hidden (the anime rows) are hidden once, here.
        let known = Set(defaults.stringArray(forKey: Keys.homeKnown) ?? [])
        let fresh = HomeSection.allCases.filter { $0.offByDefault && !known.contains($0.rawValue) }
        defaults.set(HomeSection.allCases.map(\.rawValue), forKey: Keys.homeKnown)
        if !fresh.isEmpty {
            hidden.formUnion(fresh)
            defaults.set(hidden.map(\.rawValue), forKey: Keys.homeHidden)
        }
        homeHidden = hidden
        animeToTrakt = defaults.object(forKey: Keys.animeToTrakt) as? Bool ?? true
        styledSubtitles = defaults.object(forKey: Keys.styledSubtitles) as? Bool ?? true
        skipFiller = defaults.object(forKey: Keys.skipFiller) as? Bool ?? false
        animeAudio = AnimeAudio(rawValue: defaults.string(forKey: Keys.animeAudio) ?? "") ?? .sub
        let savedAnime = (defaults.stringArray(forKey: Keys.animeHomeOrder) ?? []).compactMap(AnimeHomeSection.init(rawValue:))
        animeHomeOrder = savedAnime + AnimeHomeSection.allCases.filter { !savedAnime.contains($0) }
        animeHomeHidden = Set((defaults.stringArray(forKey: Keys.animeHomeHidden) ?? []).compactMap(AnimeHomeSection.init(rawValue:)))
        recentSearches = defaults.stringArray(forKey: Keys.recentSearches) ?? []
        // Someone who already set the app up before setup existed shouldn't be walked through it.
        let configured = DebridService(rawValue: defaults.string(forKey: Keys.service) ?? "").map { $0 != .none } ?? false
        setupFinished = defaults.object(forKey: Keys.setupFinished) as? Bool ?? (configured || !savedAddons.isEmpty)
    }

    /// Home's sections in order, without the hidden ones.
    var visibleHomeSections: [HomeSection] { homeOrder.filter { !homeHidden.contains($0) } }

    var visibleAnimeHomeSections: [AnimeHomeSection] { animeHomeOrder.filter { !animeHomeHidden.contains($0) } }

    func resetAnimeHomeLayout() {
        animeHomeOrder = AnimeHomeSection.allCases
        animeHomeHidden = []
    }

    func resetHomeLayout() {
        homeOrder = HomeSection.allCases
        homeHidden = Set(HomeSection.allCases.filter(\.offByDefault))
    }

    func rememberSearch(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        recentSearches = [trimmed] + recentSearches.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }.prefix(9)
    }

    func forgetSearch(_ text: String) { recentSearches.removeAll { $0 == text } }
    func clearRecentSearches() { recentSearches = [] }

    var torrentio: TorrentioConfig {
        TorrentioConfig(
            service: debridService, key: debridKey, providers: providers,
            excludedQualities: excludedQualities, sort: sort, maxSizeGB: maxSizeGB, cachedOnly: cachedOnly,
            server: torrentioServer, priorityLanguages: priorityLanguages, perQualityLimit: perQualityLimit,
            minSeeders: minSeeders
        )
    }

    /// What decides between releases of the same quality.
    var sourcePreferences: SourcePreferences {
        SourcePreferences(hdr: preferHDR, dolbyVision: preferDolbyVision, atmos: preferAtmos, remux: preferRemux,
                          groups: preferredGroups, audioLanguage: preferAudioLanguageReleases ? preferredAudioLanguage : "",
                          matchDevice: matchDevice, device: Self.deviceSupport)
    }

    /// The same, with the anime audio preference for an anime title.
    func sourcePreferences(anime: Bool) -> SourcePreferences {
        var preferences = sourcePreferences
        preferences.animeAudio = anime ? animeAudio : nil
        return preferences
    }

    /// What this device's screen and chip can do, read once.
    static let deviceSupport: SourcePreferences.DeviceSupport = {
        let hdr = AVPlayer.eligibleForHDRPlayback
        let av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        // Every iPhone and iPad that plays HDR also plays Dolby Vision.
        return SourcePreferences.DeviceSupport(hdr: hdr, dolbyVision: hdr, av1: av1)
    }()

    /// The rules for a download: the same as streaming, with its own size ceiling when one is set.
    var downloadQuery: SourceQuery {
        var config = torrentio
        if downloadMaxSizeGB > 0 { config.maxSizeGB = config.maxSizeGB > 0 ? min(config.maxSizeGB, downloadMaxSizeGB) : downloadMaxSizeGB }
        var secondary = secondaryTorrentio
        secondary?.maxSizeGB = config.maxSizeGB
        return SourceQuery(torrentio: config, addons: addons, secondary: secondary)
    }

    var isDebridConfigured: Bool { torrentio.hasDebrid }

    /// Torrentio needs a debrid service to give playable links; an addon may not.
    var canFindSources: Bool { isDebridConfigured || addons.contains { $0.enabled && $0.hasStreams } }

    var sourceQuery: SourceQuery { SourceQuery(torrentio: torrentio, addons: addons, secondary: secondaryTorrentio) }

    /// The first service's rules with the second service's key, when one is set and differs.
    var secondaryTorrentio: TorrentioConfig? {
        guard secondaryService != .none, secondaryService != debridService else { return nil }
        var config = torrentio
        config.service = secondaryService
        config.key = secondaryKey
        return config.hasDebrid ? config : nil
    }

    private enum Keys {
        static let service = "debrid.service"
        static let debridKey = "debrid.key"
        static let secondaryService = "debrid.secondaryService"
        static let secondaryKey = "debrid.secondaryKey"
        static let providers = "torrentio.providers"
        static let excluded = "torrentio.excludedQualities"
        static let sort = "torrentio.sort"
        static let maxSize = "torrentio.maxSizeGB"
        static let cachedOnly = "torrentio.cachedOnly"
        static let subtitleLanguage = "player.subtitleLanguage"
        static let audioLanguage = "player.audioLanguage"
        static let autoplaySubtitles = "player.autoplaySubtitles"
        static let autoPlayBest = "playback.autoPlayBest"
        static let addons = "sources.addons"
        static let prepareAhead = "playback.prepareAhead"
        static let subtitleScale = "subtitles.scale"
        static let subtitleStyle = "subtitles.style"
        static let subtitleColor = "subtitles.color"
        static let subtitleLift = "subtitles.lift"
        static let subtitleBoxOpacity = "subtitles.boxOpacity"
        static let subtitleDynamicType = "subtitles.dynamicType"
        static let onlineSubtitles = "subtitles.online"
        static let skipButtons = "player.skipButtons"
        static let autoPlayNext = "player.autoPlayNext"
        static let accent = "appearance.accent"
        static let posterSize = "appearance.posterSize"
        static let showRatings = "appearance.showRatings"
        static let heroAutoAdvance = "appearance.heroAutoAdvance"
        static let homeOrder = "home.order"
        static let homeHidden = "home.hidden"
        static let homeKnown = "home.known"
        static let animeHomeOrder = "anime.home.order"
        static let animeToTrakt = "anime.sendToTrakt"
        static let animeAudio = "anime.audio"
        static let styledSubtitles = "player.styledSubtitles"
        static let skipFiller = "anime.skipFiller"
        static let animeHomeHidden = "anime.home.hidden"
        static let setupFinished = "setup.finished"
        static let recentSearches = "search.recent"
        static let autoSkipIntro = "player.autoSkipIntro"
        static let autoSkipRecap = "player.autoSkipRecap"
        static let nightMode = "player.nightMode"
        static let toneMapHDR = "player.toneMapHDR"
        static let displayPeakNits = "player.displayPeakNits"
        static let mapDolbyVision = "player.mapDolbyVision"
        static let dialogueBoost = "player.dialogueBoost"
        static let liftQuiet = "player.liftQuiet"
        static let torrentioServer = "torrentio.server"
        static let priorityLanguages = "torrentio.languages"
        static let perQualityLimit = "torrentio.limit"
        static let minSeeders = "torrentio.minSeeders"
        static let preferHDR = "prefer.hdr"
        static let preferDV = "prefer.dolbyVision"
        static let preferAtmos = "prefer.atmos"
        static let preferRemux = "prefer.remux"
        static let preferredGroups = "prefer.groups"
        static let preferAudioReleases = "prefer.audioLanguageReleases"
        static let matchDevice = "prefer.matchDevice"
        static let debridAccount = "debrid.account"
        static let downloadsCellular = "downloads.cellular"
        static let downloadMaxSize = "downloads.maxSizeGB"
        static let deleteWatchedAfter = "downloads.deleteWatchedAfterDays"
        static let downloadSubtitles = "downloads.subtitles"
        static let notifyEpisodes = "notify.episodes"
        static let notifyDownloads = "notify.downloads"
        static let hideWatched = "browse.hideWatched"
    }
}

enum SubtitleStyle: String, CaseIterable, Identifiable {
    case outline, shadow, box
    var id: String { rawValue }
    var title: String {
        switch self {
        case .outline: return "Outline"
        case .shadow: return "Drop shadow"
        case .box: return "Dark box"
        }
    }
}

enum SubtitleColor: String, CaseIterable, Identifiable {
    case white, yellow, cyan, green, pink
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

enum PosterSize: String, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var scale: CGFloat {
        switch self {
        case .small: return 0.84
        case .medium: return 1
        case .large: return 1.2
        }
    }
}

/// The parts Home is built from. Each can be hidden or moved under Settings → Home Screen.
enum HomeSection: String, CaseIterable, Identifiable, Codable {
    case hero, waiting, continueWatching, newEpisodes, myList
    case popularMovies, popularSeries, newMovies, topMovies, topSeries, newSeries
    case sciFi, animation, crimeSeries, comedy
    case trendingMovies, trendingSeries, recommendedMovies, recommendedSeries
    case trendingAnime, seasonAnime

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hero: return "Featured"
        case .waiting: return "Waiting on You"
        case .continueWatching: return "Continue Watching"
        case .newEpisodes: return "New Episodes"
        case .myList: return "My List"
        case .popularMovies: return "Popular Movies"
        case .popularSeries: return "Popular Series"
        case .newMovies: return "New Movies"
        case .topMovies: return "Top Rated Movies"
        case .topSeries: return "Top Rated Series"
        case .newSeries: return "New Series"
        case .sciFi: return "Sci-Fi"
        case .animation: return "Animation"
        case .crimeSeries: return "Crime Series"
        case .comedy: return "Comedy"
        case .trendingMovies: return "Trending Movies"
        case .trendingSeries: return "Trending Series"
        case .recommendedMovies: return "Movies for You"
        case .recommendedSeries: return "Series for You"
        case .trendingAnime: return "Trending Anime"
        case .seasonAnime: return "Anime This Season"
        }
    }

    var systemImage: String {
        switch self {
        case .hero: return "sparkles.rectangle.stack"
        case .waiting: return "bell.badge"
        case .continueWatching: return "play.circle"
        case .newEpisodes: return "calendar.badge.clock"
        case .myList: return "bookmark"
        case .trendingMovies, .trendingSeries, .trendingAnime: return "flame"
        case .seasonAnime: return "sparkles.tv"
        case .recommendedMovies, .recommendedSeries: return "hand.thumbsup"
        default: return catalogue?.0 == .series ? "tv" : "film"
        }
    }

    /// What an anime row lists, from AniList.
    var animeQuery: AnimeQuery? {
        switch self {
        case .trendingAnime: return AnimeQuery(sort: .trending)
        case .seasonAnime:
            let now = AniList.Season.of()
            return AnimeQuery(sort: .popularity, season: now.season, year: now.year)
        default: return nil
        }
    }

    /// Sections that start hidden, for new and existing installs alike, until turned on.
    var offByDefault: Bool { animeQuery != nil }

    /// What a Trakt row lists; these show once Trakt is connected.
    var traktList: (Trakt.Discovery, MediaKind)? {
        switch self {
        case .trendingMovies: return (.trending, .movie)
        case .trendingSeries: return (.trending, .series)
        case .recommendedMovies: return (.recommended, .movie)
        case .recommendedSeries: return (.recommended, .series)
        default: return nil
        }
    }

    /// What a catalogue row lists; nil for the sections built from your own library.
    var catalogue: (MediaKind, Cinemeta.Catalog, String?)? {
        let year = String(Calendar.current.component(.year, from: Date()))
        switch self {
        case .popularMovies: return (.movie, .popular, nil)
        case .popularSeries: return (.series, .popular, nil)
        case .newMovies: return (.movie, .newest, year)
        case .newSeries: return (.series, .newest, year)
        case .topMovies: return (.movie, .topRated, nil)
        case .topSeries: return (.series, .topRated, nil)
        case .sciFi: return (.movie, .popular, "Sci-Fi")
        case .animation: return (.movie, .popular, "Animation")
        case .crimeSeries: return (.series, .popular, "Crime")
        case .comedy: return (.movie, .popular, "Comedy")
        default: return nil
        }
    }
}
