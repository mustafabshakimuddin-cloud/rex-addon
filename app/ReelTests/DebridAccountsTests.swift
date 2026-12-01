import Foundation
import Testing
@testable import Reel

/// Several debrid accounts: what each has cached, which one a release goes to, and reading the
/// services' torrent answers.
struct DebridAccountsTests {
    private let hash = "0123456789abcdef0123456789abcdef01234567"

    private func source(_ hash: String, url: String? = nil, cached: Bool = false) -> StreamSource {
        StreamSource(id: hash, addon: "Addon", addonHost: nil, quality: "1080p", tags: [], release: "Show", file: nil, size: nil,
                     sizeBytes: 0, seeders: 5, provider: nil, languages: nil, debridTag: nil, cached: cached,
                     url: url.flatMap(URL.init(string:)), infoHash: hash, fileIndex: nil, bingeGroup: nil)
    }

    @Test func marksWhatAccountsHave() async {
        let accounts = [DebridLink(service: .realdebrid, key: "R"), DebridLink(service: .torbox, key: "T")]
        let have = hash
        let marked = await SourceFinder.mark([source(hash), source(String(repeating: "e", count: 40)),
                                              source(String(repeating: "d", count: 40), url: "https://x/resolve/1", cached: true)],
                                             accounts: accounts) { _, account in
            account.service == .torbox ? [have] : []
        }
        #expect(marked[0].cachedOn == [.torbox])
        #expect(marked[0].isCached)
        // Real-Debrid can't be asked, so the other torrent is left for Play to find out.
        #expect(marked[1].unchecked)
        #expect(!marked[1].isCached)
        #expect(!marked[2].unchecked)
        // With only TorBox, what it hasn't got is simply not cached.
        let torboxOnly = await SourceFinder.mark([source(String(repeating: "e", count: 40))], accounts: [accounts[1]]) { _, _ in [] }
        #expect(!torboxOnly[0].unchecked)
    }

    @Test func torrentioAtItsPlainAddressTakesYourKeys() {
        let plain = StreamAddon(id: "com.stremio.torrentio.addon", name: "Torrentio", base: "https://torrentio.example", types: [], useDebrid: true)
        #expect(plain.takesDebridKey)
        #expect(plain.sendsDebridKey)
        var configured = plain
        configured.base = "https://torrentio.example/realdebrid=KEY%7Csort=size"
        #expect(!configured.takesDebridKey)
        #expect(!StreamAddon(id: "comet", name: "Comet", base: "https://comet.example", types: [], useDebrid: true).takesDebridKey)
        #expect(Addons.keySegment(DebridLink(service: .realdebrid, key: " AB+C| "), cachedOnly: true) == "debridoptions=nodownloadlinks%7Crealdebrid=AB%2BC")
        #expect(Addons.keySegment(DebridLink(service: .torbox, key: "T"), cachedOnly: false) == "torbox=T")
    }

    @Test func cometGetsEachAccountsKey() throws {
        let config = #"{"maxSize":0,"debridService":"torrent","debridApiKey":"","debridServices":[],"resolutions":{"r2160p":false}}"#
        let segment = Data(config.utf8).base64EncodedString()
        let comet = StreamAddon(id: "comet.elfhosted.com", name: "Comet", base: "https://comet.example/\(segment)", types: [], useDebrid: true)
        #expect(comet.keyStyle == .comet)
        // A Comet address without settings in it has nothing to swap the key into.
        #expect(StreamAddon(id: "comet.elfhosted.com", name: "Comet", base: "https://comet.example", types: []).keyStyle == nil)
        let keyed = Addons.keyedBase(comet, account: DebridLink(service: .realdebrid, key: " RDKEY "), cachedOnly: true)
        let out = try #require(Addons.cometConfig(Addons.lastSegment(keyed)))
        #expect(out["debridService"] as? String == "realdebrid")
        #expect(out["debridApiKey"] as? String == "RDKEY")
        #expect(((out["debridServices"] as? [[String: Any]])?.first?["service"] as? String) == "realdebrid")
        // What was set on Comet's own page stays.
        #expect(((out["resolutions"] as? [String: Any])?["r2160p"] as? Bool) == false)
        #expect(!Addons.lastSegment(keyed).contains("/"))
    }

    @Test func rememberedReadyTorrentsShowAsReady() async {
        #expect(DebridService(tag: "RD+") == .realdebrid)
        #expect(DebridService(tag: "TB⚡") == .torbox)
        #expect(DebridService(tag: "Comet") == nil)
        let mine = String(repeating: "c", count: 40)
        ReadyMemory.note(mine.uppercased(), service: .realdebrid)
        #expect(ReadyMemory.snapshot()[mine] == [.realdebrid])
        ReadyMemory.forget(mine, service: .realdebrid)
        #expect(ReadyMemory.snapshot()[mine] == nil)
        let marked = await SourceFinder.mark([source(hash), source(String(repeating: "e", count: 40))],
                                             accounts: [DebridLink(service: .realdebrid, key: "R")],
                                             remembered: [hash: [.realdebrid]]) { _, _ in [] }
        #expect(marked[0].cachedOn == [.realdebrid])
        #expect(marked[0].isCached)
        #expect(marked[1].unchecked)
    }

    @Test func readsTorBox() {
        let step = TorBoxFetcher.step(["download_state": "downloading", "progress": 0.4, "download_speed": 900_000, "seeds": 4])
        #expect(step == .downloading(percent: 40, speed: 900_000, seeders: 4))
        #expect(TorBoxFetcher.step(["download_state": "completed", "download_finished": true, "download_present": true]) == .waiting("downloaded", progress: 100))
        let files = TorBoxFetcher.files(["files": [["id": 0, "name": "Pack/Show - 01.mkv", "size": 400], ["id": 1, "name": "Pack/Show - 02.mkv", "size": 410]]])
        // TorBox counts from 0; the fetch from 1, with TorBox's own id kept for the link.
        #expect(files.map(\.id) == [1, 2])
        #expect(files[1].handle == "1")
        #expect(DebridCache.torboxHashes([["hash": hash.uppercased()]]) == [hash])
        #expect(DebridCache.torboxHashes([hash: ["name": "Show"]]) == [hash])
    }

    @Test func readsAllDebrid() {
        #expect(AllDebridFetcher.step(["statusCode": 1, "size": 1000, "downloaded": 500, "downloadSpeed": 2000, "seeders": 3])
                == .downloading(percent: 50, speed: 2000, seeders: 3))
        #expect(AllDebridFetcher.step(["statusCode": 4]) == .waiting("downloaded", progress: 100))
        if case .failed = AllDebridFetcher.step(["statusCode": 7, "status": "Not downloaded in 20 min"]) {} else { Issue.record("not a failure") }
        let files = AllDebridFetcher.files(["data": ["magnets": [["id": "5", "files": [["n": "Pack", "e": [
            ["n": "Show - 01.mkv", "s": 400, "l": "https://alldebrid.example/f/1"],
            ["n": "Show - 02.mkv", "s": 410, "l": "https://alldebrid.example/f/2"]]]]]]]])
        #expect(files.map(\.path) == ["/Pack/Show - 01.mkv", "/Pack/Show - 02.mkv"])
        #expect(files[1].handle == "https://alldebrid.example/f/2")
        // One magnet asked for by id comes as an object.
        #expect(AllDebridFetcher.magnets(["data": ["magnets": ["id": 5]]]).count == 1)
    }

    @Test func readsPremiumize() {
        #expect(PremiumizeFetcher.step(["status": "running", "progress": 0.5]) == .downloading(percent: 50, speed: nil, seeders: nil))
        #expect(PremiumizeFetcher.step(["status": "finished", "progress": 1]) == .waiting("downloaded", progress: 100))
        let files = PremiumizeFetcher.files(["content": [["path": "Pack/Show - 02.mkv", "size": 410, "link": "https://pm.example/2"]]])
        #expect(files.first?.handle == "https://pm.example/2")
    }

    @Test func accountProblemsAreToldApartFromReleaseProblems() {
        #expect(DebridError(message: "refused", code: 401).isAccountProblem)
        #expect(DebridError(message: "Too many active downloads", code: 21).isAccountProblem)
        #expect(DebridError(message: "TorBox: You have reached your active limit").isAccountProblem)
        #expect(!DebridError(message: DebridFetch.failureText("dead")).isAccountProblem)
    }

    @Test func aReleaseThatIsntReadyAtOnceWasntCached() async throws {
        final class Slow: TorrentFetcher, @unchecked Sendable {
            var deleted: [String] = []
            var service: DebridService { .torbox }
            func existing(_ hash: String, source: StreamSource, episode: Int?) async -> String? { nil }
            func add(_ hash: String) async throws -> String { "T1" }
            func poll(_ id: String, source: StreamSource, episode: Int?) async throws -> FetchStep { .downloading(percent: 1, speed: nil, seeders: nil) }
            func delete(_ id: String) async throws { deleted.append(id) }
        }
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 0) }
        let slow = Slow()
        let clock = Clock()
        let fetch = DebridFetch(fetcher: slow, source: source(hash), instantOnly: true, clock: { clock.now }, sleep: { clock.now += $0 })
        do {
            _ = try await fetch.run()
            Issue.record("expected not cached")
        } catch let error as DebridError {
            #expect(error.code == DebridFetch.notCached)
        }
        // (Taking it back off the account is covered by the Kotlin tests: the store of torrents Reel
        // added is shared by every suite here, so checking it would race with them.)
        #expect(fetch.torrentID == "T1")
    }
}
