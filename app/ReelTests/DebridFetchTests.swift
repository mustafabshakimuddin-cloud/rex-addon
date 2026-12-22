import Foundation
import Testing
@testable import Reel

/// Fetching a release Real-Debrid hasn't cached: add, choose the file, watch, play; or fail tidily.
@Suite(.serialized)
struct DebridFetchTests {
    /// A Real-Debrid account that plays back a script of statuses.
    final class FakeAccount: DebridTorrents, @unchecked Sendable {
        var existing: [DebridTorrent] = []
        var files = [DebridFile(id: 1, path: "/Show - 01.mkv", bytes: 400, selected: false),
                     DebridFile(id: 2, path: "/Show - 02.mkv", bytes: 410, selected: false)]
        var script: [(String, Double)] = []
        var calls: [String] = []
        var selected: [Int] = []
        var infoOverride: ((String) -> DebridTorrent?)?

        func torrents() async throws -> [DebridTorrent] { calls.append("list"); return existing }
        func addMagnet(_ hash: String) async throws -> String { calls.append("add \(hash)"); return "NEW" }
        func info(_ id: String) async throws -> DebridTorrent {
            if let override = infoOverride?(id) { return override }
            if let found = existing.first(where: { $0.id == id }) { return found }
            let (status, progress) = script.count > 1 ? script.removeFirst() : script[0]
            let shown = files.map { DebridFile(id: $0.id, path: $0.path, bytes: $0.bytes, selected: selected.contains($0.id)) }
            return DebridTorrent(id: id, hash: "abc", status: status, progress: progress, speed: 5_000_000, seeders: 12, files: shown,
                                 links: status == "downloaded" ? selected.map { "https://real-debrid.com/d/\($0)" } : [])
        }
        func selectFiles(_ id: String, files: [Int]) async throws { calls.append("select \(files)"); selected = files }
        func delete(_ id: String) async throws { calls.append("delete \(id)") }
        func unrestrict(_ link: String) async throws -> URL {
            calls.append("unrestrict")
            return URL(string: "https://download.example/\(link.components(separatedBy: "/").last ?? "").mkv")!
        }
    }

    init() { AddedTorrents.defaults = UserDefaults(suiteName: "debrid-\(UUID().uuidString)")! }

    private func source(file: String? = "Show - 02.mkv", index: Int? = nil) -> StreamSource {
        StreamSource(id: "s", addon: "Torrentio", addonHost: nil, quality: "1080p", tags: [], release: "[Group] Show (01-02)", file: file,
                     size: nil, sizeBytes: 0, seeders: 12, provider: nil, languages: nil, debridTag: nil, cached: false,
                     url: nil, infoHash: "ABC", fileIndex: index, bingeGroup: nil)
    }

    @Test func addsChoosesTheFileWatchesAndPlays() async throws {
        let account = FakeAccount()
        account.script = [("magnet_conversion", 0), ("waiting_files_selection", 0), ("downloading", 20), ("downloading", 70), ("downloaded", 100)]
        let url = try await DebridFetch(api: account, source: source(), sleep: { _ in }).run()
        #expect(url.absoluteString == "https://download.example/2.mkv")
        #expect(account.calls == ["list", "add abc", "select [1, 2]", "unrestrict"])
        #expect(AddedTorrents.contains("NEW"))
    }

    @Test func reusesTheReleaseWhenTheAccountHasItsFile() async throws {
        let account = FakeAccount()
        account.existing = [DebridTorrent(id: "OLD", hash: "abc", status: "downloaded", progress: 100,
                                          files: [DebridFile(id: 1, path: "/Show - 01.mkv", bytes: 400, selected: false),
                                                  DebridFile(id: 2, path: "/Show - 02.mkv", bytes: 410, selected: true)],
                                          links: ["https://real-debrid.com/d/old"])]
        let url = try await DebridFetch(api: account, source: source(), sleep: { _ in }).run()
        #expect(url.absoluteString == "https://download.example/old.mkv")
        #expect(!account.calls.contains { $0.hasPrefix("add") })
    }

    @Test func aStalledReleaseFailsAndIsRemoved() async {
        let account = FakeAccount()
        account.script = [("waiting_files_selection", 0), ("downloading", 5)]
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let fetch = DebridFetch(api: account, source: source(), clock: { clock.now }, sleep: { clock.now = clock.now.addingTimeInterval($0) })
        do {
            _ = try await fetch.run()
            Issue.record("expected a stall")
        } catch let error as DebridError {
            #expect(error.code == DebridFetch.stalled)
        } catch {
            Issue.record("unexpected \(error)")
        }
        #expect(account.calls.contains("delete NEW"))
        #expect(!AddedTorrents.contains("NEW"))
    }

    @Test func torrentsTheUserAddedAreNeverDeleted() async {
        let account = FakeAccount()
        let theirs = DebridTorrent(id: "THEIRS", hash: "abc", status: "waiting_files_selection")
        account.existing = [theirs]
        var asked = 0
        // Reused while it waits for a file choice, then it fails.
        account.infoOverride = { id in
            defer { asked += 1 }
            return asked == 0 ? theirs : DebridTorrent(id: id, hash: "abc", status: "error")
        }
        _ = try? await DebridFetch(api: account, source: source(), sleep: { _ in }).run()
        #expect(!account.calls.contains { $0.hasPrefix("delete") })
    }

    @Test func choosingTheFile() {
        let files = [DebridFile(id: 1, path: "/Pack/Extras/Creditless OP.mkv", bytes: 90, selected: false),
                     DebridFile(id: 2, path: "/Pack/Show - 05 (1080p).mkv", bytes: 500, selected: false),
                     DebridFile(id: 3, path: "/Pack/Show - 06 (1080p).mkv", bytes: 520, selected: false),
                     DebridFile(id: 4, path: "/Pack/readme.txt", bytes: 1, selected: false)]
        #expect(DebridFetch.pickFile(files, source: source(file: "Show - 05 (1080p).mkv"), episode: nil)?.id == 2)
        #expect(DebridFetch.pickFile(files, source: source(file: nil, index: 2), episode: nil)?.id == 3)
        #expect(DebridFetch.pickFile(files, source: source(file: nil), episode: 5)?.id == 2)
        #expect(DebridFetch.pickFile(files, source: source(file: nil), episode: nil)?.id == 3)
    }

    @Test func readsRealDebridsAnswers() throws {
        let json = try JSONSerialization.jsonObject(with: Data(#"""
        {"id":"ABCD","hash":"ABC","status":"downloading","progress":42.5,"speed":1234567,"seeders":9,
         "files":[{"id":1,"path":"/a.mkv","bytes":100,"selected":1},{"id":2,"path":"/b.mkv","bytes":200,"selected":0}],"links":[]}
        """#.utf8)) as! [String: Any]
        let torrent = try #require(RealDebridTorrents.torrent(json))
        #expect(torrent.hash == "abc")
        #expect(torrent.progress == 42.5)
        #expect(torrent.files.map(\.selected) == [true, false])
    }

    /// A release you pick from an addon whose link says it's still downloading is watched on your
    /// account with its progress, starting with the account the addon used.
    @MainActor @Test func pickedAddonReleaseStillDownloadingIsWatched() {
        var addon = source()
        addon.debridTag = "AD+"
        addon.cached = true
        addon.url = URL(string: "https://addon.example/resolve/alldebrid/abc/2")
        let accounts = [DebridLink(service: .realdebrid, key: "R"), DebridLink(service: .alldebrid, key: "A")]
        #expect(PlaybackCenter.canWait(for: addon, accounts: accounts))
        #expect(!PlaybackCenter.canWait(for: addon, accounts: []))
        var noHash = addon
        noHash.infoHash = nil
        #expect(!PlaybackCenter.canWait(for: noHash, accounts: accounts))
        let torrent = PlaybackCenter.waiting(addon)
        #expect(torrent.isBareTorrent && !torrent.isCached && torrent.infoHash == addon.infoHash)
        #expect(PlaybackCenter.accounts(accounts, preferring: addon.debridTag).map(\.service) == [.alldebrid, .realdebrid])
        #expect(PlaybackCenter.accounts(accounts, preferring: nil).map(\.service) == [.realdebrid, .alldebrid])
    }

    /// With no account set up in Reel, the account an addon's link was made for is used to follow it.
    @MainActor @Test func readsTheAccountFromAnAddonLink() {
        var addon = source()
        addon.url = URL(string: "https://torrentio.example/resolve/realdebrid/KEY123/abc/null/0/Show%20-%2002.mkv")
        #expect(PlaybackCenter.linkAccount(addon) == DebridLink(service: .realdebrid, key: "KEY123"))
        #expect(PlaybackCenter.waitAccounts(addon, []).map(\.service) == [.realdebrid])
        // Your TorBox doesn't take its place: the download is already running on Real-Debrid.
        #expect(PlaybackCenter.waitAccounts(addon, [DebridLink(service: .torbox, key: "TB")]).map(\.service) == [.realdebrid, .torbox])
        // A key with an escaped slash stays one key.
        addon.url = URL(string: "https://torrentio.example/resolve/realdebrid/AB%2FCD/abc/null/0/x.mkv")
        #expect(PlaybackCenter.linkAccount(addon)?.key == "AB/CD")
        addon.url = URL(string: "https://addon.example/play/abc")
        #expect(PlaybackCenter.linkAccount(addon) == nil)
    }
}
