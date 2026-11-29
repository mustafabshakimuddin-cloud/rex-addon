import Foundation
import Observation

/// What `AniListStore` asks of AniList; tests stand in for it.
protocol AniListAccount: Sendable {
    func viewer(token: String) async throws -> AniList.Viewer
    func list(token: String, userID: Int) async throws -> [AniList.ListEntry]
    func save(token: String, mediaID: Int, status: String?, progress: Int?, score: Int?) async throws
}

struct LiveAniListAccount: AniListAccount {
    func viewer(token: String) async throws -> AniList.Viewer { try await AniList.viewer(token: token) }
    func list(token: String, userID: Int) async throws -> [AniList.ListEntry] { try await AniList.list(token: token, userID: userID) }
    func save(token: String, mediaID: Int, status: String?, progress: Int?, score: Int?) async throws {
        try await AniList.save(token: token, mediaID: mediaID, status: status, progress: progress, score: score)
    }
}

/// Where a sign-in is kept: the Keychain in the app, memory in tests.
struct SecretStore: Sendable {
    var read: @Sendable (String) -> String?
    var write: @Sendable (String, String) -> Void

    static let keychain = SecretStore(read: { Keychain.read($0) }, write: { Keychain.write($0, for: $1) })
}

/// A change to send to AniList: only the fields set change. Kept on disk until AniList has it.
struct AniListChange: Codable, Equatable, Sendable {
    var mediaID: Int
    var status: String?
    var progress: Int?
    var score: Int?

    /// This change followed by a later one for the same title.
    func then(_ next: AniListChange) -> AniListChange {
        AniListChange(mediaID: mediaID, status: next.status ?? status,
                      progress: [progress, next.progress].compactMap { $0 }.max(), score: next.score ?? score)
    }
}

/// An AniList account per profile: its list, read on every sync, and changes made here (episodes
/// watched, titles listed, scores) sent back, queued while offline. Statuses come from AniList; the
/// library's Anime Mode shelves use them once connected.
@MainActor
@Observable
final class AniListStore {
    private(set) var viewer: AniList.Viewer?
    private(set) var entries: [Int: AniList.ListEntry] = [:]
    private(set) var lastSync: Date?
    private(set) var syncError: String?
    private(set) var isSyncing = false
    private(set) var pending: [AniListChange] = []
    private(set) var token: AniList.Token?
    var isConnected: Bool { token != nil }

    /// Statuses whose titles join My List, so Calendar and the timetable follow them.
    static let inProgress: Set<String> = ["CURRENT", "REPEATING", "PAUSED"]

    @ObservationIgnored private let api: AniListAccount
    @ObservationIgnored private weak var library: Library?
    @ObservationIgnored private var profile = Profile(id: Profile.defaultID, name: "Me", symbol: "person.fill")
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let secrets: SecretStore
    /// One send at a time: two together would both send the head of the queue.
    @ObservationIgnored private var sending: Task<Void, Error>?
    /// Moves on every profile switch, so work begun for one account never lands in another's.
    @ObservationIgnored private var generation = 0

    private var tokenKey: String { profile.key("anilist.token") }
    private var viewerKey: String { profile.key("anilist.viewer") }
    private var queueKey: String { profile.key("anilist.queue") }
    private var listFile: URL { profile.file("anilist-list") }

    init(api: AniListAccount = LiveAniListAccount(), defaults: UserDefaults = .standard, secrets: SecretStore = .keychain) {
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
        token = secrets.read(tokenKey).flatMap { try? JSONDecoder().decode(AniList.Token.self, from: Data($0.utf8)) }
        viewer = defaults.data(forKey: viewerKey).flatMap { try? JSONDecoder().decode(AniList.Viewer.self, from: $0) }
        pending = defaults.data(forKey: queueKey).flatMap { try? JSONDecoder().decode([AniListChange].self, from: $0) } ?? []
        let list = (try? Data(contentsOf: listFile)).flatMap { try? JSONDecoder().decode([AniList.ListEntry].self, from: $0) } ?? []
        entries = Dictionary(list.map { ($0.mediaID, $0) }, uniquingKeysWith: { first, _ in first })
        lastSync = nil
        syncError = nil
    }

    /// Listens to the library: episodes finished and titles listed are sent to AniList.
    func attach(_ library: Library) {
        self.library = library
        library.trackerWatched = { [weak self] targets, watched in if watched { self?.watched(targets) } }
        library.trackerWatchlistChange = { [weak self] item, included in if included { self?.listed(item) } }
    }

    // MARK: Connecting

    /// Finishes sign-in from the address AniList sent back.
    func connect(redirect: String) async throws {
        guard let token = AniList.token(redirect) else {
            throw AniList.Failure(message: "no sign-in came back. Try again.")
        }
        let viewer = try await api.viewer(token: token.accessToken)
        self.token = token
        self.viewer = viewer
        if let data = try? JSONEncoder().encode(token) { secrets.write(String(decoding: data, as: UTF8.self), tokenKey) }
        defaults.set(try? JSONEncoder().encode(viewer), forKey: viewerKey)
        syncError = nil
        await sync()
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

    // MARK: Syncing

    /// Sends what's queued, then reads the list; titles in progress join My List.
    func sync() async {
        guard let token, let userID = viewer?.id, !isSyncing else { return }
        let generation = generation
        isSyncing = true
        defer { if generation == self.generation { isSyncing = false } }
        do {
            try await send(token.accessToken)
            let list = try await api.list(token: token.accessToken, userID: userID)
            guard generation == self.generation else { return }
            entries = Dictionary(list.map { ($0.mediaID, $0) }, uniquingKeysWith: { first, _ in first })
            try? JSONEncoder().encode(list).write(to: listFile, options: .atomic)
            lastSync = Date()
            syncError = nil
            library?.importAnime(list.filter { Self.inProgress.contains($0.status) }.map(\.item))
        } catch is CancellationError {
        } catch let error as AniList.SignedOut {
            guard generation == self.generation else { return }
            disconnect()
            syncError = error.localizedDescription
        } catch {
            guard generation == self.generation else { return }
            syncError = error.localizedDescription
        }
    }

    /// Sends the queue in order; a change AniList refuses outright is dropped, one that couldn't be
    /// sent waits. Joins a send already running rather than starting a second.
    private func send(_ token: String) async throws {
        if let sending { return try await sending.value }
        let generation = generation
        let task = Task { @MainActor [weak self] in
            while let self, generation == self.generation, let change = self.pending.first {
                do {
                    try await self.api.save(token: token, mediaID: change.mediaID, status: change.status,
                                            progress: change.progress, score: change.score)
                } catch let error as AniList.SignedOut {
                    throw error
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if HTTP.isOffline(error) || HTTP.isTransient(error) { throw error }
                    AppLog.record("AniList", error)
                }
                guard generation == self.generation else { return }
                if self.pending.first?.mediaID == change.mediaID { self.pending.removeFirst() }
                self.saveQueue()
            }
        }
        sending = task
        defer { if generation == self.generation { sending = nil } }
        try await task.value
    }

    /// Sends the queue now, outside a full sync.
    func flush() async {
        guard let token else { return }
        let generation = generation
        do {
            try await send(token.accessToken)
        } catch let error as AniList.SignedOut {
            guard generation == self.generation else { return }
            disconnect()
            syncError = error.localizedDescription
        } catch {
            guard generation == self.generation else { return }
            syncError = error.localizedDescription
        }
    }

    private func enqueue(_ change: AniListChange) {
        guard isConnected else { return }
        if let index = pending.firstIndex(where: { $0.mediaID == change.mediaID }) {
            pending[index] = pending[index].then(change)
        } else {
            pending.append(change)
        }
        saveQueue()
        // What's sent is shown at once; AniList's answer at the next sync has the last word.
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

    /// Episodes (or a film) watched here: AniList's progress moves forward, never back.
    func watched(_ targets: [PlaybackTarget]) {
        for target in targets {
            guard let (mediaID, number) = anilistEpisode(target) else { continue }
            let entry = entries[mediaID]
            let anime = target.item.anime
            guard let number else {
                if entry?.status != "COMPLETED" { enqueue(AniListChange(mediaID: mediaID, status: "COMPLETED")) }
                continue
            }
            if let entry, entry.progress >= number { continue }
            let total = anime?.episodes ?? entry?.item.anime?.episodes
            let finished = total.map { number >= $0 } == true && (anime?.status ?? entry?.item.anime?.status) == "FINISHED"
            let status = finished ? "COMPLETED" : entry?.status == "REPEATING" ? "REPEATING" : "CURRENT"
            enqueue(AniListChange(mediaID: mediaID, status: status, progress: number))
        }
    }

    /// A title added to My List goes on AniList as Planning, unless it's already there.
    func listed(_ item: MediaItem) {
        guard let mediaID = anilistID(item), entries[mediaID] == nil else { return }
        enqueue(AniListChange(mediaID: mediaID, status: "PLANNING"))
        if isConnected { entries[mediaID] = AniList.ListEntry(mediaID: mediaID, status: "PLANNING", item: item) }
    }

    /// A score out of 10 (0 removes it).
    func rate(_ item: MediaItem, score: Int) {
        guard let mediaID = anilistID(item) else { return }
        enqueue(AniListChange(mediaID: mediaID, score: min(max(score, 0), 10) * 10))
    }

    func entry(for item: MediaItem) -> AniList.ListEntry? { anilistID(item).flatMap { entries[$0] } }

    /// The AniList entry and its own episode number for anything played: AniList titles directly,
    /// Cinemeta episodes through the mapping. A film has no number.
    func anilistEpisode(_ target: PlaybackTarget) -> (Int, Int?)? {
        let item = target.item
        if let id = AnimeCatalog.anilistID(item) {
            guard let episode = target.episode, item.anime?.isFilm != true else { return (id, nil) }
            return (id, episode.number)
        }
        guard let index = AnimeMappingStore.current else { return nil }
        guard let episode = target.episode else {
            return index.imdb(item.id).first { $0.type == "MOVIE" }?.anilistID.map { ($0, nil) }
        }
        guard let found = index.entry(imdbID: item.id, season: episode.season, episode: episode.number),
              let id = found.entry.anilistID else { return nil }
        return (id, found.episode)
    }

    func anilistID(_ item: MediaItem) -> Int? {
        AnimeCatalog.anilistID(item) ?? AnimeMappingStore.current.flatMap { AnimeLabelLookup.mainEntry($0.imdb(item.id))?.anilistID }
    }

    /// AniList's own statuses, for Anime Mode's Library once connected; each list follows the content rules.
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
