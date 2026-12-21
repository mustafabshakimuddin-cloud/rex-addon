import Foundation
import Testing
@testable import Reel

/// Source extensions, tested with a made-up extension that talks to a made-up host. Nothing here
/// reaches the network.
struct ExtensionTests {
    private static let listURL = URL(string: "https://lists.example.invalid/reel/manifest.json")!
    private static let hash = "0123456789abcdef0123456789abcdef01234567"

    private static let manifest = """
    [
      {
        "manifestVersion": 2, "id": "sample-finder", "name": "Sample Finder", "version": "1.2.0",
        "description": "A test extension.", "type": "torrent", "accuracy": "high", "media": "sub",
        "languages": ["en", "ja"], "code": "sample.js", "icon": "https://lists.example.invalid/icon.png",
        "options": {
          "quality": { "type": "select", "description": "Quality", "values": ["1080", "720"], "default": "1080" },
          "strict": { "type": "boolean", "description": "Strict", "default": true },
          "limit": { "type": "number", "description": "Limit", "default": 1 }
        }
      },
      { "id": "usenet-thing", "name": "Not torrents", "version": "1", "type": "nzb", "code": "other.js" }
    ]
    """

    /// The made-up extension: asks the made-up host, answers with one result per item.
    private static let script = """
    class SampleFinder {
      async single(query, options) {
        const url = new URL('https://search.example.invalid/api');
        url.searchParams.set('anilist', String(query.anilistId));
        url.searchParams.set('episode', String(query.episode));
        url.searchParams.set('quality', options.quality);
        const response = await query.fetch(url.toString());
        const items = await response.json();
        return items.map(item => ({ title: item.name, link: item.magnet, hash: item.hash, size: item.bytes, seeders: item.seeds, accuracy: 'high', type: 'best' }));
      }
      async batch() { return []; }
      async movie() { return []; }
      async test() { return true; }
    }
    export default new SampleFinder();
    """

    private static func folder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ext-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func extensionItem(version: String = "1.2.0") throws -> SourceExtension {
        let found = try ExtensionManifest.parse(Data(manifest.utf8), from: listURL)
        var item = try #require(found.first)
        item.version = version
        return item
    }

    private static let query = ExtensionQuery(anilistID: 101, titles: ["Example Show"], episode: 3, methods: [.single])

    // MARK: Manifest

    @Test func readsOnlyTorrentExtensions() throws {
        let found = try ExtensionManifest.parse(Data(Self.manifest.utf8), from: Self.listURL)
        #expect(found.count == 1)
        let item = try #require(found.first)
        #expect(item.id == "sample-finder")
        #expect(item.code.absoluteString == "https://lists.example.invalid/reel/sample.js")
        #expect(item.accuracy == "high")
        #expect(item.media == "sub")
        #expect(item.options.map(\.key) == ["limit", "quality", "strict"])
        #expect(item.effectiveSettings["strict"] == .flag(true))
        #expect(item.effectiveSettings["limit"] == .number(1))
        #expect(item.effectiveSettings["quality"] == .text("1080"))
        #expect(item.languageFlags == "🇬🇧 🇯🇵")
    }

    @Test func refusesListsWithoutTorrentExtensions() {
        let other = #"[{"id": "x", "name": "X", "version": "1", "type": "nzb", "code": "x.js"}]"#
        let noTorrents = thrownError { _ = try ExtensionManifest.parse(Data(other.utf8), from: Self.listURL) }
        #expect(noTorrents as? ExtensionError == .noTorrentExtensions)
        let notAList = thrownError { _ = try ExtensionManifest.parse(Data("{}".utf8), from: Self.listURL) }
        #expect(notAList as? ExtensionError == .notAList)
        let badAddress = thrownError { _ = try ExtensionManifest.address("not a link") }
        #expect(badAddress as? ExtensionError == .invalidAddress)
    }

    @Test func importsAnExtensionFromAFile() async throws {
        let folder = Self.folder()
        let item = try ExtensionInstaller.importFile(Data(Self.script.utf8), named: "My Finder.js", folder: folder)
        #expect(item.id == "file.my-finder")
        #expect(item.name == "My Finder")
        #expect(item.isFromFile)
        #expect(try ExtensionStore.code(for: item.id, in: folder) == Self.script)
        // The same file name again replaces it, and a changed script is a new version.
        let changed = try ExtensionInstaller.importFile(Data((Self.script + "\n// v2").utf8), named: "My Finder.js", folder: folder)
        #expect(changed.id == item.id)
        #expect(changed.version != item.version)
        // There's no list to check: an update leaves it as it is, and doesn't count it as failed.
        let result = await ExtensionInstaller.update([changed], loader: { _ in throw URLError(.notConnectedToInternet) }, folder: folder)
        #expect(result.extensions == [changed])
        #expect(result.updated == 0 && result.failed == 0)
    }

    @Test func filesNamedInOtherScriptsDontReplaceEachOther() throws {
        let folder = Self.folder()
        let first = try ExtensionInstaller.importFile(Data(Self.script.utf8), named: "日本語.js", folder: folder)
        let second = try ExtensionInstaller.importFile(Data(Self.script.utf8), named: "中文.js", folder: folder)
        #expect(first.id != second.id)
        #expect(first.id.hasPrefix("file.extension-"))
        #expect(first.name == "日本語")
        // Plain names keep the ids they always had.
        #expect(try ExtensionInstaller.importFile(Data(Self.script.utf8), named: "My Finder.js", folder: folder).id == "file.my-finder")
    }

    @Test func refusesFilesThatArentExtensions() {
        let folder = Self.folder()
        let list = thrownError { _ = try ExtensionInstaller.importFile(Data(Self.manifest.utf8), named: "manifest.json", folder: folder) }
        #expect(list as? ExtensionError == .notAScript)
        let nothing = thrownError { _ = try ExtensionInstaller.importFile(Data("const a = 1;".utf8), named: "a.js", folder: folder) }
        #expect(nothing as? ExtensionError == .notAScript)
        let binary = thrownError { _ = try ExtensionInstaller.importFile(Data([0xFF, 0xFE, 0x00, 0xC3]), named: "b.js", folder: folder) }
        #expect(binary as? ExtensionError == .notAScript)
    }

    @Test func comparesVersions() {
        #expect(ExtensionManifest.isNewer("1.10.0", than: "1.9.3"))
        #expect(!ExtensionManifest.isNewer("1.2", than: "1.2.0"))
        #expect(!ExtensionManifest.isNewer("1.0.0", than: "1.0.1"))
    }

    // MARK: Script

    @Test func turnsModuleExportsIntoAGlobal() throws {
        let plain = try ExtensionRunner.prepare("export default new A();")
        #expect(plain.contains("globalThis.__reelExtension = new A();"))
        let listed = try ExtensionRunner.prepare("var a = 1; class B {}; export { B as default, a };")
        #expect(listed.contains("globalThis.__reelExtension = B;"))
        #expect(!listed.contains("export"))
        let constant = try ExtensionRunner.prepare("export const x = 1;")
        #expect(constant.hasPrefix("const x = 1;"))
        let refused = thrownError { _ = try ExtensionRunner.prepare("import x from './x.js';\nexport default x;") }
        #expect(refused is ExtensionError)
    }

    @Test func readsHashesFromResults() {
        #expect(ExtensionResults.infoHash(["hash": Self.hash.uppercased()]) == Self.hash)
        #expect(ExtensionResults.infoHash(["link": "magnet:?xt=urn:btih:\(Self.hash)&dn=x"]) == Self.hash)
        // The same hash in base32.
        #expect(ExtensionResults.infoHash(["link": "magnet:?xt=urn:btih:AERUKZ4JVPG66AJDIVTYTK6N54ASGRLH&dn=x"]) == Self.hash)
        #expect(ExtensionResults.infoHash(["link": "https://files.example.invalid/x.torrent"]) == nil)
    }

    // MARK: Running

    @Test func runsTheExtensionAndGivesTorrentsForDebrid() async throws {
        let folder = Self.folder()
        let item = try Self.extensionItem()
        try ExtensionStore.save(Data(Self.script.utf8), for: item.id, in: folder)
        let seen = RequestLog()
        let host = ExtensionHost(folder: folder, fetcher: { request in
            await seen.add(request)
            let body = """
            [{"name": "Example Show - 03 [1080p].mkv", "magnet": "magnet:?xt=urn:btih:\(Self.hash)", "bytes": 1400000000, "seeds": 12}]
            """
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (Data(body.utf8), response)
        }, records: false)
        let sources = try await host.search(item, query: Self.query, timeout: 10)
        let source = try #require(sources.first)
        #expect(sources.count == 1)
        #expect(source.infoHash == Self.hash)
        #expect(source.isBareTorrent)
        #expect(source.addon == "Sample Finder")
        #expect(source.quality == "1080p")
        #expect(source.seeders == 12)
        let firstRequest = await seen.requests.first
        let request = try #require(firstRequest)
        #expect(request.url?.host == "search.example.invalid")
        let asked = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(asked.contains(URLQueryItem(name: "anilist", value: "101")))
        #expect(asked.contains(URLQueryItem(name: "episode", value: "3")))
        #expect(asked.contains(URLQueryItem(name: "quality", value: "1080")))
    }

    @Test func stopsAnExtensionThatNeverAnswers() async throws {
        let folder = Self.folder()
        let item = try Self.extensionItem()
        try ExtensionStore.save(Data("export default { single() { return new Promise(() => {}); } };".utf8), for: item.id, in: folder)
        let host = ExtensionHost(folder: folder, fetcher: { _ in throw URLError(.notConnectedToInternet) }, records: false)
        let started = Date()
        let stopped = await thrownError { _ = try await host.search(item, query: Self.query, timeout: 1) }
        #expect(stopped as? ExtensionError == .timedOut)
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func keepsTheExtensionLockedDown() async throws {
        let folder = Self.folder()
        let item = try Self.extensionItem()
        // Reports what it can see as a result title.
        let probe = """
        export default {
          async single(query) {
            let local = 'refused';
            try { await fetch('http://127.0.0.1:8080/'); local = 'reached'; } catch (e) {}
            const seen = [typeof __reelFetch, typeof __reelSetTimer, typeof require, typeof process, local, Object.keys(query).sort().join(',')].join('|');
            return [{ title: seen, hash: '\(Self.hash)' }];
          }
        };
        """
        try ExtensionStore.save(Data(probe.utf8), for: item.id, in: folder)
        let host = ExtensionHost(folder: folder, fetcher: { request in
            Issue.record("the local address should never be asked: \(request)")
            throw URLError(.cancelled)
        }, records: false)
        let sources = try await host.search(item, query: Self.query, timeout: 10)
        let seen = try #require(sources.first?.release).components(separatedBy: "|")
        #expect(seen[0] == "undefined")
        #expect(seen[1] == "undefined")
        #expect(seen[2] == "undefined")
        #expect(seen[3] == "undefined")
        #expect(seen[4] == "refused")
        #expect(!seen[5].localizedCaseInsensitiveContains("key"))
        #expect(!seen[5].localizedCaseInsensitiveContains("debrid"))
    }

    @Test func refusesTheLocalNetwork() {
        #expect(!ExtensionNetwork.isAllowed(URL(string: "http://localhost/")!))
        #expect(!ExtensionNetwork.isAllowed(URL(string: "http://192.168.1.20/")!))
        #expect(!ExtensionNetwork.isAllowed(URL(string: "http://10.0.0.2/")!))
        #expect(!ExtensionNetwork.isAllowed(URL(string: "http://[::1]/")!))
        #expect(!ExtensionNetwork.isAllowed(URL(string: "file:///etc/hosts")!))
        #expect(ExtensionNetwork.isAllowed(URL(string: "https://search.example.invalid/api")!))
    }

    /// The resolver reads short, decimal, octal and hex IPv4 forms and long IPv6 forms: none of
    /// them reaches this device or the home network.
    @Test func otherSpellingsOfLocalAddressesStayBlocked() {
        for address in ["http://127.1/", "http://2130706433/", "http://0x7f000001/", "http://0177.0.0.1/", "http://0x7f.0.0.1/",
                        "http://192.168.258/", "http://10.1/", "http://[0:0:0:0:0:0:0:1]/", "http://[::ffff:7f00:1]/",
                        "http://[::ffff:192.168.1.1]/", "http://[fe80::1]/", "http://[fd12:3456::1]/", "http://[::]/",
                        "http://[64:ff9b::a00:1]/", "http://localhost./", "http://printer.local./"] {
            #expect(!ExtensionNetwork.isAllowed(URL(string: address)!), "\(address)")
        }
        for address in ["https://1.1.1.1/", "https://16843009/", "https://[2606:4700:4700::1111]/", "https://123.example.invalid/"] {
            #expect(ExtensionNetwork.isAllowed(URL(string: address)!), "\(address)")
        }
        #expect(ExtensionNetwork.ipv4("127.1") == 0x7F00_0001)
        #expect(ExtensionNetwork.ipv4("0x7f.0.0.1") == 0x7F00_0001)
        #expect(ExtensionNetwork.ipv4("1.2.3.256") == nil)
        #expect(ExtensionNetwork.ipv4("example") == nil)
    }

    // MARK: Installing

    @Test func installsAndUpdatesKeepingYourChoices() async throws {
        let folder = Self.folder()
        let served = ServedFiles([Self.listURL: Data(Self.manifest.utf8),
                                  URL(string: "https://lists.example.invalid/reel/sample.js")!: Data(Self.script.utf8)])
        let installed = try await ExtensionInstaller.install(from: Self.listURL.absoluteString, loader: { try await served.get($0) }, folder: folder)
        #expect(installed.map(\.id) == ["sample-finder"])
        let saved = try ExtensionStore.code(for: "sample-finder", in: folder)
        #expect(saved.contains("SampleFinder"))

        var mine = try #require(installed.first)
        mine.enabled = false
        mine.settings["quality"] = .text("720")
        await served.set(Self.listURL, Data(Self.manifest.replacingOccurrences(of: "\"1.2.0\"", with: "\"1.3.0\"").utf8))
        let result = await ExtensionInstaller.update([mine], loader: { try await served.get($0) }, folder: folder)
        #expect(result.updated == 1)
        #expect(result.extensions.first?.version == "1.3.0")
        #expect(result.extensions.first?.enabled == false)
        #expect(result.extensions.first?.settings["quality"] == .text("720"))

        let again = await ExtensionInstaller.update(result.extensions, loader: { try await served.get($0) }, folder: folder)
        #expect(again.updated == 0)
    }

    // MARK: Finding sources

    @Test func extensionsNeedADebridServiceThatFetches() async throws {
        let item = try Self.extensionItem()
        let calls = RequestLog()
        let search: SourceFinder.ExtensionSearch = { _, _ in
            await calls.count()
            return [StreamSource(id: "ext:x:\(Self.hash)", addon: "Sample Finder", quality: "1080p", tags: [], release: "Example Show - 03",
                                 sizeBytes: 1, seeders: 0, cached: false, infoHash: Self.hash)]
        }
        // No seeders counted (SeaDex can't count them) still lists the release.
        var query = SourceQuery(rules: SourceRules(cachedOnly: false), addons: [], accounts: [], includesUncached: true, extensions: [item])
        let withoutDebrid = await thrownError {
            _ = try await SourceFinder.find(kind: .series, videoID: "anilist:101:3", query: query, extensionQuery: Self.query,
                                            checkCache: { _, _ in [] }, searchExtension: search)
        }
        #expect(withoutDebrid is NoAddonsError)
        let callsWithoutDebrid = await calls.calls
        #expect(callsWithoutDebrid == 0)

        query.accounts = [DebridLink(service: .realdebrid, key: "test-key")]
        let found = try await SourceFinder.find(kind: .series, videoID: "anilist:101:3", query: query, extensionQuery: Self.query,
                                                checkCache: { _, _ in [] }, searchExtension: search)
        let callsWithDebrid = await calls.calls
        #expect(callsWithDebrid == 1)
        #expect(found.map(\.infoHash) == [Self.hash])
        let allBareTorrents = found.allSatisfy { $0.isBareTorrent }
        #expect(allBareTorrents)
    }

    @Test func listShowsEachExtensionAsItAnswers() async throws {
        let fast = try Self.extensionItem()
        var slow = fast
        slow.id = "slow-finder"
        slow.name = "Slow Finder"
        let otherHash = "89abcdef0123456789abcdef0123456789abcdef"
        let search: SourceFinder.ExtensionSearch = { item, _ in
            if item.id == "slow-finder" { try await Task.sleep(nanoseconds: 300_000_000) }
            let hash = item.id == "slow-finder" ? otherHash : Self.hash
            return [StreamSource(id: "ext:\(item.id):\(hash)", addon: item.name, quality: "1080p", tags: [], release: "Example Show - 03",
                                 sizeBytes: 1, seeders: 5, cached: false, infoHash: hash)]
        }
        let query = SourceQuery(rules: SourceRules(cachedOnly: false), addons: [], accounts: [DebridLink(service: .realdebrid, key: "test-key")],
                                includesUncached: true, extensions: [fast, slow])
        let updates = UpdateLog()
        let found = try await SourceFinder.find(kind: .series, videoID: "anilist:101:3", query: query, extensionQuery: Self.query,
                                                checkCache: { _, _ in [] }, searchExtension: search,
                                                onUpdate: { partial in await updates.add(partial.compactMap { $0.infoHash }) })
        let seen = await updates.lists
        #expect(seen == [[Self.hash]])
        let hashes = Set(found.compactMap { $0.infoHash })
        #expect(hashes == [Self.hash, otherHash])
    }

    /// SeaDex often takes longer than the 12 seconds Reel used to allow: its results still arrive.
    @Test func aSlowExtensionIsWaitedFor() async throws {
        let fast = try Self.extensionItem()
        var slow = fast
        slow.id = "slow-finder"
        slow.name = "Slow Finder"
        let otherHash = "89abcdef0123456789abcdef0123456789abcdef"
        let search: SourceFinder.ExtensionSearch = { item, _ in
            if item.id == "slow-finder" { try await Task.sleep(nanoseconds: 13_000_000_000) }
            let hash = item.id == "slow-finder" ? otherHash : Self.hash
            return [StreamSource(id: "ext:\(item.id):\(hash)", addon: item.name, quality: "1080p", tags: [], release: "Example Show - 03",
                                 sizeBytes: 1, seeders: 5, cached: false, infoHash: hash)]
        }
        let query = SourceQuery(rules: SourceRules(cachedOnly: false), addons: [], accounts: [DebridLink(service: .realdebrid, key: "test-key")],
                                includesUncached: true, extensions: [fast, slow])
        let timings = TimingLog()
        let found = try await SourceFinder.find(kind: .series, videoID: "anilist:101:3", query: query, extensionQuery: Self.query,
                                                checkCache: { _, _ in [] }, searchExtension: search,
                                                onTiming: { await timings.add($0) })
        let hashes = Set(found.compactMap { $0.infoHash })
        #expect(hashes == [Self.hash, otherHash])
        // Each source's time is kept for the list to show.
        let seen = await timings.entries
        let slowTime = seen.first { $0.source == "Slow Finder" }
        #expect(seen.count == 2)
        #expect(slowTime?.answered == true)
        #expect((slowTime?.seconds ?? 0) >= 13)
        #expect(SourceTiming(source: "SeaDex", seconds: 18.44, answered: true).label == "SeaDex 18 s")
        #expect(SourceTiming(source: "Nyaa", seconds: 3.14, answered: false).label == "Nyaa failed (3.1 s)")
    }

    @Test func refusedReleasesAreLeftOutWhereRefused() {
        let source = StreamSource(id: "ext:x:\(Self.hash)", addon: "Sample Finder", quality: "1080p", tags: [], release: "Example Show - 03",
                                  sizeBytes: 1, seeders: 5, cached: false, infoHash: Self.hash)
        let refused: [String: Set<DebridService>] = [Self.hash: [.realdebrid]]
        let onlyRealDebrid = RefusedReleases.filter([source], fetchServices: [.realdebrid], refused: refused)
        #expect(onlyRealDebrid.isEmpty)
        let alsoTorBox = RefusedReleases.filter([source], fetchServices: [.realdebrid, .torbox], refused: refused)
        #expect(alsoTorBox.count == 1)
        let refusal = DebridError(message: "Real-Debrid won't serve this release.", code: DebridError.refusedCode)
        #expect(refusal.isRefusedFile)
        #expect(!refusal.isAccountProblem)
        let other = DebridError(message: "Real-Debrid: too many requests", code: 34)
        #expect(!other.isRefusedFile)
    }

    @Test func asksWithAniListNumbering() {
        let item = MediaItem(id: "anilist:101", kind: .series, name: "Example Show",
                             anime: AnimeInfo(anilistID: 101, malID: 55, format: "TV", status: "FINISHED", episodes: 12, titleRomaji: "Example Show"))
        let target = PlaybackTarget(item: item, episode: Episode(id: "anilist:101:3", season: 1, number: 3, title: "E3"))
        let query = ExtensionQuery.make(target, index: nil)
        #expect(query?.anilistID == 101)
        #expect(query?.episode == 3)
        #expect(query?.methods == [.single, .batch])
        #expect(query?.jsonObject["anilistId"] as? Int == 101)

        let film = MediaItem(id: "anilist:202", kind: .movie, name: "Example Film", anime: AnimeInfo(anilistID: 202, format: "MOVIE"))
        #expect(ExtensionQuery.make(PlaybackTarget(item: film, episode: nil), index: nil)?.methods == [.movie])
        #expect(ExtensionQuery.make(PlaybackTarget(item: MediaItem(id: "tt0000001", kind: .series, name: "Not anime"), episode: nil), index: nil) == nil)
    }
}

/// The error a piece of work throws, or nil. Kept outside `#expect` so the test file
/// compiles the same way under every version of the testing library.
private func thrownError(_ body: () throws -> Void) -> Error? {
    do { try body(); return nil } catch { return error }
}

private func thrownError(_ body: () async throws -> Void) async -> Error? {
    do { try await body(); return nil } catch { return error }
}

private actor RequestLog {
    var requests: [URLRequest] = []
    var calls = 0
    func add(_ request: URLRequest) { requests.append(request) }
    func count() { calls += 1 }
}

private actor UpdateLog {
    var lists: [[String]] = []
    func add(_ list: [String]) { lists.append(list) }
}

private actor ServedFiles {
    var files: [URL: Data]
    init(_ files: [URL: Data]) { self.files = files }
    func set(_ url: URL, _ data: Data) { files[url] = data }
    func get(_ url: URL) throws -> Data {
        guard let data = files[url] else { throw URLError(.fileDoesNotExist) }
        return data
    }
}

private actor TimingLog {
    var entries: [SourceTiming] = []
    func add(_ entry: SourceTiming) { entries.append(entry) }
}
