import Foundation
import Observation

/// Releases sent to a debrid account without playing them: it fetches each in turn, and an alert
/// says when one is ready to play instantly. Two at a time; the rest wait. Kept on disk, and picked
/// up again after a restart (the service keeps fetching meanwhile, and the same torrent is found
/// again). Each goes to the first account that can fetch, unless it's already cached on another.
@MainActor
@Observable
final class DebridQueue {
    enum Status: String, Codable, Sendable { case waiting, fetching, ready, failed }

    struct Item: Codable, Identifiable, Equatable {
        var id: String
        var target: PlaybackTarget
        var source: StreamSource
        var status: Status = .waiting
        /// 0–100 while fetching.
        var percent: Double = 0
        var speed: Int64?
        var error: String?
        var addedAt = Date()
        /// The account fetching it, chosen when it starts.
        var service: DebridService?
    }

    static let maxAtOnce = 2
    private static let key = "debrid.queue"

    private(set) var items: [Item] = []
    /// Told when an item is ready to play.
    @ObservationIgnored var onReady: ((Item) -> Void)?

    @ObservationIgnored private let fetcher: @Sendable (DebridLink) -> TorrentFetcher?
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var accounts: [DebridLink] = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var fetches: [String: DebridFetch] = [:]

    var active: [Item] { items.filter { $0.status == .waiting || $0.status == .fetching } }

    init(fetcher: @escaping @Sendable (DebridLink) -> TorrentFetcher? = { Fetchers.make($0) },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         defaults: UserDefaults = .standard) {
        self.fetcher = fetcher
        self.sleep = sleep
        self.defaults = defaults
        items = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
    }

    /// Starts any waiting items (after launch, or once an account is set), with these accounts.
    func resume(accounts: [DebridLink]) {
        self.accounts = accounts.filter { $0.isSet && $0.service.canFetch }
        pump()
    }

    /// The account a release would go to: one that has it cached, else the first.
    func account(for source: StreamSource) -> DebridLink? {
        accounts.first { source.cachedOn.contains($0.service) } ?? accounts.first
    }

    /// Adds a release; the same file twice is one item. Two episodes of one pack are two files.
    /// With `service`, it goes to that account: the one already fetching it.
    func add(_ target: PlaybackTarget, source: StreamSource, service: DebridService? = nil) {
        guard !items.contains(where: { $0.source.fileKey == source.fileKey && $0.status != .failed }) else { return }
        items.removeAll { $0.source.fileKey == source.fileKey }
        var item = Item(id: "\(source.fileKey)@\(Int(Date().timeIntervalSince1970 * 1000))", target: target, source: source)
        item.service = service
        items.insert(item, at: 0)
        save()
        pump()
    }

    /// A release the waiting screen was fetching (Play When Ready) when something else started
    /// playing: the queue carries on watching it on the same account, and says when it's ready.
    func adopt(_ target: PlaybackTarget, source: StreamSource, service: DebridService, accounts: [DebridLink]) {
        if self.accounts.isEmpty { resume(accounts: accounts) }
        add(target, source: source, service: service)
    }

    /// Stops an item, and removes the torrent if Reel added it and it isn't finished.
    func remove(_ id: String) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        tasks.removeValue(forKey: id)?.cancel()
        let fetch = fetches.removeValue(forKey: id)
        items.removeAll { $0.id == id }
        save()
        if item.status != .ready, let fetch { Task { await fetch.forget() } }
        pump()
    }

    func retry(_ id: String) {
        update(id) { $0.status = .waiting; $0.error = nil; $0.percent = 0 }
        pump()
    }

    /// Ready and failed items go; what's still fetching stays.
    func clearFinished() {
        items = active
        save()
    }

    private func pump() {
        guard !accounts.isEmpty else { return }
        let running = items.filter { $0.status == .fetching && tasks[$0.id] != nil }.count
        let startable = items.filter { ($0.status == .waiting || $0.status == .fetching) && tasks[$0.id] == nil }
            .sorted { $0.addedAt < $1.addedAt }
            .prefix(max(0, Self.maxAtOnce - running))
        for item in startable { start(item) }
    }

    private func start(_ item: Item) {
        // An item keeps the account it started on, so a restart finds the same torrent again.
        let account = item.service.flatMap { service in accounts.first { $0.service == service } } ?? account(for: item.source)
        guard let account, let api = fetcher(account) else {
            update(item.id) { $0.status = .failed; $0.error = "\(item.service?.name ?? "The debrid service") isn't set up any more." }
            return
        }
        update(item.id) { $0.status = .fetching; $0.error = nil; $0.service = account.service }
        if let hash = item.source.infoHash { FetchOrigins.note(hash, target: item.target, source: item.source) }
        // Nobody is waiting at a screen: a slow release gets half an hour before it counts as stalled.
        let fetch = DebridFetch(fetcher: api, source: item.source, episode: item.target.episode?.number,
                                stallAfter: 30 * 60, interval: 10, sleep: sleep)
        fetches[item.id] = fetch
        let id = item.id
        tasks[id] = Task { [weak self] in
            do {
                _ = try await fetch.run { [weak self] state in
                    if case let .downloading(percent, speed, _) = state {
                        self?.update(id) { $0.percent = percent; $0.speed = speed }
                    }
                }
                guard let self else { return }
                self.update(id) { $0.status = .ready; $0.percent = 100; $0.speed = nil }
                if let done = self.items.first(where: { $0.id == id }) { self.onReady?(done) }
            } catch is CancellationError {
                return
            } catch {
                self?.update(id) { $0.status = .failed; $0.error = error.localizedDescription; $0.speed = nil }
            }
            self?.tasks[id] = nil
            self?.fetches[id] = nil
            self?.pump()
        }
    }

    private func update(_ id: String, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
        save()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(Array(items.prefix(100))), forKey: Self.key)
    }
}
