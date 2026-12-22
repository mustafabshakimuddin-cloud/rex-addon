import Foundation
import Testing
@testable import Reel

/// Season packs: the right episode's file whichever way a release is opened, and two episodes of
/// one pack kept apart. Downloads: what the services report, and a fetch that gives way.
@Suite(.serialized)
struct DownloadsAndPacksTests {
    init() {
        AddedTorrents.defaults = UserDefaults(suiteName: "packs-\(UUID().uuidString)")!
        FetchOrigins.defaults = UserDefaults(suiteName: "origins-\(UUID().uuidString)")!
        DownloadingMemory.defaults = UserDefaults(suiteName: "downloading-\(UUID().uuidString)")!
        ReadyMemory.defaults = UserDefaults(suiteName: "ready-\(UUID().uuidString)")!
    }

    private func source(release: String = "[Group] Show S01-S02 [Batch]", file: String? = nil, index: Int? = nil,
                        tags: [String] = []) -> StreamSource {
        StreamSource(id: "s", addon: "SeaDex", addonHost: nil, quality: "1080p", tags: tags, release: release, file: file,
                     size: "40 GB", sizeBytes: 0, seeders: 3, provider: nil, languages: nil, debridTag: nil, cached: false,
                     url: nil, infoHash: "ABC", fileIndex: index, bingeGroup: nil)
    }

    private func episode(_ season: Int, _ number: Int) -> Episode {
        Episode(id: "tt1:\(season):\(number)", season: season, number: number, title: "Episode")
    }

    // MARK: Packs

    /// Real-Debrid keeps every video of a pack, so the next episode plays from the same copy; a
    /// single release keeps only its file.
    @Test func aPackKeepsEveryEpisodeOnRealDebrid() {
        let files = [DebridFile(id: 1, path: "/Show/Show - 01.mkv", bytes: 500, selected: false),
                     DebridFile(id: 2, path: "/Show/Show - 02.mkv", bytes: 500, selected: false),
                     DebridFile(id: 3, path: "/Show/Show - 02.ass", bytes: 1, selected: false)]
        let pack = source(release: "[Group] Show (01-02) [Batch]").forEpisode(episode(1, 2))
        #expect(DebridFetch.filesToKeep(files, source: pack, episode: nil) == [1, 2])
        let single = source(release: "[Group] Show - 02", file: "Show - 02.mkv")
        #expect(DebridFetch.filesToKeep(files, source: single, episode: nil) == [2])
    }

    @Test func aPackOfSeveralSeasonsGivesTheRightSeasonsFile() {
        let files = [DebridFile(id: 1, path: "/Show/Season 1/Show S01E05.mkv", bytes: 900, selected: false),
                     DebridFile(id: 2, path: "/Show/Season 2/Show S02E05.mkv", bytes: 500, selected: false),
                     DebridFile(id: 3, path: "/Show/Season 2/Show S02E06.mkv", bytes: 510, selected: false)]
        let wanted = source().forEpisode(episode(2, 5))
        #expect(DebridFetch.pickFile(files, source: wanted, episode: nil)?.id == 2)
        // The number asked for wins; the season still narrows it.
        #expect(DebridFetch.pickFile(files, source: wanted, episode: 6)?.id == 3)
        // Season from the folder when the file name has none.
        let foldered = [DebridFile(id: 1, path: "/Show/Season 1/Show - 05.mkv", bytes: 900, selected: false),
                        DebridFile(id: 2, path: "/Show/Season 2/Show - 05.mkv", bytes: 500, selected: false)]
        #expect(DebridFetch.season(of: "/Show/Season 2/Show - 05.mkv") == 2)
        #expect(DebridFetch.pickFile(foldered, source: wanted, episode: nil)?.id == 2)
    }

    @Test func aSeasonThatMatchesNoFileStillFindsTheEpisode() {
        // Anime lists often number every episode in season 1 while the pack says S02.
        let files = [DebridFile(id: 1, path: "/Show S02E01.mkv", bytes: 500, selected: false),
                     DebridFile(id: 2, path: "/Show S02E05.mkv", bytes: 400, selected: false)]
        #expect(DebridFetch.pickFile(files, source: source().forEpisode(episode(1, 5)), episode: nil)?.id == 2)
    }

    @Test func withoutTheEpisodeAPackStillFallsBackToTheLargestFile() {
        let files = [DebridFile(id: 1, path: "/Show - 01.mkv", bytes: 400, selected: false),
                     DebridFile(id: 2, path: "/Show - 02.mkv", bytes: 600, selected: false)]
        #expect(DebridFetch.pickFile(files, source: source(), episode: nil)?.id == 2)
        #expect(DebridFetch.pickFile(files, source: source().forEpisode(episode(1, 1)), episode: nil)?.id == 1)
    }

    @Test func twoEpisodesOfOnePackAreTwoFiles() {
        let five = source().forEpisode(episode(1, 5))
        let six = source().forEpisode(episode(1, 6))
        #expect(five.fileKey != six.fileKey)
        // A release that names its file (Torrentio's index) keeps the key it always had.
        let indexed = source(index: 3)
        #expect(indexed.forEpisode(episode(1, 5)).fileKey == indexed.fileKey)
        #expect(source().forEpisode(nil) == source())
    }

    @MainActor @Test func theQueueTakesTwoEpisodesOfOnePack() {
        let queue = DebridQueue(fetcher: { _ in nil }, defaults: UserDefaults(suiteName: "queue-\(UUID().uuidString)")!)
        let item = MediaItem(id: "tt1", kind: .series, name: "Show")
        queue.add(PlaybackTarget(item: item, episode: episode(1, 5)), source: source().forEpisode(episode(1, 5)))
        queue.add(PlaybackTarget(item: item, episode: episode(1, 6)), source: source().forEpisode(episode(1, 6)))
        queue.add(PlaybackTarget(item: item, episode: episode(1, 6)), source: source().forEpisode(episode(1, 6)))
        #expect(queue.items.count == 2)
    }

    @Test func packsAreMarked() {
        #expect(source().isPack)
        #expect(source(release: "Show.S03.1080p.WEB-DL.x265-GRP").isPack)
        #expect(source(release: "Show Complete Series 1080p").isPack)
        #expect(source(release: "Anything", tags: ["Batch"]).isPack)
        #expect(!source(release: "Show.S03E04.1080p.WEB-DL.x265-GRP").isPack)
        #expect(!source(release: "Movie.2024.2160p.WEB-DL.DV-FLUX").isPack)
        #expect(source().sizeIsWholePack)
        #expect(!source(file: "Show S01E05.mkv").sizeIsWholePack)
    }

    @Test func allDebridKeepsTheAddonsFileNumbers() {
        // The second file has no link: the third keeps number 3, as the addon counts it.
        let json: [String: Any] = ["data": ["magnets": [["files": [
            ["n": "Show - 01.mkv", "s": 100, "l": "https://alldebrid.com/f/1"],
            ["n": "Show - 02.mkv", "s": 100],
            ["n": "Extras", "e": [["n": "Show - 03.mkv", "s": 100, "l": "https://alldebrid.com/f/3"]]]
        ]]]]]
        let files = AllDebridFetcher.files(json)
        #expect(files.map(\.id) == [1, 3])
        #expect(DebridFetch.pickFile(files, source: source(index: 2), episode: nil)?.handle == "https://alldebrid.com/f/3")
    }

    // MARK: Downloads

    @Test func servicesReportInOneShape() {
        let downloading = DebridTransfer(service: .torbox, torrentID: "1", hash: "AAA", name: "A",
                                         step: .downloading(percent: 42, speed: 3_000_000, seeders: 12))
        #expect(downloading.state == .downloading && downloading.percent == 42 && downloading.seeders == 12 && downloading.hash == "aaa")
        #expect(DebridTransfer(service: .alldebrid, torrentID: "2", hash: "b", name: "B", step: .waiting("downloaded", progress: 100)).isReady)
        #expect(DebridTransfer(service: .premiumize, torrentID: "3", hash: "c", name: "C", step: .waiting("queued", progress: 0)).state == .queued("queued"))
        #expect(DebridTransfer(service: .realdebrid, torrentID: "4", hash: "d", name: "D", step: .failed("dead")).state == .failed("dead"))
        let listed = DebridTorrent(id: "X", hash: "e", status: "downloading", progress: 30, speed: 10, seeders: 4)
        #expect(RealDebridFetcher.step(listed) == .downloading(percent: 30, speed: 10, seeders: 4))
        #expect(RealDebridFetcher.step(DebridTorrent(id: "X", hash: "e", status: "downloaded")) == .waiting("downloaded", progress: 100))
        #expect(RealDebridFetcher.step(DebridTorrent(id: "X", hash: "e", status: "magnet_error")) == .failed(DebridFetch.failureText("magnet_error")))
        #expect(PremiumizeFetcher.hash(in: "magnet:?xt=urn:btih:ABCDEF0123456789ABCDEF0123456789ABCDEF01&dn=x") == "abcdef0123456789abcdef0123456789abcdef01")
    }

    @Test func aRealDebridListingReadsAsLiveProgress() throws {
        // As Real-Debrid's /torrents lists a torrent mid-download.
        let json = try #require(try JSONSerialization.jsonObject(with: Data("""
            {"id":"ABC123","filename":"Show.S01.1080p","hash":"DEF","bytes":4096,"progress":42.5,"status":"downloading",
             "speed":3100000,"seeders":12,"added":"2026-12-22T08:00:00.000Z","links":[]}
            """.utf8)) as? [String: Any])
        let torrent = try #require(RealDebridTorrents.torrent(json))
        let transfer = DebridTransfer(service: .realdebrid, torrentID: torrent.id, hash: torrent.hash, name: torrent.name,
                                      bytes: torrent.bytes, added: torrent.added, step: RealDebridFetcher.step(torrent))
        #expect(transfer.torrentID == "ABC123" && transfer.name == "Show.S01.1080p" && transfer.bytes == 4096)
        #expect(transfer.state == .downloading && transfer.percent == 42.5 && transfer.speed == 3_100_000 && transfer.seeders == 12)
        #expect(transfer.added != nil)
    }

    @Test func downloadsListsWhatsMovingThenWhatFinishedToday() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func transfer(_ id: String, _ step: FetchStep, hoursAgo: Double?) -> DebridTransfer {
            DebridTransfer(service: .realdebrid, torrentID: id, hash: id, name: id,
                           added: hoursAgo.map { now.addingTimeInterval(-$0 * 3600) }, step: step)
        }
        let all = [transfer("oldReady", .waiting("downloaded", progress: 100), hoursAgo: 50),
                   transfer("newReady", .waiting("downloaded", progress: 100), hoursAgo: 2),
                   transfer("queued", .waiting("queued", progress: 0), hoursAgo: 1),
                   transfer("failed", .failed("dead"), hoursAgo: 90),
                   transfer("moving", .downloading(percent: 10, speed: nil, seeders: nil), hoursAgo: 3),
                   transfer("undatedReady", .waiting("downloaded", progress: 100), hoursAgo: nil),
                   transfer("oursUndated", .waiting("downloaded", progress: 100), hoursAgo: nil)]
        let shown = DebridTransfer.visible(all, now: now, known: ["oursundated"])
        #expect(shown.map(\.torrentID) == ["moving", "queued", "failed", "newReady", "oursUndated"])
    }

    @MainActor @Test func theStoreReadsEveryServiceAndKeepsAFailedOnesLastAnswer() async {
        final class Fake: TorrentFetcher, @unchecked Sendable {
            let service: DebridService
            var fail = false
            init(_ service: DebridService) { self.service = service }
            func existing(_ hash: String, source: StreamSource, episode: Int?) async -> String? { nil }
            func add(_ hash: String) async throws -> String { "" }
            func poll(_ id: String, source: StreamSource, episode: Int?) async throws -> FetchStep { .failed("") }
            func delete(_ id: String) async throws {}
            func transfers() async throws -> [DebridTransfer] {
                if fail { throw DebridError(message: "down") }
                return [DebridTransfer(service: service, torrentID: service.rawValue, hash: service.rawValue, name: service.name,
                                       step: .downloading(percent: 5, speed: nil, seeders: nil))]
            }
        }
        let rd = Fake(.realdebrid), torbox = Fake(.torbox)
        let store = DebridTransfers(fetcher: { $0.service == .realdebrid ? rd : torbox }, sleep: { _ in })
        store.accounts = { [DebridLink(service: .realdebrid, key: "a"), DebridLink(service: .torbox, key: "b"), DebridLink(service: .realdebrid, key: "c")] }
        // Every key is read, two of one service included; the same torrent listed by both shows once.
        #expect(store.readable.count == 3)
        await store.refresh()
        #expect(store.transfers.count == 2)
        #expect(store.transfers.allSatisfy { $0.account != nil })
        torbox.fail = true
        await store.refresh()
        #expect(store.transfers.count == 2)
        #expect(store.problems[.torbox] != nil)
    }

    /// What an addon's own link downloads to: Torrentio's options and Comet's settings.
    @Test func accountsWrittenIntoAddonLinksAreRead() {
        let comet = Data(#"{"debridService":"torbox","debridApiKey":"TB1","debridServices":[{"service":"alldebrid","apiKey":"AD1"}]}"#.utf8)
            .base64EncodedString()
        let addons = [
            StreamAddon(id: "com.stremio.torrentio.addon", name: "Torrentio", base: "https://torrentio.strem.fun/qualityfilter=cam|realdebrid=RD1", types: []),
            StreamAddon(id: "comet", name: "Comet", base: "https://comet.example/\(comet)", types: []),
            StreamAddon(id: "off", name: "Off", base: "https://torrentio.strem.fun/premiumize=PM1", types: [], enabled: false),
            StreamAddon(id: "plain", name: "Plain", base: "https://torrentio.strem.fun", types: []),
        ]
        let found = Addons.linkedAccounts(addons)
        #expect(found == [DebridLink(service: .realdebrid, key: "RD1"), DebridLink(service: .torbox, key: "TB1"),
                          DebridLink(service: .alldebrid, key: "AD1")])
    }

    /// A ready release Reel didn't fetch opens its files: found by its id, or by name where the
    /// service lists folders.
    @Test func aTransferFindsItsEntryInTheAccount() {
        let entries = [DebridCloud.Entry(id: "A1", name: "Show S01", bytes: 0, added: nil, files: []),
                       DebridCloud.Entry(id: "folder/Film", name: "Film 2024", bytes: 0, added: nil, files: [])]
        let byID = DebridTransfer(service: .realdebrid, torrentID: "A1", hash: "h", name: "Other", step: .ready(URL(string: "https://x")!))
        let byName = DebridTransfer(service: .premiumize, torrentID: "T9", hash: "h", name: "Film 2024", step: .ready(URL(string: "https://x")!))
        let gone = DebridTransfer(service: .torbox, torrentID: "Z", hash: "h", name: "Gone", step: .ready(URL(string: "https://x")!))
        #expect(DebridCloud.entry(for: byID, in: entries)?.id == "A1")
        #expect(DebridCloud.entry(for: byName, in: entries)?.id == "folder/Film")
        #expect(DebridCloud.entry(for: gone, in: entries) == nil)
    }

    @Test func originsRememberWhatEachTorrentWasFor() {
        let target = PlaybackTarget(item: MediaItem(id: "tt1", kind: .series, name: "Show"), episode: episode(1, 5))
        FetchOrigins.note("ABC", target: target, source: source())
        #expect(FetchOrigins.origin(for: "abc")?.target == target)
        for index in 0..<(FetchOrigins.limit + 5) {
            FetchOrigins.note("h\(index)", target: target, source: source(), at: Date(timeIntervalSince1970: Double(1_800_000_000 + index)))
        }
        #expect(FetchOrigins.all.count == FetchOrigins.limit)
        #expect(FetchOrigins.origin(for: "h0") == nil)
    }

    // MARK: A fetch that gives way

    @Test func cancelledWhileAddingTheTorrentIsStillRemoved() async {
        final class SlowAdd: TorrentFetcher, @unchecked Sendable {
            var service: DebridService { .torbox }
            var deleted: [String] = []
            func existing(_ hash: String, source: StreamSource, episode: Int?) async -> String? { nil }
            func add(_ hash: String) async throws -> String {
                try? await Task.sleep(nanoseconds: 200_000_000)
                return "T1"
            }
            func poll(_ id: String, source: StreamSource, episode: Int?) async throws -> FetchStep { .downloading(percent: 1, speed: nil, seeders: nil) }
            func delete(_ id: String) async throws { deleted.append(id) }
        }
        let fetcher = SlowAdd()
        let fetch = DebridFetch(fetcher: fetcher, source: source(), sleep: { _ in try await Task.sleep(nanoseconds: 10_000_000) })
        let run = Task { try await fetch.run() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        await fetch.forget()  // Cancel, before the service has answered with the torrent's id
        run.cancel()
        _ = try? await run.value
        #expect(fetcher.deleted == ["T1"])
        #expect(!AddedTorrents.contains(AddedTorrents.mark("T1", service: .torbox)))
    }

    @Test func aFetchNobodyWatchesGetsLongerBeforeItStalls() {
        final class Never: TorrentFetcher, @unchecked Sendable {
            var service: DebridService { .realdebrid }
            func existing(_ hash: String, source: StreamSource, episode: Int?) async -> String? { nil }
            func add(_ hash: String) async throws -> String { "" }
            func poll(_ id: String, source: StreamSource, episode: Int?) async throws -> FetchStep { .failed("") }
            func delete(_ id: String) async throws {}
        }
        let fetch = DebridFetch(fetcher: Never(), source: source())
        #expect(fetch.stallAfter == 180)
        fetch.allowLonger(PlaybackCenter.unwatchedStall)
        #expect(fetch.stallAfter == 30 * 60)
        fetch.allowLonger(60)
        #expect(fetch.stallAfter == 30 * 60)
    }

    // MARK: Still downloading

    @Test func aReleaseStillDownloadingIsntShownAsInstant() {
        // Torrentio lists a torrent as "RD+" as soon as it's in the account.
        var addon = source(release: "Show.S01E05.1080p")
        addon.debridTag = "RD+"
        addon.cached = true
        addon.url = URL(string: "https://torrentio.example/resolve/realdebrid/KEY/abc/null/0/file.mkv")
        var bare = source()
        bare.cached = true
        bare.readyOn = [.realdebrid, .torbox]
        let downloading: [String: Set<DebridService>] = ["abc": [.realdebrid]]
        let marked = DownloadingMemory.mark([addon, bare], downloading: downloading)
        #expect(!marked[0].isCached && marked[0].downloadingOn == [.realdebrid])
        // Still ready on TorBox: it stays instant there.
        #expect(marked[1].isCached && marked[1].cachedOn == [.torbox])
        // Another service's "ready" isn't touched.
        var torbox = addon
        torbox.debridTag = "TB+"
        #expect(DownloadingMemory.mark([torbox], downloading: downloading)[0].isCached)
        #expect(DownloadingMemory.mark([addon], downloading: [:])[0].isCached)
    }

    @Test func theDownloadMemoryFollowsTheFetch() async throws {
        final class Script: TorrentFetcher, @unchecked Sendable {
            var service: DebridService { .realdebrid }
            var steps: [FetchStep]
            var seenWhileDownloading: Set<String>?
            init(_ steps: [FetchStep]) { self.steps = steps }
            func existing(_ hash: String, source: StreamSource, episode: Int?) async -> String? { nil }
            func add(_ hash: String) async throws -> String { "T" }
            func poll(_ id: String, source: StreamSource, episode: Int?) async throws -> FetchStep {
                if seenWhileDownloading == nil { seenWhileDownloading = Set(DownloadingMemory.snapshot().keys) }
                return steps.count > 1 ? steps.removeFirst() : steps[0]
            }
            func delete(_ id: String) async throws {}
        }
        let ready = Script([.downloading(percent: 10, speed: nil, seeders: nil), .ready(URL(string: "https://x.example/f.mkv")!)])
        _ = try await DebridFetch(fetcher: ready, source: source(), sleep: { _ in }).run()
        #expect(ready.seenWhileDownloading == ["abc"])
        #expect(DownloadingMemory.snapshot().isEmpty)
        let failing = Script([.failed(DebridFetch.failureText("error"))])
        _ = try? await DebridFetch(fetcher: failing, source: source(), sleep: { _ in }).run()
        #expect(DownloadingMemory.snapshot().isEmpty)
        // A day on, a download nobody cleared is forgotten.
        DownloadingMemory.note("old", service: .realdebrid, at: Date(timeIntervalSinceNow: -2 * 86_400))
        #expect(DownloadingMemory.snapshot()["old"] == nil)
    }

    @Test func realDebridsFailuresSayWhatHappened() {
        #expect(DebridFetch.failureText("error").contains("status: error"))
        #expect(DebridFetch.failureText("dead").contains("nobody is sharing"))
        #expect(DebridFetch.failureText("something_new").contains("status: something_new"))
    }

    /// A debrid service is always asked afresh: a saved answer would show an old torrent list.
    @Test func debridRequestsSkipTheCache() throws {
        #expect(try Fetchers.request("https://api.torbox.app/v1/api/torrents/mylist").cachePolicy == .reloadIgnoringLocalCacheData)
    }
}
