import Foundation
import Observation

/// Where a sign-in is kept: the Keychain in the app, memory in tests.
struct SecretStore: Sendable {
    var read: @Sendable (String) -> String?
    var write: @Sendable (String, String) -> Void

    static let keychain = SecretStore(read: { Keychain.read($0) }, write: { Keychain.write($0, for: $1) })
}

/// An anime list account per profile: its list, read on every sync, and changes made here
/// (episodes watched, titles listed, scores) sent back, queued while offline. Statuses come from
/// the service; the library's Anime Mode shelves use them once connected.
@MainActor
@Observable
final class TrackerStore {
    private(set) var viewer: TrackerViewer?
    private(set) var entries: [Int: TrackerEntry] = [:]
    private(set) var lastSync: Date?
    private(set) var syncError: String?
    private(set) var isSyncing = false
    private(set) var pending: [TrackerChange] = []
    private(set) var token: TrackerToken?
    var isConnected: Bool { token != nil }
    var tracker: Tracker { api.tracker }

    /// Statuses whose titles join My List, so Calendar and the timetable follow them.
    static let inProgress: Set<String> = ["CURRENT", "REPEATING", "PAUSED"]

    @ObservationIgnored private let api: TrackerAccount
    @ObservationIgnored private weak var library: Library?
    @ObservationIgnored private var profile = Profile(id: Profile.defaultID, name: "Me", symbol: "person.fill")
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let secrets: SecretStore
    /// One send at a time: two together would both send the head of the queue.
    @ObservationIgnored private var sending: Task<Void, Error>?
    /// Moves on every profile switch, so work begun for one account never lands in another's.
    @ObservationIgnored private var generation = 0

    private var tokenKey: String { profile.key("\(tracker.rawValue).token") }
    private var viewerKey: String { profile.key("\(tracker.rawValue).viewer") }
    private var queueKey: String { profile.key("\(tracker.rawValue).queue") }
    private var listFile: URL { profile.file("\(tracker.rawValue)-list") }

    init(api: TrackerAccount = AniListAccount(), defaults: UserDefaults = .standard, secrets: SecretStore = .keychain) {
        self.api = api
        self.defaults = defaults
        self.secrets = secrets
        load()
    }

    /// Another profile's account, list and queue.
    func switchProfile(_ profile: Profile) {
        generation += 1
        sending = nil
        isSyncing = false
        self.profile = profile
        load()
    }

    private func load() {
        token = secrets.read(tokenKey).flatMap { try? JSONDecoder().decode(TrackerToken.self, from: Data($0.utf8)) }
        viewer = defaults.data(forKey: viewerKey).flatMap { try? JSONDecoder().decode(TrackerViewer.self, from: $0) }
        pending = defaults.data(forKey: queueKey).flatMap { try? JSONDecoder().decode([TrackerChange].self, from: $0) } ?? []
        let list = (try? Data(contentsOf: listFile)).flatMap { try? JSONDecoder().decode([TrackerEntry].self, from: $0) } ?? []
        entries = Dictionary(list.map { ($0.mediaID, $0) }, uniquingKeysWith: { first, _ in first })
        lastSync = nil
        syncError = nil
    }

    /// Listens to the library, beside any other tracker: episodes finished and titles listed are sent.
    func attach(_ library: Library) {
        self.library = library
        let watchedBefore = library.trackerWatched
        let listedBefore = library.trackerWatchlistChange
        library.trackerWatched = { [weak self] targets, watched in
            watchedBefore?(targets, watched)
            if watched { self?.watched(targets) }
        }
        library.trackerWatchlistChange = { [weak self] item, included in
            listedBefore?(item, included)
            if included { self?.listed(item) }
        }
    }

    // MARK: Connecting

    /// Finishes sign-in with the token the service gave.
    func connect(_ token: TrackerToken) async throws {
        let generation = generation
        let viewer = try await api.viewer(token: token.accessToken)
        // The profile changed while the service answered: this sign-in isn't the new profile's.
        guard generation == self.generation else { return }
        store(token)
        self.viewer = viewer
        defaults.set(try? JSONEncoder().encode(viewer), forKey: viewerKey)
        syncError = nil
        await sync()
    }

    private func store(_ token: TrackerToken) {
        self.token = token
        if let data = try? JSONEncoder().encode(token) { secrets.write(String(decoding: data, as: UTF8.self), tokenKey) }
    }

    func disconnect() {
        generation += 1
        sending = nil
        isSyncing = false
        token = nil
        viewer = nil
        entries = [:]
        pending = []
        lastSync = nil
        secrets.write("", tokenKey)
        defaults.removeObject(forKey: viewerKey)
        defaults.removeObject(forKey: queueKey)
        try? FileManager.default.removeItem(at: listFile)
    }

    /// The token to use: refreshed first when it ends within a day and the service can refresh it.
    private func usableToken() async throws -> String? {
        guard let token else { return nil }
        if token.refreshToken != nil, token.expiresWithin(days: 1) {
            let generation = generation
            if let fresh = try await api.refresh(token), generation == self.generation {
                store(fresh)
                return fresh.accessToken
            }
        }
        return token.accessToken
    }

    // MARK: Syncing

    /// Sends what's queued, then reads the list; titles in progress join My List.
    func sync() async {
        guard token != nil, let userID = viewer?.id, !isSyncing else { return }
        let generation = generation
        isSyncing = true
        defer { if generation == self.generation { isSyncing = false } }
        do {
            guard let token = try await usableToken() else { return }
            try await send(token, userID: userID)
            let list = try await api.list(token: token, userID: userID)
            guard generation == self.generation else { return }
            entries = Dictionary(list.map { ($0.mediaID, $0) }, uniquingKeysWith: { first, _ in first })
            try? JSONEncoder().encode(list).write(to: listFile, options: .atomic)
            lastSync = Date()
            syncError = nil
            library?.importAnime(list.filter { Self.inProgress.contains($0.status) }.map(\.item))
        } catch is CancellationError {
        } catch let error as TrackerSignedOut {
            guard generation == self.generation else { return }
            disconnect()
            syncError = error.localizedDescription
        } catch {
            guard generation == self.generation else { return }
            syncError = error.localizedDescription
        }
    }

    /// Sends the queue in order; a change the service refuses outright is dropped, one that
    /// couldn't be sent waits. Joins a send already running rather than starting a second.
    private func send(_ token: String, userID: Int) async throws {
        if let sending { return try await sending.value }
        let generation = generation
        let title = tracker.title
        let task = Task { @MainActor [weak self] in
            while let self, generation == self.generation, let change = self.pending.first {
                do {
                    try await self.api.save(token: token, userID: userID, mediaID: change.mediaID, status: change.status,
                                            progress: change.progress, score: change.score)
                } catch let error as TrackerSignedOut {
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if HTTP.isOffline(error) || HTTP.isTransient(error) { throw error }
                    AppLog.record(title, error)
                }
                guard generation == self.generation else { return }
                // A newer change for the same title merged in while this one was sent stays, to go next.
                if self.pending.first == change { self.pending.removeFirst() }
                self.saveQueue()
            }
        }
        sending = task
        defer { if generation == self.generation { sending = nil } }
        try await task.value
    }

    /// Sends the queue now, outside a full sync.
    func flush() async {
        guard token != nil, let userID = viewer?.id else { return }
        let generation = generation
        do {
            guard let token = try await usableToken() else { return }
            try await send(token, userID: userID)
        } catch let error as TrackerSignedOut {
            guard generation == self.generation else { return }
            disconnect()
            syncError = error.localizedDescription
        } catch {
            guard generation == self.generation else { return }
            syncError = error.localizedDescription
        }
    }

    private func enqueue(_ change: TrackerChange) {
        guard isConnected else { return }
        if let index = pending.firstIndex(where: { $0.mediaID == change.mediaID }) {
            pending[index] = pending[index].then(change)
        } else {
            pending.append(change)
        }
        saveQueue()
        // What's sent is shown at once; the service's answer at the next sync has the last word.
        if var entry = entries[change.mediaID] {
            entry.status = change.status ?? entry.status
            entry.progress = max(entry.progress, change.progress ?? 0)
            entry.score = change.score ?? entry.score
            entries[change.mediaID] = entry
        }
        Task { await flush() }
    }

    private func saveQueue() {
        defaults.set(try? JSONEncoder().encode(pending), forKey: queueKey)
    }

    // MARK: What the library says

    /// Episodes (or a film) watched here: progress moves forward, never back.
    func watched(_ targets: [PlaybackTarget]) {
        for target in targets {
            guard let (mediaID, number) = tracker.episode(target) else { continue }
            let entry = entries[mediaID]
            let anime = target.item.anime
            guard let number else {
                if entry?.status != "COMPLETED" { enqueue(TrackerChange(mediaID: mediaID, status: "COMPLETED")) }
                continue
            }
            if let entry, entry.progress >= number { continue }
            let total = anime?.episodes ?? entry?.item.anime?.episodes
            let finished = total.map { number >= $0 } == true && (anime?.status ?? entry?.item.anime?.status) == "FINISHED"
            let status = finished ? "COMPLETED" : entry?.status == "REPEATING" ? "REPEATING" : "CURRENT"
            enqueue(TrackerChange(mediaID: mediaID, status: status, progress: number))
        }
    }

    /// A title added to My List goes on the list as Planning, unless it's already there.
    func listed(_ item: MediaItem) {
        guard isConnected, let mediaID = tracker.mediaID(item), entries[mediaID] == nil else { return }
        enqueue(TrackerChange(mediaID: mediaID, status: "PLANNING"))
        entries[mediaID] = TrackerEntry(mediaID: mediaID, status: "PLANNING", item: item)
    }

    /// A score out of 10 (0 removes it).
    func rate(_ item: MediaItem, score: Int) {
        guard let mediaID = tracker.mediaID(item) else { return }
        enqueue(TrackerChange(mediaID: mediaID, score: min(max(score, 0), 10) * 10))
    }

    func entry(for item: MediaItem) -> TrackerEntry? { tracker.mediaID(item).flatMap { entries[$0] } }

    func canTrack(_ item: MediaItem) -> Bool { isConnected && tracker.mediaID(item) != nil }

    /// The service's own statuses, for Anime Mode's Library once connected; each list follows the content rules.
    struct Shelves {
        var watching: [MediaItem]
        var planning: [MediaItem]
        var completed: [MediaItem]
        var paused: [MediaItem]
        var dropped: [MediaItem]
    }

    func shelves(_ library: Library) -> Shelves {
        let all = entries.values.sorted { $0.item.name.localizedCaseInsensitiveCompare($1.item.name) == .orderedAscending }
        func of(_ statuses: Set<String>) -> [MediaItem] {
            library.shown(all.filter { statuses.contains($0.status) }.map(\.item), hidingWatched: false)
        }
        return Shelves(watching: of(["CURRENT", "REPEATING"]), planning: of(["PLANNING"]), completed: of(["COMPLETED"]),
                       paused: of(["PAUSED"]), dropped: of(["DROPPED"]))
    }
}

/// Every anime list account, for the views: one object in the environment, since two stores of
/// the same type can't both be there.
@MainActor
@Observable
final class AnimeTrackers {
    let anilist: TrackerStore
    let mal: TrackerStore
    let kitsu: TrackerStore

    init(anilist: TrackerStore = TrackerStore(api: AniListAccount()), mal: TrackerStore = TrackerStore(api: MALAccount()),
         kitsu: TrackerStore = TrackerStore(api: KitsuAccount())) {
        self.anilist = anilist
        self.mal = mal
        self.kitsu = kitsu
    }

    /// In the order their shelves win in Anime Mode: AniList, MyAnimeList, Kitsu.
    var all: [TrackerStore] { [anilist, mal, kitsu] }
    var connected: [TrackerStore] { all.filter(\.isConnected) }

    func store(_ tracker: Tracker) -> TrackerStore {
        switch tracker {
        case .anilist: return anilist
        case .mal: return mal
        case .kitsu: return kitsu
        }
    }
}
