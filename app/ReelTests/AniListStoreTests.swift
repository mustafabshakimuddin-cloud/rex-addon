import Foundation
import Testing
@testable import Reel

/// The AniList account: sign-in, the list, and changes sent back (queued when they can't be).
@MainActor
@Suite(.serialized)
struct AniListStoreTests {
    actor FakeAccount: AniListAccount {
        var list: [AniList.ListEntry] = []
        var saved: [AniListChange] = []
        var failure: Error?

        func set(list: [AniList.ListEntry]) { self.list = list }
        func set(failure: Error?) { self.failure = failure }

        func viewer(token: String) async throws -> AniList.Viewer { AniList.Viewer(id: 7, name: "Ren") }
        func list(token: String, userID: Int) async throws -> [AniList.ListEntry] {
            if let failure { throw failure }
            return list
        }
        func save(token: String, mediaID: Int, status: String?, progress: Int?, score: Int?) async throws {
            if let failure { throw failure }
            saved.append(AniListChange(mediaID: mediaID, status: status, progress: progress, score: score))
        }
    }

    final class MemorySecrets: @unchecked Sendable {
        private var values: [String: String] = [:]
        private let lock = NSLock()
        var store: SecretStore {
            SecretStore(read: { key in self.lock.withLock { self.values[key].flatMap { $0.isEmpty ? nil : $0 } } },
                        write: { value, key in self.lock.withLock { self.values[key] = value } })
        }
    }

    let account = FakeAccount()
    let secrets = MemorySecrets()
    let defaults = UserDefaults(suiteName: "anilist-\(UUID().uuidString)")!
    let profile = Profile(id: "test-\(UUID().uuidString)", name: "Test", symbol: "star")
    let library: Library
    let store: AniListStore

    init() {
        library = Library(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("anilist-\(UUID().uuidString).json"))
        store = AniListStore(api: account, defaults: defaults, secrets: secrets.store)
        store.switchProfile(profile)
        store.attach(library)
    }

    private func anime(_ id: Int, episodes: Int = 12, status: String = "FINISHED") -> MediaItem {
        MediaItem(id: "anilist:\(id)", kind: .series, name: "A\(id)", anime: AnimeInfo(anilistID: id, status: status, episodes: episodes))
    }

    private func entry(_ id: Int, _ status: String, progress: Int = 0) -> AniList.ListEntry {
        AniList.ListEntry(mediaID: id, status: status, progress: progress, item: anime(id))
    }

    private func episode(_ id: Int, _ number: Int) -> Episode {
        Episode(id: "anilist:\(id):\(number)", season: 1, number: number, title: "E\(number)")
    }

    private func connect() async throws {
        try await store.connect(redirect: "reel://anilist#access_token=TOKEN&token_type=Bearer&expires_in=31536000")
    }

    @Test func readsTheTokenAniListSendsBack() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let token = try #require(AniList.token("reel://anilist#access_token=abc.def%3D&token_type=Bearer&expires_in=31536000", at: at))
        #expect(token.accessToken == "abc.def=")
        #expect(token.expiresAt == at.addingTimeInterval(31_536_000))
        #expect(token.expiresWithin(days: 400, at: at))
        #expect(AniList.token("reel://anilist#error=access_denied") == nil)
    }

    @Test func connectingReadsTheListAndListsWhatsInProgress() async throws {
        await account.set(list: [entry(1, "CURRENT", progress: 3), entry(2, "PLANNING"), entry(3, "COMPLETED", progress: 12), entry(4, "PAUSED", progress: 1)])
        try await connect()
        #expect(store.isConnected)
        #expect(store.viewer?.name == "Ren")
        #expect(store.entries.count == 4)
        // Watching and paused titles join My List; Planning and Completed stay on AniList's shelves.
        #expect(Set(library.watchlist.map(\.id)) == ["anilist:1", "anilist:4"])
        // Importing doesn't echo back to AniList.
        #expect(await account.saved.isEmpty)
    }

    @Test func finishingAnEpisodeMovesProgressForwardOnly() async throws {
        await account.set(list: [entry(1, "CURRENT", progress: 3)])
        try await connect()
        library.markWatched(PlaybackTarget(item: anime(1), episode: episode(1, 4)))
        await store.flush()
        #expect(await account.saved == [AniListChange(mediaID: 1, status: "CURRENT", progress: 4)])
        // An earlier episode doesn't move it back.
        library.markWatched(PlaybackTarget(item: anime(1), episode: episode(1, 2)))
        await store.flush()
        #expect(await account.saved.count == 1)
        #expect(store.entries[1]?.progress == 4)
    }

    @Test func theLastEpisodeOfAFinishedShowCompletesIt() async throws {
        try await connect()
        library.markWatched(PlaybackTarget(item: anime(5, episodes: 2), episode: episode(5, 2)))
        await store.flush()
        #expect(await account.saved.last == AniListChange(mediaID: 5, status: "COMPLETED", progress: 2))
        // A show still airing stays Watching.
        library.markWatched(PlaybackTarget(item: anime(6, episodes: 2, status: "RELEASING"), episode: episode(6, 2)))
        await store.flush()
        #expect(await account.saved.last == AniListChange(mediaID: 6, status: "CURRENT", progress: 2))
    }

    @Test func cinemetaEpisodesReachTheirAniListEntry() async throws {
        try await connect()
        // S03E13 on Cinemeta is episode 1 of Season 3 Part 2 on AniList.
        let show = MediaItem(id: "tt2560140", kind: .series, name: "AoT")
        // Set just before use: another suite clears the shared index.
        AnimeMappingStore.current = AnimeMappingIndex([
            AnimeMappingEntry(anilistID: 104578, imdbIDs: ["tt2560140"], tvdbSeason: 3, tvdbEpisodeOffset: 12, type: "TV"),
        ])
        library.markWatched(PlaybackTarget(item: show, episode: Episode(id: "tt2560140:3:13", season: 3, number: 13, title: "E")))
        await store.flush()
        #expect(await account.saved.last == AniListChange(mediaID: 104578, status: "CURRENT", progress: 1))
    }

    @Test func listingAddsPlanningUnlessItsThere() async throws {
        await account.set(list: [entry(1, "CURRENT", progress: 3)])
        try await connect()
        library.toggleWatchlist(anime(9))
        await store.flush()
        #expect(await account.saved.last == AniListChange(mediaID: 9, status: "PLANNING"))
        let before = await account.saved.count
        library.toggleWatchlist(anime(1))
        library.toggleWatchlist(anime(1))
        await store.flush()
        #expect(await account.saved.count == before)
    }

    @Test func offlineChangesWaitAndAreSentLater() async throws {
        try await connect()
        await account.set(failure: URLError(.notConnectedToInternet))
        library.markWatched(PlaybackTarget(item: anime(1), episode: episode(1, 1)))
        library.markWatched(PlaybackTarget(item: anime(1), episode: episode(1, 2)))
        await store.flush()
        #expect(await account.saved.isEmpty)
        // Two changes to one title are one change.
        #expect(store.pending == [AniListChange(mediaID: 1, status: "CURRENT", progress: 2)])
        // They survive a restart.
        let again = AniListStore(api: account, defaults: defaults, secrets: secrets.store)
        again.switchProfile(profile)
        #expect(again.pending.count == 1)
        await account.set(failure: nil)
        await store.sync()
        #expect(await account.saved == [AniListChange(mediaID: 1, status: "CURRENT", progress: 2)])
        #expect(store.pending.isEmpty)
    }

    @Test func aRefusedTokenSignsOut() async throws {
        try await connect()
        await account.set(failure: AniList.SignedOut())
        await store.sync()
        #expect(!store.isConnected)
        #expect(store.syncError == AniList.SignedOut().localizedDescription)
    }

    @Test func scoresAreSentOutOfAHundred() async throws {
        try await connect()
        store.rate(anime(3), score: 8)
        await store.flush()
        #expect(await account.saved.last == AniListChange(mediaID: 3, score: 80))
    }

    @Test func shelvesFollowAniListsStatuses() async throws {
        await account.set(list: [entry(1, "CURRENT"), entry(2, "PLANNING"), entry(3, "COMPLETED"), entry(4, "PAUSED"), entry(5, "DROPPED")])
        try await connect()
        let shelves = store.shelves(library)
        #expect(shelves.watching.map(\.id) == ["anilist:1"])
        #expect(shelves.planning.map(\.id) == ["anilist:2"])
        #expect(shelves.completed.map(\.id) == ["anilist:3"])
        #expect(shelves.paused.map(\.id) == ["anilist:4"])
        #expect(shelves.dropped.map(\.id) == ["anilist:5"])
    }

    @Test func eachProfileHasItsOwnAccount() async throws {
        try await connect()
        store.switchProfile(Profile(id: "other-\(UUID().uuidString)", name: "Other", symbol: "star"))
        #expect(!store.isConnected)
        store.switchProfile(profile)
        #expect(store.isConnected)
    }

    @Test func readsAniListsListAnswer() throws {
        let text = """
        {"data":{"MediaListCollection":{"lists":[
          {"entries":[{"mediaId":154587,"status":"CURRENT","progress":5,"score":90,"media":{"id":154587,"format":"TV","title":{"romaji":"Sousou no Frieren"},"genres":["Adventure"],"isAdult":false}}]},
          {"entries":[{"mediaId":21,"status":"PLANNING","progress":0,"score":0,"media":{"id":21,"format":"TV","title":{"romaji":"One Piece"},"genres":["Action"],"isAdult":false}}]}]}}}
        """
        let json = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let entries = AniList.entries(json)
        #expect(entries.map(\.mediaID) == [154587, 21])
        #expect(entries.first?.score == 90)
        #expect(entries.first?.item.id == "anilist:154587")
    }
}
