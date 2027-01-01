import Foundation
import Observation
import Combine
import AetherEngine

/// What the player opens with: a resolved, directly playable address.
struct PlayerSession: Identifiable, Equatable {
    let id = UUID()
    let target: PlaybackTarget
    let url: URL
    let source: StreamSource
    let startAt: Double?
    /// What to try next, in order, if this source fails before its first picture. Empty for a
    /// source the user picked by hand: they chose it, so they decide what happens next.
    var alternates: [StreamSource] = []
    var isLocal = false
    /// A downloaded subtitle file to add as a track, for offline copies.
    var localSubtitles: [URL] = []
    /// A file from the debrid account's own list: not a catalogue title, so it leaves no history,
    /// resume point or Trakt scrobble behind.
    var isCloud = false
    /// Opened again after iOS ended Reel in the background: mounts paused, as it was left, and
    /// picks the same tracks once the file is open.
    var reopened: InterruptedPlayback.TrackChoice?
}

/// Turns "play this" into a running player: find sources across the user's addons,
/// rank them by what has actually played before, resolve the best through the debrid service
/// (falling back to the next if one fails, before or after the player opens), and present it.
@MainActor
@Observable
final class PlaybackCenter {
    var session: PlayerSession? {
        didSet {
            // An episode playing from a pack: the next one comes from the same pack first.
            if let source = session?.source, source.isPack, session?.target.episode != nil, let hash = source.infoHash {
                PlayedPacks.note(hash)
            }
            // Connected to a TV: it plays there instead of here.
            if let session, playElsewhere?(session) == true { self.session = nil }
        }
    }
    /// Takes a video that is ready to play and plays it on a TV. False when none is connected.
    @ObservationIgnored var playElsewhere: ((PlayerSession) -> Bool)?
    /// Where the player on screen is, in seconds, for moving it to a TV.
    @ObservationIgnored var playerPosition: (() -> Double)?
    /// How long each addon and extension took in the latest search for a title (by video ID).
    private(set) var sourceTimings: [String: [SourceTiming]] = [:]
    private(set) var preparing: PlaybackTarget?
    var errorMessage: String?
    /// Why the release you picked didn't play, shown at the top of the list it reopens.
    var listNotice: String?
    var needsDebridSetup = false
    /// Set to show the source list for a title; RootView presents it.
    var choosingSource: PlaybackTarget?
    /// Shown briefly over the player while a failed source is being replaced.
    private(set) var fallbackNotice: String?
    /// Whether the source picked from that list should start over rather than resume.
    private(set) var chooseFromStart = false

    /// A release a debrid service is fetching before it can play: what the waiting screen shows.
    struct Fetching: Equatable {
        var target: PlaybackTarget
        var source: StreamSource
        var state: DebridFetch.State
        /// The service doing it, for the screen's wording.
        var service: DebridService = .realdebrid
        /// "Play when ready": the screen is gone, the fetch carries on, and an alert says when it's done.
        var hidden = false
        /// Shown when a release stalled or failed and the next one is being tried.
        var notice: String?
    }

    var fetching: Fetching?
    @ObservationIgnored private var currentFetch: DebridFetch?
    /// Episodes being prepared ahead, by video id: at most two at once.
    @ObservationIgnored private var preparingAhead: [String: Task<Void, Never>] = [:]
    /// Told when a fetch the user stepped away from is ready.
    @ObservationIgnored var onFetchReady: ((PlaybackTarget, DebridService) -> Void)?
    /// Told when a fetch the user stepped away from has to give way to something else that plays:
    /// the app hands it to the debrid queue, which keeps watching it and says when it's ready.
    @ObservationIgnored var onFetchHandOff: ((PlaybackTarget, StreamSource, DebridService) -> Void)?
    /// How long a release nobody is waiting for at the screen may go without progress.
    nonisolated static let unwatchedStall: TimeInterval = 30 * 60
    /// The accounts that can turn a bare torrent into a link, in your order. The app supplies them from the settings.
    @ObservationIgnored var fetchAccounts: () -> [DebridLink] = { [] }

    let memory: SourceMemory
    let downloads: DownloadStore

    private var work: Task<Void, Never>?
    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var sourceCache: [String: CachedSources] = [:]
    /// Counts searches per title: only the newest one writes its timings and the cache, so an
    /// older, slower search can't put its list or times over a newer one's.
    @ObservationIgnored private var sourceSearches: [String: Int] = [:]
    private var resolvedCache: [String: (url: URL, at: Date)] = [:]
    /// Run once the player's full-screen cover has finished closing (RootView calls
    /// `playerDismissed`), instead of guessing how long the animation takes.
    private var afterDismiss: (() -> Void)?
    private static let maxAttempts = 3
    private static let maxPreparing = 2

    /// Whether Reel plays this release through a debrid account's own API rather than the addon's
    /// link: a bare torrent, or one the addon's own service hasn't cached, when an account can fetch it.
    static func canFetch(_ source: StreamSource, settings: AppSettings) -> Bool {
        source.infoHash != nil && (source.isBareTorrent || !source.isCached) && !accounts(for: source, settings: settings).isEmpty
    }

    /// Whether a release can be picked at all: it has a link, or a debrid account can turn its torrent into one.
    static func canPlay(_ source: StreamSource, settings: AppSettings) -> Bool {
        source.isPlayable || canFetch(source, settings: settings)
    }

    /// The accounts to try for a release, in order: those that said they have it, then the others
    /// that can fetch, in your order.
    static func accounts(for source: StreamSource, settings: AppSettings) -> [DebridLink] {
        let accounts = settings.fetchAccounts
        return accounts.filter { source.cachedOn.contains($0.service) } + accounts.filter { !source.cachedOn.contains($0.service) }
    }

    /// A picked addon release whose link says it's still downloading can be watched on an account
    /// instead: it names its torrent, and an account here can fetch.
    static func canWait(for source: StreamSource, accounts: [DebridLink]) -> Bool {
        source.infoHash != nil && !accounts.isEmpty
    }

    /// Where to watch a picked addon release download: your accounts, the addon's own service first,
    /// or else the account its link was made for.
    static func waitAccounts(_ source: StreamSource, _ accounts: [DebridLink]) -> [DebridLink] {
        let ordered = Self.accounts(accounts, preferring: source.debridTag)
        // The account the link was made for is the one already downloading it: watched there
        // first, rather than added again to another service of yours.
        if let link = linkAccount(source), !ordered.contains(where: { $0.service == link.service }) {
            return [link] + ordered
        }
        return ordered
    }

    /// The release as a torrent to watch on the account until it's ready.
    static func waiting(_ source: StreamSource) -> StreamSource {
        var torrent = source
        torrent.cached = false
        torrent.url = nil
        return torrent
    }

    /// The debrid account an addon's link was made for, read from the link itself: Torrentio-style
    /// links name the service and key (`/resolve/realdebrid/KEY/…`), Comet's carry its settings. Used
    /// only on this device, to follow that link's download when no account is set up in Reel.
    static func linkAccount(_ source: StreamSource) -> DebridLink? {
        guard let url = source.url,
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath else { return nil }
        // Split before decoding, once: a key holding %2F stays one segment.
        let parts = path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
        var found: DebridLink?
        if let index = parts.firstIndex(of: "resolve"), parts.count > index + 2, let service = DebridService(rawValue: parts[index + 1].lowercased()) {
            found = DebridLink(service: service, key: parts[index + 2])
        } else {
            for part in parts {
                guard let config = Addons.cometConfig(part), let name = config["debridService"] as? String,
                      let service = DebridService(rawValue: name.lowercased()), let key = config["debridApiKey"] as? String else { continue }
                found = DebridLink(service: service, key: key)
                break
            }
        }
        guard let found, found.isSet, Fetchers.make(found) != nil else { return nil }
        return found
    }

    /// The account the addon used goes first: it already has the torrent.
    static func accounts(_ accounts: [DebridLink], preferring tag: String?) -> [DebridLink] {
        guard let service = DebridService(tag: tag) else { return accounts }
        return accounts.filter { $0.service == service } + accounts.filter { $0.service != service }
    }

    /// What a title's sources are searched with. With Instant only off, or for anime in Anime Mode,
    /// releases no service has cached yet are listed too, to be fetched.
    static func sourceQuery(for target: PlaybackTarget, settings: AppSettings, library: Library) -> SourceQuery {
        var query = settings.sourceQuery
        let fetches = !settings.fetchAccounts.isEmpty && (!settings.cachedOnly || (library.animeOnly && library.isAnimeTitle(target.item)))
        if fetches {
            query.rules.cachedOnly = false
            query.includesUncached = true
        }
        return query
    }
    private static let sourceLifetime: TimeInterval = 10 * 60
    private static let resolvedLifetime: TimeInterval = 30 * 60

    private struct CachedSources {
        let query: SourceQuery
        var sources: [StreamSource]
        let at: Date
    }

    init(memory: SourceMemory, downloads: DownloadStore) {
        self.memory = memory
        self.downloads = downloads
    }

    // MARK: Sources

    /// Every source for a title, from a ten-minute cache when the same search ran recently, so the
    /// list opens instantly after the title page has looked once.
    /// With `onUpdate`, the list so far is handed over each time an addon or extension answers, so
    /// a list can show while slower ones are still searching.
    func sources(for target: PlaybackTarget, query: SourceQuery, refresh: Bool = false,
                 onUpdate: (@MainActor @Sendable ([StreamSource]) -> Void)? = nil) async throws -> [StreamSource] {
        if !refresh, let cached = cachedSources(for: target, query: query) { return cached }
        let lookup = target.sourceLookup
        let extensionQuery = query.extensions.isEmpty ? nil : ExtensionQuery.make(target)
        let services = fetchAccounts().map(\.service)
        // Each release carries the episode it was found for, so a pack's file is that episode's.
        let episode = target.episode
        var partial: SourceFinder.Partial?
        if let report = onUpdate {
            partial = { @Sendable (found: [StreamSource]) async -> Void in
                await MainActor.run {
                    let kept = DownloadingMemory.mark(RefusedReleases.filter(found, fetchServices: services).map { $0.forEpisode(episode) })
                    report(kept)
                }
            }
        }
        let key = target.videoID
        let search = (sourceSearches[key] ?? 0) + 1
        sourceSearches[key] = search
        sourceTimings[key] = []
        let timing: SourceFinder.Timing = { @Sendable entry in await self.noteTiming(entry, for: key, search: search) }
        let found = try await SourceFinder.find(kind: lookup.kind, videoID: lookup.videoID, query: query, extensionQuery: extensionQuery,
                                                onUpdate: partial, onTiming: timing).map { $0.forEpisode(episode) }
        if sourceSearches[key] == search {
            sourceCache[target.videoID] = CachedSources(query: query, sources: found, at: Date())
            if sourceCache.count > 40, let oldest = sourceCache.min(by: { $0.value.at < $1.value.at })?.key {
                sourceCache[oldest] = nil
            }
        }
        return DownloadingMemory.mark(RefusedReleases.filter(found, fetchServices: services))
    }

    private func noteTiming(_ timing: SourceTiming, for key: String, search: Int) {
        guard sourceSearches[key] == search else { return }
        sourceTimings[key] = SourceTiming.adding(timing, to: sourceTimings[key] ?? [])
    }

    func cachedSources(for target: PlaybackTarget, query: SourceQuery) -> [StreamSource]? {
        guard let cached = sourceCache[target.videoID], cached.query == query,
              Date().timeIntervalSince(cached.at) < Self.sourceLifetime else { return nil }
        return DownloadingMemory.mark(RefusedReleases.filter(cached.sources, fetchServices: fetchAccounts().map(\.service)))
    }

    /// A debrid service refused this release outright (Real-Debrid's "infringing file"). It's
    /// remembered and left out of lists for that service from now on; nothing tries to get around it.
    private func noteRefused(_ source: StreamSource, service: DebridService?) {
        guard let hash = source.infoHash, let service else { return }
        RefusedReleases.note(hash, service: service)
    }

    /// The final address of a source, reused for half an hour on the same debrid account: a
    /// debrid link stays valid far longer than that, and resolving twice adds the same torrent to
    /// the account twice.
    func resolve(_ source: StreamSource, account: String, fresh: Bool = false) async throws -> URL {
        let key = account + "|" + source.fileKey
        if !fresh, let hit = resolvedCache[key], Date().timeIntervalSince(hit.at) < Self.resolvedLifetime {
            return hit.url
        }
        let url = source.isBareTorrent ? try await instant(source, accounts: fetchAccounts()) : try await resolveLink(source)
        resolvedCache[key] = (url, Date())
        return url
    }

    /// How long to wait between asks when a ready release is still being moved into the account.
    @ObservationIgnored var readyRetryDelay: TimeInterval = 2
    private static let readyRetries = 4

    /// An addon's link, followed to the file. A release marked ready can still answer "downloading"
    /// for a moment while the service moves it into the account (Real-Debrid does, now and then): it
    /// is asked again a few times, about 8 seconds in all, before that counts.
    private func resolveLink(_ source: StreamSource) async throws -> URL {
        var tries = 0
        while true {
            do {
                let url = try await StreamResolver.resolve(source)
                // Remembered, so the same torrent shows as ready from an addon that can't say.
                if source.isCached, let hash = source.infoHash, let service = DebridService(tag: source.debridTag) {
                    ReadyMemory.note(hash, service: service)
                }
                return url
            } catch ResolveError.downloading where source.isCached && tries < Self.readyRetries {
                tries += 1
                try await Task.sleep(nanoseconds: UInt64(readyRetryDelay * 1_000_000_000))
            } catch ResolveError.downloading where source.isCached {
                // Marked ready, but the service is still downloading it: don't show it as ready again.
                if let hash = source.infoHash, let service = DebridService(tag: source.debridTag) { ReadyMemory.forget(hash, service: service) }
                throw ResolveError.downloading
            } catch ResolveError.infringement {
                noteRefused(source, service: DebridService(tag: source.debridTag))
                throw ResolveError.infringement
            }
        }
    }

    /// A bare torrent that's ready on an account: its link, without waiting for a download.
    private func instant(_ source: StreamSource, accounts: [DebridLink]) async throws -> URL {
        let ordered = accounts.filter { source.cachedOn.contains($0.service) } + accounts.filter { !source.cachedOn.contains($0.service) }
        var last: Error = ResolveError.notCached
        for account in ordered {
            guard let fetcher = Fetchers.make(account) else { continue }
            do {
                return try await DebridFetch(fetcher: fetcher, source: source, instantOnly: true).run()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if (error as? DebridError)?.isRefusedFile == true { noteRefused(source, service: account.service) }
                last = error
            }
        }
        throw last
    }

    private func forgetResolved(_ source: StreamSource) {
        resolvedCache = resolvedCache.filter { !$0.key.hasSuffix("|" + source.fileKey) }
    }

    /// Called by a title page: look up its sources now so Play and the source list don't wait.
    /// With "Get streams ready" on, also resolve the likely pick and fetch its first bytes. A
    /// second after the page opens, so flicking through titles doesn't search for each one.
    func prefetch(_ target: PlaybackTarget, settings: AppSettings, library: Library, immediately: Bool = false, prepare: Bool? = nil,
                  preferPack: String? = nil) {
        guard settings.canFindSources else { return }
        // The same search Play and the source list run, so they find it cached.
        let query = Self.sourceQuery(for: target, settings: settings, library: library)
        let prepare = prepare ?? settings.prepareAhead
        let account = settings.accountFingerprint
        let preferences = settings.sourcePreferences(anime: AnimeCatalog.anilistID(target.item) != nil)
        prefetchTasks[target.videoID]?.cancel()
        prefetchTasks[target.videoID] = Task { [weak self] in
            if !immediately { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            guard !Task.isCancelled, let self, let all = try? await self.sources(for: target, query: query) else { return }
            guard prepare, !Task.isCancelled,
                  let top = SourceRanker.rank(all, memory: self.memory, preferences: preferences, preferPack: preferPack).first(where: \.isCached),
                  let url = try? await self.resolve(top, account: account) else { return }
            await Task.detached(priority: .utility) { _ = await AetherEngine.prewarm(url: url) }.value
        }
    }

    /// The title page closed before its prefetch ran: don't search for it.
    func cancelPrefetch(_ target: PlaybackTarget) {
        prefetchTasks[target.videoID]?.cancel()
        prefetchTasks[target.videoID] = nil
    }

    /// Opens the file and reads its real format, then remembers the answer for the source list.
    func verify(_ source: StreamSource, settings: AppSettings) async throws -> SourceVerification {
        let url = try await resolve(source, account: settings.accountFingerprint)
        let verification = try await SourceVerifier.verify(url: url)
        memory.store(verification, for: source)
        return verification
    }

    // MARK: Downloading

    /// Saves a title for offline viewing: the source given, or the one Play would have picked
    /// under the download size limit.
    func download(_ target: PlaybackTarget, settings: AppSettings, source: StreamSource? = nil) {
        guard settings.canFindSources else {
            needsDebridSetup = true
            return
        }
        let query = settings.downloadQuery
        let account = settings.accountFingerprint
        let preferences = settings.sourcePreferences
        let options = DownloadStore.Options(settings)
        Task { [weak self] in
            guard let self else { return }
            do {
                let candidates: [StreamSource]
                if let source {
                    candidates = [source]
                } else {
                    let all = try await self.sources(for: target, query: query)
                    candidates = SourceRanker.rank(all, memory: self.memory, preferences: preferences).filter(\.isCached)
                }
                try self.downloads.checkSpace(for: candidates.first)
                var lastError: Error = PlaybackError.noSources(any: true)
                for candidate in candidates.prefix(3) {
                    do {
                        let url = try await self.resolve(candidate, account: account)
                        try self.downloads.start(target, source: candidate, url: url, options: options)
                        return
                    } catch let error as DownloadError {
                        throw error
                    } catch {
                        lastError = error
                    }
                }
                throw lastError
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Downloads several episodes in order (a season, or the next few), skipping those saved.
    func download(_ episodes: [Episode], of item: MediaItem, settings: AppSettings) {
        let targets = episodes.filter(\.hasAired).map { PlaybackTarget(item: item, episode: $0) }
            .filter { downloads.item(for: $0) == nil }
        guard !targets.isEmpty else { return }
        Task { [weak self] in
            for target in targets {
                guard let self else { return }
                self.download(target, settings: settings)
                // One search at a time is kinder to the addons and the debrid service.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    /// Retry from Downloads: with resume data the transfer carries on; otherwise, or when the old
    /// link was refused, the same release is resolved again for a fresh link, since debrid links
    /// expire.
    func retryDownload(_ item: DownloadItem, settings: AppSettings) {
        if downloads.canResumeInPlace(item) {
            downloads.resume(item)
            return
        }
        let account = settings.accountFingerprint
        Task { [weak self] in
            guard let self else { return }
            do {
                self.forgetResolved(item.source)
                let url = try await self.resolve(item.source, account: account, fresh: true)
                self.downloads.restart(item, url: url)
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Playing

    func play(_ target: PlaybackTarget, settings: AppSettings, library: Library, source: StreamSource? = nil,
              fromStart: Bool = false, automatic: Bool = false, preferGroup: String? = nil, preferPack: String? = nil) {
        let startAt = fromStart ? nil : library.resumePosition(for: target)
        // A finished download plays from the device, with no network and no debrid service.
        if source == nil, let local = downloads.completedFile(for: target) {
            errorMessage = nil
            session = PlayerSession(target: target, url: local.url, source: local.source, startAt: startAt, isLocal: true,
                                    localSubtitles: local.subtitles)
            return
        }
        guard settings.canFindSources else {
            needsDebridSetup = true
            return
        }
        // Unless "play the best source automatically" is on, Play opens the source list.
        if source == nil && !settings.autoPlayBest && !automatic {
            chooseSource(for: target, fromStart: fromStart)
            return
        }
        releaseFetch()
        work?.cancel()
        preparing = target
        errorMessage = nil
        let query = Self.sourceQuery(for: target, settings: settings, library: library)
        let account = settings.accountFingerprint
        let preferences = settings.sourcePreferences(anime: library.isAnimeTitle(target.item))
        let fetchable = { (candidate: StreamSource) in Self.canFetch(candidate, settings: settings) }
        let accountsFor = { (candidate: StreamSource) in Self.accounts(for: candidate, settings: settings) }
        let waitForDownloads = !query.rules.cachedOnly
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let candidates: [StreamSource]
                if let source {
                    candidates = [source]
                } else {
                    let all = try await self.sources(for: target, query: query)
                    candidates = SourceRanker.rank(all, memory: self.memory, preferGroup: preferGroup, preferences: preferences, preferPack: preferPack)
                    guard !candidates.isEmpty else { throw PlaybackError.noSources(any: !all.isEmpty) }
                }
                do {
                    let fetchables = candidates.filter(fetchable)
                    let direct = candidates.filter { !fetchable($0) }
                    let fetchFirst = candidates.first.map(fetchable) ?? false
                    do {
                        if fetchFirst {
                            // A torrent for a debrid account: Reel adds it and plays it when ready, with its own
                            // waiting screen when it has to download first.
                            self.preparing = nil
                            try await self.fetch(target, candidates: Array(fetchables.prefix(source == nil ? Self.maxAttempts : 1)),
                                                 startAt: startAt, accountsFor: accountsFor, instantOnly: !waitForDownloads && source == nil,
                                                 picked: source != nil)
                        } else {
                            try await self.open(target, candidates: direct, startAt: startAt, account: account,
                                                attempts: source == nil ? Self.maxAttempts : 1, keepAlternates: source == nil)
                        }
                    } catch let error where source == nil && !(error is CancellationError) && !HTTP.isOffline(error)
                        && !(fetchFirst ? direct : fetchables).isEmpty {
                        // Play's pick: when the best kind of source fails (every torrent, or every addon
                        // link), the other kind is tried before giving up.
                        AppLog.record("Play \(target.displayTitle)", error)
                        if fetchFirst {
                            try await self.open(target, candidates: direct, startAt: startAt, account: account,
                                                attempts: Self.maxAttempts, keepAlternates: true)
                        } else {
                            self.preparing = nil
                            try await self.fetch(target, candidates: Array(fetchables.prefix(Self.maxAttempts)), startAt: startAt,
                                                 accountsFor: accountsFor, instantOnly: !waitForDownloads)
                        }
                    }
                } catch ResolveError.downloading where source.map({ Self.canWait(for: $0, accounts: Self.waitAccounts($0, accountsFor($0))) }) ?? false {
                    // The addon handed the release you picked to your debrid service, which is still
                    // downloading it: wait for it here, with its progress, rather than turning back.
                    guard let picked = source else { throw ResolveError.downloading }
                    self.preparing = nil
                    try await self.fetch(target, candidates: [Self.waiting(picked)], startAt: startAt,
                                         accountsFor: { _ in Self.waitAccounts(picked, accountsFor(picked)) })
                }
                // Anything else, a refusal over a copyright claim included, goes back to the list with
                // why: you picked this release, so another isn't played in its place.
            } catch is CancellationError {
                self.preparing = nil
            } catch {
                self.preparing = nil
                AppLog.record("Play \(target.displayTitle)", error)
                if source != nil {
                    // A release you picked: back to the list, with why, to pick another.
                    self.listNotice = PlaybackError.describe(error)
                    self.chooseSource(for: target, fromStart: fromStart)
                } else {
                    self.errorMessage = PlaybackError.describe(error)
                }
            }
        }
    }

    /// Fetches releases in turn until one is ready, then plays it. Each is tried on the accounts
    /// that can take it, in order: when an account refuses (a bad key, a full account, a limit), the
    /// next one gets the same release. A release that stalls or fails is removed (if Reel added it)
    /// and the next is tried, saying so on the waiting screen. With `instantOnly`, only releases an
    /// account has ready play; the rest are passed over.
    /// The debrid service refused the release itself (Real-Debrid's "infringing file").
    static func isRefusal(_ error: Error) -> Bool {
        (error as? DebridError)?.isRefusedFile == true || (error as? ResolveError) == .infringement
    }

    private func fetch(_ target: PlaybackTarget, candidates: [StreamSource], startAt: Double?,
                       accountsFor: (StreamSource) -> [DebridLink], instantOnly: Bool = false, notice firstNotice: String? = nil,
                       picked: Bool = false) async throws {
        var notice = firstNotice
        var lastError: Error?
        var refused = Set<DebridService>()
        var lastJob: DebridFetch?
        // Clears the waiting screen only while it is still this fetch's: a fetch that was replaced
        // leaves the next one's alone.
        func clearOwn() {
            guard currentFetch == nil || currentFetch === lastJob else { return }
            fetching = nil
            currentFetch = nil
        }
        for candidate in candidates {
            for account in accountsFor(candidate) where !refused.contains(account.service) {
                guard let fetcher = Fetchers.make(account) else { continue }
                let hidden = fetching?.hidden ?? false
                let job = DebridFetch(fetcher: fetcher, source: candidate, episode: target.episode?.number,
                                      stallAfter: hidden ? Self.unwatchedStall : 180, instantOnly: instantOnly || (candidate.isCached && !picked))
                try Task.checkCancellation()
                lastJob = job
                currentFetch = job
                fetching = Fetching(target: target, source: candidate, state: .adding, service: account.service, hidden: hidden, notice: notice)
                if let hash = candidate.infoHash { FetchOrigins.note(hash, target: target, source: candidate) }
                do {
                    // Only this fetch's own steps reach the screen: one that was replaced keeps quiet.
                    let url = try await job.run { [weak self, weak job] state in
                        guard let self, let job, self.currentFetch === job else { return }
                        self.fetching?.state = state
                    }
                    guard currentFetch === job else { throw CancellationError() }
                    let hidden = fetching?.hidden ?? false
                    fetching = nil
                    currentFetch = nil
                    if hidden {
                        onFetchReady?(target, account.service)
                    } else {
                        var playable = candidate
                        playable.cached = true
                        playable.url = url
                        session = PlayerSession(target: target, url: url, source: playable, startAt: startAt)
                    }
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error where HTTP.isOffline(error) {
                    clearOwn()
                    throw error
                } catch {
                    lastError = error
                    AppLog.record("Fetch \(candidate.releaseGroup ?? candidate.addon) on \(account.service.name)", error)
                    if let problem = error as? DebridError, problem.isAccountProblem {
                        // The account, not the release: try the same release on the next account.
                        refused.insert(account.service)
                        let next = accountsFor(candidate).first { !refused.contains($0.service) }?.service.name ?? "the next release".localized
                        notice = String(format: "%@ Trying %@.".localized, error.localizedDescription, next)
                        continue
                    }
                    if let problem = error as? DebridError, problem.isRefusedFile {
                        // The release, on every account of this service: remembered and left out of lists.
                        noteRefused(candidate, service: account.service)
                        refusedHere(candidate, target: target)
                        notice = String(format: "%@ Trying the next release.".localized, error.localizedDescription)
                        if accountsFor(candidate).contains(where: { $0.service != account.service && !refused.contains($0.service) }) { continue }
                        break
                    }
                    if (error as? DebridError)?.code != DebridFetch.notCached { memory.noteFailure(candidate, reason: error.localizedDescription) }
                    notice = String(format: "%@ Trying the next release.".localized, error.localizedDescription)
                    break
                }
            }
        }
        clearOwn()
        throw lastError ?? PlaybackError.noSources(any: true)
    }

    /// Drops a refused release from the remembered list, so the list shown next leaves it out.
    private func refusedHere(_ source: StreamSource, target: PlaybackTarget) {
        guard var cached = sourceCache[target.videoID] else { return }
        let services = fetchAccounts().map(\.service)
        cached.sources = RefusedReleases.filter(cached.sources, fetchServices: services)
        sourceCache[target.videoID] = cached
    }

    /// "Play when ready": the waiting screen goes, the fetch carries on, and a slow release gets as
    /// long as one sent to the queue before it counts as stalled.
    func hideFetch() {
        fetching?.hidden = true
        currentFetch?.allowLonger(Self.unwatchedStall)
    }

    /// Brings the waiting screen back for the fetch that's still going (from Downloads).
    func showFetch() {
        guard fetching != nil, session == nil else { return }
        fetching?.hidden = false
    }

    /// Something else is about to play, which ends the current fetch. One you stepped away from
    /// (Play When Ready) isn't lost: its torrent stays and the debrid queue carries on watching it.
    /// One still on screen is stopped as Cancel would. Either way the next play starts clean,
    /// with its own waiting screen.
    private func releaseFetch() {
        guard let current = fetching else { return }
        let job = currentFetch
        fetching = nil
        currentFetch = nil
        if current.hidden {
            onFetchHandOff?(current.target, current.source, current.service)
        } else if let job {
            Task { await job.forget() }
        }
    }

    /// Stops the fetch and removes the release, if Reel added it.
    func cancelFetch() {
        let job = currentFetch
        work?.cancel()
        fetching = nil
        currentFetch = nil
        if let job { Task { await job.forget() } }
    }

    /// Leaves this release and opens the list to pick another.
    func fetchAnother() {
        guard let target = fetching?.target else { return }
        cancelFetch()
        chooseSource(for: target)
    }

    /// Halfway through an episode, when uncached releases are being fetched (Instant only off, or
    /// Anime Mode), has the first account that can fetch the next one's best release if nothing is
    /// cached, so Up Next plays at once. Quiet, and no more than two at a time.
    func prepareAhead(_ next: PlaybackTarget, settings: AppSettings, library: Library) {
        let query = Self.sourceQuery(for: next, settings: settings, library: library)
        guard !query.rules.cachedOnly, preparingAhead[next.videoID] == nil, preparingAhead.count < Self.maxPreparing else { return }
        let fetchable = { (candidate: StreamSource) in Self.canFetch(candidate, settings: settings) }
        let accountsFor = { (candidate: StreamSource) in Self.accounts(for: candidate, settings: settings) }
        preparingAhead[next.videoID] = Task { [weak self] in
            defer { self?.preparingAhead[next.videoID] = nil }
            guard let self, let all = try? await self.sources(for: next, query: query), !all.contains(where: \.isCached),
                  let best = SourceRanker.rank(all, memory: self.memory).first(where: fetchable),
                  let account = accountsFor(best).first, let fetcher = Fetchers.make(account) else { return }
            do {
                _ = try await DebridFetch(fetcher: fetcher, source: best, episode: next.episode?.number, interval: 15).run()
                AppLog.record("Prepare", "\(next.displayTitle) is ready on \(account.service.name)")
            } catch {
                AppLog.record("Prepare \(next.displayTitle)", error)
            }
        }
    }

    /// Plays a file straight from the debrid account's list.
    func playCloudFile(name: String, size: Int64, url: URL) {
        let item = MediaItem(id: "cloud:\(url.lastPathComponent)", kind: .movie, name: name)
        let source = StreamSource(id: url.absoluteString, addon: "Debrid", addonHost: nil,
                                  quality: StremioStreams.RawStream.quality(nameLines: [], haystack: name),
                                  tags: StremioStreams.RawStream.tags(nameLines: [], haystack: name), release: name,
                                  file: nil, size: size > 0 ? ByteCountFormatter.string(fromByteCount: size, countStyle: .file) : nil,
                                  sizeBytes: Double(size), seeders: nil, provider: nil, languages: nil, debridTag: nil,
                                  cached: true, url: url, infoHash: nil, fileIndex: nil, bingeGroup: nil)
        errorMessage = nil
        session = PlayerSession(target: PlaybackTarget(item: item), url: url, source: source, startAt: nil, isLocal: true, isCloud: true)
    }

    /// Resolves candidates in order until one gives an address, then presents the player with the
    /// rest kept as alternates.
    private func open(_ target: PlaybackTarget, candidates: [StreamSource], startAt: Double?, account: String,
                      attempts: Int, keepAlternates: Bool) async throws {
        var lastError: Error?
        for (index, candidate) in candidates.prefix(attempts).enumerated() {
            try Task.checkCancellation()
            do {
                let url = try await resolve(candidate, account: account)
                try Task.checkCancellation()
                preparing = nil
                let rest = keepAlternates ? Array(candidates.dropFirst(index + 1).prefix(4)) : []
                session = PlayerSession(target: target, url: url, source: candidate, startAt: startAt, alternates: rest)
                return
            } catch let error as ResolveError where error == .accessDenied {
                throw error  // every source will fail the same way
            } catch is CancellationError {
                throw CancellationError()
            } catch let error where HTTP.isOffline(error) {
                // No network: the source isn't at fault, and the next one won't fare better.
                throw error
            } catch {
                // Not ready yet isn't the release's fault: it says nothing about whether it plays.
                if (error as? ResolveError) != .downloading { memory.noteFailure(candidate, reason: error.localizedDescription) }
                AppLog.record("Resolve \(candidate.releaseGroup ?? candidate.addon)", error)
                lastError = error
            }
        }
        throw lastError ?? PlaybackError.noSources(any: true)
    }

    /// The player reports its first picture: this source works.
    func playerStarted(_ session: PlayerSession) {
        guard !session.isLocal else { return }
        memory.noteSuccess(session.source)
    }

    func playerStalled(_ session: PlayerSession) {
        guard !session.isLocal else { return }
        memory.noteStall(session.source)
    }

    /// RootView: the player's cover has finished closing.
    func playerDismissed() {
        let next = afterDismiss
        afterDismiss = nil
        next?()
    }

    /// Closes the player, then runs `next` once it is off screen.
    private func closePlayer(then next: @escaping () -> Void) {
        if session == nil {
            next()
        } else {
            afterDismiss = next
            session = nil
        }
    }

    /// The player could not open its source. Remember that, and when the source was picked
    /// automatically, quietly move on to the next one. Returns whether a replacement is coming.
    @discardableResult
    func playerFailed(_ failed: PlayerSession, reason: String, position: Double?, offline: Bool = false,
                      settings: AppSettings) -> Bool {
        guard !failed.isLocal else { return false }
        forgetResolved(failed.source)
        if !offline { memory.noteFailure(failed.source, reason: reason) }
        AppLog.record("Player \(failed.target.displayTitle)", reason)
        guard !failed.alternates.isEmpty, !offline else { return false }
        fallbackNotice = "That source didn't open. Trying the next one…"
        let startAt = position.flatMap { $0 > 5 ? $0 : nil } ?? failed.startAt
        let account = settings.accountFingerprint
        releaseFetch()
        work?.cancel()
        preparing = failed.target
        closePlayer { [weak self] in
            guard let self else { return }
            self.work = Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.open(failed.target, candidates: failed.alternates, startAt: startAt, account: account,
                                        attempts: Self.maxAttempts, keepAlternates: true)
                } catch is CancellationError {
                    self.preparing = nil
                } catch {
                    self.preparing = nil
                    self.errorMessage = PlaybackError.describe(error)
                }
                self.fallbackNotice = nil
            }
        }
        return true
    }

    /// The link of a source that was playing stopped working (a debrid link expired, a long
    /// pause): resolve the same release again for a fresh address. The player reloads it.
    func reconnect(_ session: PlayerSession, settings: AppSettings) async throws -> URL {
        guard !session.isLocal else { return session.url }
        forgetResolved(session.source)
        return try await resolve(session.source, account: settings.accountFingerprint, fresh: true)
    }

    /// The next episode ready to play without opening it: the release `playNext` would pick, from
    /// those that are ready at once. `check` turns its address into the one to use, or throws to
    /// pass over the release.
    func readyNext(_ target: PlaybackTarget, after current: PlayerSession, settings: AppSettings, library: Library,
                   check: @MainActor (URL, StreamSource) async throws -> URL) async throws -> PlayerSession? {
        guard settings.canFindSources else { return nil }
        let all = try await sources(for: target, query: Self.sourceQuery(for: target, settings: settings, library: library))
        let ranked = SourceRanker.rank(all, memory: memory, preferGroup: current.source.bingeGroup,
                                       preferences: settings.sourcePreferences(anime: library.isAnimeTitle(target.item)), preferPack: current.source.infoHash)
        let cached = ranked.filter(\.isCached)
        for (index, candidate) in cached.prefix(Self.maxAttempts).enumerated() {
            try Task.checkCancellation()
            do {
                let url = try await check(resolve(candidate, account: settings.accountFingerprint), candidate)
                // What comes after it, should the player not open it.
                return PlayerSession(target: target, url: url, source: candidate, startAt: nil,
                                     alternates: Array(cached.dropFirst(index + 1).prefix(Self.maxAttempts)))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if HTTP.isOffline(error) { throw error }
                AppLog.record("Next \(candidate.releaseGroup ?? candidate.addon)", error)
            }
        }
        return nil
    }

    /// A release that can't be sent to the TV: the next one Play would try, or the list with why.
    func passOver(_ session: PlayerSession, reason: String, settings: AppSettings) {
        guard !session.alternates.isEmpty else {
            listNotice = reason
            chooseSource(for: session.target)
            return
        }
        releaseFetch()
        work?.cancel()
        preparing = session.target
        work = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.open(session.target, candidates: session.alternates, startAt: session.startAt, account: settings.accountFingerprint,
                                    attempts: Self.maxAttempts, keepAlternates: true)
            } catch {
                self.preparing = nil
                guard !(error is CancellationError) else { return }
                self.listNotice = reason
                self.chooseSource(for: session.target)
            }
        }
    }

    /// Closes the player here, then lets the TV take over.
    func closeForTV(then next: @escaping () -> Void) { closePlayer(then: next) }

    // MARK: Reopening after iOS ended Reel

    /// iOS ended Reel while it was in the background with a video open (it frees memory that way):
    /// open the same file from the same source again at the moment it was left, paused. A catalogue
    /// release gets a fresh link from the same addon and debrid service, never another release; a
    /// download plays from the device again. If the same file can't be had, nothing else is tried:
    /// Reel stays where it opened and says so, and Play carries on from the saved place as before.
    func reopen(_ saved: InterruptedPlayback, settings: AppSettings) {
        guard session == nil, preparing == nil, fetching == nil else { return }
        let target = saved.target
        if saved.isCloud {
            session = PlayerSession(target: target, url: saved.url, source: saved.source, startAt: saved.position,
                                    isLocal: true, isCloud: true, reopened: saved.tracks)
            return
        }
        if saved.isLocal {
            guard let local = downloads.completedFile(for: target) else { couldNotReopen(target); return }
            session = PlayerSession(target: target, url: local.url, source: local.source, startAt: saved.position,
                                    isLocal: true, localSubtitles: local.subtitles, reopened: saved.tracks)
            return
        }
        releaseFetch()
        work?.cancel()
        preparing = target
        errorMessage = nil
        let account = settings.accountFingerprint
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await self.freshLink(for: saved.source, account: account)
                self.preparing = nil
                self.session = PlayerSession(target: target, url: url, source: saved.source, startAt: saved.position,
                                             reopened: saved.tracks)
            } catch is CancellationError {
                self.preparing = nil
            } catch {
                self.preparing = nil
                AppLog.record("Reopen \(target.displayTitle)", error)
                self.couldNotReopen(target)
            }
        }
    }

    /// A new link for the very same file. The addon's link is followed again first. A release that
    /// Reel fetched through the debrid account itself only keeps the account's own download link,
    /// which can expire: then the same torrent and file are asked of the account again, the service
    /// it played from first.
    func freshLink(for source: StreamSource, account: String) async throws -> URL {
        forgetResolved(source)
        do {
            return try await resolve(source, account: account, fresh: true)
        } catch let first {
            guard source.infoHash != nil, !source.isBareTorrent, !Self.isRefusal(first) else { throw first }
            let accounts = fetchAccounts()
            guard !accounts.isEmpty else { throw first }
            var bare = source
            bare.url = nil
            let original = DebridService(tag: source.debridTag)
            let ordered = accounts.filter { $0.service == original } + accounts.filter { $0.service != original }
            return try await instant(bare, accounts: ordered)
        }
    }

    private func couldNotReopen(_ target: PlaybackTarget) {
        errorMessage = String(format: "Reel was closed while you were away, and %@ couldn't be opened again from the same source. Play it to carry on from your saved place.".localized,
                              target.displayTitle)
    }

    func chooseSource(for target: PlaybackTarget, fromStart: Bool = false) {
        chooseFromStart = fromStart
        choosingSource = target
    }

    /// From the player: close it (its progress is saved on the way out), then offer the list.
    func switchSource(for target: PlaybackTarget) {
        closePlayer { [weak self] in self?.chooseSource(for: target) }
    }

    /// Up Next: close this episode and start the next from the same pack, or the same kind of release.
    func playNext(_ target: PlaybackTarget, after current: PlayerSession, settings: AppSettings, library: Library) {
        closePlayer { [weak self] in
            self?.play(target, settings: settings, library: library, fromStart: true, automatic: true,
                       preferGroup: current.source.bingeGroup, preferPack: current.source.infoHash)
        }
    }

    func cancel() {
        releaseFetch()
        work?.cancel()
        work = nil
        preparing = nil
        fallbackNotice = nil
    }
}

enum PlaybackError: LocalizedError {
    case noSources(any: Bool)

    var errorDescription: String? {
        switch self {
        case .noSources(any: true): return "Releases were found, but none can stream right now. Try the Sources list or relax the filters in Settings."
        case .noSources(any: false): return "No releases were found for this title yet."
        }
    }

    /// What to tell the user, with the network named when it is the cause, and no key in sight.
    static func describe(_ error: Error) -> String {
        if HTTP.isOffline(error) { return "You seem to be offline. Check your connection and try again." }
        return Redact.text(error.localizedDescription)
    }
}
