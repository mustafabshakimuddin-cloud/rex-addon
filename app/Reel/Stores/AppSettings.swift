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

    /// Your debrid accounts, in order: the first that has a release ready plays it, and the first
    /// that can fetch one fetches it. The services are kept with the settings; each key is kept in
    /// the Keychain, under its service.
    var debridAccounts: [DebridLink] {
        didSet {
            var seen = Set<DebridService>()
            let kept = debridAccounts.filter { $0.service != .none && seen.insert($0.service).inserted }
                .map { DebridLink(service: $0.service, key: $0.key.trimmingCharacters(in: .whitespacesAndNewlines)) }
            for old in oldValue where !kept.contains(where: { $0.service == old.service }) { Keychain.write("", for: Self.keyName(old.service)) }
            for account in kept { Keychain.write(account.key, for: Self.keyName(account.service)) }
            defaults.set(kept.map(\.service.rawValue), forKey: Keys.accounts)
        }
    }

    /// The first account's service: what setup chooses, and what the account pages show.
    var debridService: DebridService {
        get { debridAccounts.first?.service ?? .none }
        set {
            guard newValue != debridService else { return }
            let rest = debridAccounts.dropFirst().filter { $0.service != newValue }
            debridAccounts = newValue == .none ? Array(rest) : [DebridLink(service: newValue, key: Keychain.read(Self.keyName(newValue)) ?? "")] + rest
        }
    }
    var debridKey: String {
        get { debridAccounts.first?.key ?? "" }
        set {
            guard let first = debridAccounts.first else { return }
            debridAccounts = [DebridLink(service: first.service, key: newValue)] + debridAccounts.dropFirst()
        }
    }

    private static func keyName(_ service: DebridService) -> String { "debrid.key.\(service.rawValue)" }

    /// Reads the list, or builds it once from the main and second service the app had before.
    private static func loadDebridAccounts(_ defaults: UserDefaults) -> [DebridLink] {
        if let saved = defaults.stringArray(forKey: Keys.accounts) {
            var seen = Set<DebridService>()
            return saved.compactMap(DebridService.init(rawValue:)).filter { $0 != .none && seen.insert($0).inserted }
                .map { DebridLink(service: $0, key: Keychain.read(keyName($0)) ?? "") }
        }
        var found: [DebridLink] = []
        if let main = DebridService(rawValue: defaults.string(forKey: "debrid.service") ?? ""), main != .none {
            found.append(DebridLink(service: main, key: Keychain.read("debrid.key") ?? ""))
        }
        if let second = DebridService(rawValue: defaults.string(forKey: "debrid.secondaryService") ?? ""), second != .none, !found.contains(where: { $0.service == second }) {
            found.append(DebridLink(service: second, key: Keychain.read("debrid.secondaryKey") ?? ""))
        }
        for account in found { Keychain.write(account.key.trimmingCharacters(in: .whitespacesAndNewlines), for: keyName(account.service)) }
        defaults.set(found.map(\.service.rawValue), forKey: Keys.accounts)
        return found
    }

    var excludedQualities: [String] { didSet { defaults.set(excludedQualities, forKey: Keys.excluded) } }
    var maxSizeGB: Int { didSet { defaults.set(maxSizeGB, forKey: Keys.maxSize) } }
    var cachedOnly: Bool { didSet { defaults.set(cachedOnly, forKey: Keys.cachedOnly) } }
    var preferredSubtitleLanguage: String { didSet { defaults.set(preferredSubtitleLanguage, forKey: Keys.subtitleLanguage) } }
    /// ISO 639-2 code; empty keeps each file's default track.
    var preferredAudioLanguage: String { didSet { defaults.set(preferredAudioLanguage, forKey: Keys.audioLanguage) } }
    var autoplaySubtitles: Bool { didSet { defaults.set(autoplaySubtitles, forKey: Keys.autoplaySubtitles) } }
    var autoPlayBest: Bool { didSet { defaults.set(autoPlayBest, forKey: Keys.autoPlayBest) } }
    /// The Stremio addons releases come from, and whose catalogues appear in Explore.
    var addons: [StreamAddon] { didSet { defaults.set(try? JSONEncoder().encode(addons), forKey: Keys.addons) } }
    /// Source extensions you installed. They find torrents that your debrid service fetches and plays.
    var sourceExtensions: [SourceExtension] { didSet { defaults.set(try? JSONEncoder().encode(sourceExtensions), forKey: Keys.sourceExtensions) } }
    /// The extension lists you added, by address.
    var extensionRepositories: [ExtensionRepository] {
        didSet { defaults.set(try? JSONEncoder().encode(extensionRepositories), forKey: Keys.extensionRepositories) }
    }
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

    // MARK: Player on the Mac
    /// Hand streams to IINA rather than Reel's own player window.
    var playInIINA: Bool { didSet { defaults.set(playInIINA, forKey: Keys.playInIINA) } }

    // MARK: HDR on this display (Mac)
    /// Map HDR10 brighter than the display down to its peak, with the engine's BT.2390 tone map,
    /// instead of leaving it to the monitor.
    var toneMapHDR: Bool { didSet { defaults.set(toneMapHDR, forKey: Keys.toneMapHDR) } }
    /// The display's peak brightness in nit; 0 estimates it from the display.
    var displayPeakNits: Double { didSet { defaults.set(displayPeakNits, forKey: Keys.displayPeakNits) } }
    /// Send Dolby Vision to Apple's own Dolby Vision mapping on any HDR display, rather than only
    /// its HDR10 base layer.
    var mapDolbyVision: Bool { didSet { defaults.set(mapDolbyVision, forKey: Keys.mapDolbyVision) } }

    // MARK: Fake HDR (Apple TV and Mac)
    /// Whether SDR titles start with fake HDR on. The player's switch changes it for one title only.
    var fakeHDRDefault: Bool { didSet { defaults.set(fakeHDRDefault, forKey: Keys.fakeHDRDefault) } }
    /// How far fake HDR lifts the highlights.
    var fakeHDRStrength: SDRToHDRStrength { didSet { defaults.set(fakeHDRStrength.rawValue, forKey: Keys.fakeHDRStrength) } }

    /// The engine's audio shaping for these settings; inactive when all are off.
    var audioShaping: AudioShaping {
        AudioShaping(dialogueGainDB: dialogueBoostDB, compressor: nightMode ? .night : nil,
                     loudnessTargetLUFS: liftQuietSources ? -16 : nil)
    }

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
        debridAccounts = Self.loadDebridAccounts(defaults)
        excludedQualities = defaults.stringArray(forKey: Keys.excluded) ?? ["scr", "cam"]
        maxSizeGB = defaults.object(forKey: Keys.maxSize) as? Int ?? 0
        cachedOnly = defaults.object(forKey: Keys.cachedOnly) as? Bool ?? true
        preferredSubtitleLanguage = defaults.string(forKey: Keys.subtitleLanguage) ?? Languages.deviceDefault
        preferredAudioLanguage = defaults.string(forKey: Keys.audioLanguage) ?? ""
        autoplaySubtitles = defaults.object(forKey: Keys.autoplaySubtitles) as? Bool ?? false
        autoPlayBest = defaults.object(forKey: Keys.autoPlayBest) as? Bool ?? false
        let savedAddons = (defaults.data(forKey: Keys.addons)).flatMap { try? JSONDecoder().decode([StreamAddon].self, from: $0) } ?? []
        addons = savedAddons
        sourceExtensions = defaults.data(forKey: Keys.sourceExtensions).flatMap { try? JSONDecoder().decode([SourceExtension].self, from: $0) } ?? []
        extensionRepositories = defaults.data(forKey: Keys.extensionRepositories)
            .flatMap { try? JSONDecoder().decode([ExtensionRepository].self, from: $0) } ?? []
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
        playInIINA = defaults.object(forKey: Keys.playInIINA) as? Bool ?? true
        displayPeakNits = defaults.object(forKey: Keys.displayPeakNits) as? Double ?? 0
        mapDolbyVision = defaults.object(forKey: Keys.mapDolbyVision) as? Bool ?? true
        fakeHDRDefault = defaults.object(forKey: Keys.fakeHDRDefault) as? Bool ?? false
        fakeHDRStrength = SDRToHDRStrength(rawValue: defaults.string(forKey: Keys.fakeHDRStrength) ?? "") ?? .standard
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
        let configured = !(defaults.stringArray(forKey: Keys.accounts) ?? []).isEmpty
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

    /// Reel's rules for which releases are listed, for every addon alike.
    var rules: SourceRules {
        SourceRules(excludedQualities: excludedQualities, maxSizeGB: maxSizeGB, cachedOnly: cachedOnly, minSeeders: minSeeders)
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
        var rules = rules
        if downloadMaxSizeGB > 0 { rules.maxSizeGB = rules.maxSizeGB > 0 ? min(rules.maxSizeGB, downloadMaxSizeGB) : downloadMaxSizeGB }
        // A download needs a file that's ready now.
        rules.cachedOnly = true
        return SourceQuery(rules: rules, addons: addons, accounts: usableAccounts, extensions: enabledExtensions)
    }

    /// Accounts with a key.
    var usableAccounts: [DebridLink] { debridAccounts.filter(\.isSet) }

    var isDebridConfigured: Bool { !usableAccounts.isEmpty }

    /// Releases come from addons, and from source extensions when a debrid service can fetch what they find.
    var canFindSources: Bool { addons.contains { $0.enabled && $0.hasStreams } || (!fetchAccounts.isEmpty && !enabledExtensions.isEmpty) }

    var sourceQuery: SourceQuery { SourceQuery(rules: rules, addons: addons, accounts: usableAccounts, extensions: enabledExtensions) }

    var enabledExtensions: [SourceExtension] { sourceExtensions.filter(\.enabled) }

    /// Identifies the accounts in use, so a link resolved through one set is never reused with another.
    var accountFingerprint: String {
        let joined = usableAccounts.map(\.fingerprint).joined(separator: ",")
        return joined.isEmpty ? "none" : joined
    }

    /// The accounts that can fetch a release, in your order.
    var fetchAccounts: [DebridLink] { usableAccounts.filter(\.service.canFetch) }

    private enum Keys {
        static let accounts = "debrid.accounts"
        static let excluded = "torrentio.excludedQualities"
        static let maxSize = "torrentio.maxSizeGB"
        static let cachedOnly = "torrentio.cachedOnly"
        static let subtitleLanguage = "player.subtitleLanguage"
        static let audioLanguage = "player.audioLanguage"
        static let autoplaySubtitles = "player.autoplaySubtitles"
        static let autoPlayBest = "playback.autoPlayBest"
        static let addons = "sources.addons"
        static let sourceExtensions = "sources.extensions"
        static let extensionRepositories = "sources.extensionLists"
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
        static let playInIINA = "player.mac.iina"
        static let displayPeakNits = "player.displayPeakNits"
        static let mapDolbyVision = "player.mapDolbyVision"
        static let fakeHDRDefault = "player.fakeHDRDefault"
        static let fakeHDRStrength = "player.fakeHDRStrength"
        static let dialogueBoost = "player.dialogueBoost"
        static let liftQuiet = "player.liftQuiet"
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
