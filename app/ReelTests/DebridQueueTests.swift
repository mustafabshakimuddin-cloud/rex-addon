import Foundation
import Testing
@testable import Reel

/// Releases sent to Real-Debrid without playing: fetched in turn, kept across restarts.
@MainActor
@Suite(.serialized)
struct DebridQueueTests {
    /// An account where every release is ready at once, unless it is marked as failing.
    final class Account: DebridTorrents, @unchecked Sendable {
        private let lock = NSLock()
        private var failingHashes: Set<String> = []
        func fail(_ hash: String, _ on: Bool) { lock.withLock { if on { failingHashes.insert(hash) } else { failingHashes.remove(hash) } } }

        func torrents() async throws -> [DebridTorrent] { [] }
        func addMagnet(_ hash: String) async throws -> String { "T-\(hash)" }
        func info(_ id: String) async throws -> DebridTorrent {
            let hash = String(id.dropFirst(2))
            let failing = lock.withLock { failingHashes.contains(hash) }
            return DebridTorrent(id: id, hash: hash, status: failing ? "dead" : "downloaded", progress: 100,
                                 files: [DebridFile(id: 1, path: "/Show - 01.mkv", bytes: 400, selected: true)],
                                 links: ["https://real-debrid.com/d/\(hash)"])
        }
        func selectFiles(_ id: String, files: [Int]) async throws {}
        func delete(_ id: String) async throws {}
        func unrestrict(_ link: String) async throws -> URL { URL(string: "https://download.example/x.mkv")! }
    }

    let account = Account()
    let defaults = UserDefaults(suiteName: "queue-\(UUID().uuidString)")!

    init() { AddedTorrents.defaults = UserDefaults(suiteName: "debrid-\(UUID().uuidString)")! }

    private func queue() -> DebridQueue {
        let account = account
        return DebridQueue(fetcher: { _ in RealDebridFetcher(api: account) }, sleep: { _ in }, defaults: defaults)
    }

    private let show = MediaItem(id: "anilist:1", kind: .series, name: "Show")
    private func target(_ n: Int) -> PlaybackTarget {
        PlaybackTarget(item: show, episode: Episode(id: "anilist:1:\(n)", season: 1, number: n, title: "E\(n)"))
    }
    private func source(_ hash: String) -> StreamSource {
        StreamSource(id: hash, addon: "Torrentio", addonHost: nil, quality: "1080p", tags: [], release: "[G] Show - 01", file: nil,
                     size: nil, sizeBytes: 0, seeders: 5, provider: nil, languages: nil, debridTag: nil, cached: false,
                     url: nil, infoHash: hash, fileIndex: 0, bingeGroup: nil)
    }

    /// Waits for the queue's own tasks to settle.
    private func settle(_ queue: DebridQueue, until done: (DebridQueue) -> Bool) async {
        for _ in 0..<200 where !done(queue) { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @Test func fetchesAndSaysWhenReady() async {
        let queue = queue()
        var ready: [String] = []
        queue.onReady = { ready.append($0.source.infoHash ?? "") }
        queue.resume(accounts: [DebridLink(service: .realdebrid, key: "KEY")])
        queue.add(target(1), source: source("aaa"))
        await settle(queue) { $0.items.first?.status == .ready }
        #expect(queue.items.first?.status == .ready)
        #expect(ready == ["aaa"])
        queue.add(target(1), source: source("aaa"))
        #expect(queue.items.count == 1)
    }

    @Test func aFailureCanBeTriedAgain() async {
        let queue = queue()
        queue.resume(accounts: [DebridLink(service: .realdebrid, key: "KEY")])
        account.fail("bbb", true)
        queue.add(target(2), source: source("bbb"))
        await settle(queue) { $0.items.first?.status == .failed }
        #expect(queue.items.first?.error == DebridFetch.failureText("dead"))
        account.fail("bbb", false)
        queue.retry(queue.items[0].id)
        await settle(queue) { $0.items.first?.status == .ready }
        #expect(queue.items.first?.status == .ready)
    }

    @Test func keptAcrossARestart() async {
        let queue = queue()
        queue.add(target(1), source: source("ddd"))
        #expect(queue.items.first?.status == .waiting)
        let again = self.queue()
        #expect(again.items.map(\.source.infoHash) == ["ddd"])
        again.resume(accounts: [DebridLink(service: .realdebrid, key: "KEY")])
        await settle(again) { $0.items.first?.status == .ready }
        #expect(again.items.first?.status == .ready)
    }
}
