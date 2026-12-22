import Foundation
import Observation

/// What the debrid accounts are downloading right now, straight from each service, for the
/// Downloads screen: refreshed every few seconds while a screen is watching, and not at all otherwise.
/// Real-Debrid, AllDebrid, Premiumize and TorBox are read.
@MainActor
@Observable
final class DebridTransfers {
    private(set) var transfers: [DebridTransfer] = []
    /// An account that couldn't be read on the last look, and why.
    private(set) var problems: [DebridService: String] = [:]
    /// Whether the accounts have answered at least once.
    private(set) var loaded = false

    /// The accounts to read: the app supplies them from the settings.
    @ObservationIgnored var accounts: () -> [DebridLink] = { [] }
    static let interval: TimeInterval = 3

    @ObservationIgnored private let fetcher: @Sendable (DebridLink) -> TorrentFetcher?
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored private var watchers = 0
    @ObservationIgnored private var loop: Task<Void, Never>?

    init(fetcher: @escaping @Sendable (DebridLink) -> TorrentFetcher? = { Fetchers.make($0) },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.fetcher = fetcher
        self.sleep = sleep
    }

    /// Every account once, of any service: yours, and any an addon's link downloads to.
    var readable: [DebridLink] {
        var seen = Set<String>()
        return accounts().filter { $0.isSet && fetcher($0) != nil && seen.insert($0.fingerprint).inserted }
    }

    /// What the screen lists: everything still on its way or failed, and what finished lately.
    var visible: [DebridTransfer] { DebridTransfer.visible(transfers, known: FetchOrigins.hashes) }

    /// A screen starts watching: the first one starts the refreshes.
    func watch() {
        watchers += 1
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                try? await self.sleep(Self.interval)
            }
        }
    }

    /// A screen stops watching: the last one stops the refreshes.
    func unwatch() {
        watchers = max(0, watchers - 1)
        guard watchers == 0 else { return }
        loop?.cancel()
        loop = nil
    }

    /// One look at every account. An account that fails this once keeps what it showed before.
    func refresh() async {
        let accounts = readable
        var answers: [String: Result<[DebridTransfer], Error>] = [:]
        await withTaskGroup(of: (String, Result<[DebridTransfer], Error>).self) { group in
            for account in accounts {
                guard let api = fetcher(account) else { continue }
                let id = account.fingerprint
                group.addTask {
                    do {
                        let list = try await api.transfers().map { transfer -> DebridTransfer in
                            var transfer = transfer
                            transfer.account = id
                            return transfer
                        }
                        return (id, .success(list))
                    } catch { return (id, .failure(error)) }
                }
            }
            for await (id, result) in group { answers[id] = result }
        }
        guard !Task.isCancelled else { return }
        var found: [DebridTransfer] = []
        var problems: [DebridService: String] = [:]
        var seenTorrents = Set<String>()
        for account in accounts {
            switch answers[account.fingerprint] {
            case let .success(list)?:
                // Two keys for one account list the same torrents: each once.
                found += list.filter { seenTorrents.insert($0.id).inserted }
            case let .failure(error)?:
                problems[account.service] = error.localizedDescription
                found += transfers.filter { $0.account == account.fingerprint && seenTorrents.insert($0.id).inserted }
            case nil: break
            }
        }
        // What the services say is done or failed is no longer downloading, whoever was watching it.
        for transfer in found where !transfer.isActive && !transfer.hash.isEmpty {
            DownloadingMemory.clear(transfer.hash, service: transfer.service)
            // Finished on the account, whoever was watching: it shows as ready from now on.
            if transfer.isReady { ReadyMemory.note(transfer.hash, service: transfer.service) }
        }
        transfers = found
        self.problems = problems
        loaded = true
    }

    /// Removes a torrent from its account.
    func remove(_ transfer: DebridTransfer) async throws {
        guard let account = readable.first(where: { $0.fingerprint == transfer.account }) ?? readable.first(where: { $0.service == transfer.service }),
              let api = fetcher(account) else { return }
        try await api.delete(transfer.torrentID)
        AddedTorrents.remove(AddedTorrents.mark(transfer.torrentID, service: transfer.service))
        transfers.removeAll { $0.id == transfer.id }
    }
}

/// The episode and release behind each torrent Reel fetched, by the torrent's hash, so Downloads
/// can say what a torrent is for and play it. The newest 100 are kept.
enum FetchOrigins {
    struct Origin: Codable, Equatable {
        var target: PlaybackTarget
        var source: StreamSource
        var at: Date
    }

    private static let key = "debrid.fetchOrigins"
    static let limit = 100
    nonisolated(unsafe) static var defaults = UserDefaults.standard

    static var all: [String: Origin] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Origin].self, from: $0) } ?? [:]
    }
    static var hashes: Set<String> { Set(all.keys) }

    static func note(_ hash: String, target: PlaybackTarget, source: StreamSource, at: Date = Date()) {
        var origins = all
        origins[hash.lowercased()] = Origin(target: target, source: source, at: at)
        if origins.count > limit {
            let kept = origins.sorted { $0.value.at > $1.value.at }.prefix(limit)
            origins = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        defaults.set(try? JSONEncoder().encode(origins), forKey: key)
    }

    static func origin(for hash: String) -> Origin? { all[hash.lowercased()] }
}
