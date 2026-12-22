import Foundation
import Testing
@testable import Reel

/// Ranking: a release you chose to download, once ready, ahead of the other ready ones; the
/// index's best (SeaDex) next; size judged per episode, never by a pack's total.
@MainActor
@Suite(.serialized)
struct PackRankingTests {
    init() {
        ChosenReleases.defaults = UserDefaults(suiteName: "chosen-\(UUID().uuidString)")!
        PlayedPacks.defaults = UserDefaults(suiteName: "packs-\(UUID().uuidString)")!
    }

    private func source(_ id: String, quality: String = "1080p", tags: [String] = [], cached: Bool = true,
                        release: String? = nil, file: String? = nil, sizeBytes: Double = 0,
                        episodeCount: Int? = nil) -> StreamSource {
        StreamSource(id: id, addon: "Test", addonHost: nil, quality: quality, tags: tags, release: release ?? "Show.\(id)-GRP",
                     file: file, size: nil, sizeBytes: sizeBytes, seeders: 5, provider: nil, languages: nil, debridTag: nil,
                     cached: cached, url: nil, infoHash: id, fileIndex: nil, bingeGroup: nil, episodeCount: episodeCount)
    }

    private func memory() -> SourceMemory {
        SourceMemory(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("sources-\(UUID().uuidString).json"))
    }

    private let gb = 1_073_741_824.0

    @Test func aReadyReleaseYouChoseComesFirst() {
        ChosenReleases.note("MINE")
        let sources = [source("4k", quality: "4K"), source("mine", quality: "720p")]
        // Case doesn't matter: hashes come both ways.
        #expect(SourceRanker.rank(sources, memory: memory()).map(\.id) == ["mine", "4k"])
    }

    /// The pack an earlier episode played from comes first for the next, however it's started.
    @Test func thePackYouPlayedComesFirstForTheNextEpisode() {
        PlayedPacks.note("PACK")
        let sources = [source("4k", quality: "4K"), source("mine", tags: ["Best"]), source("pack", tags: ["Batch"])]
        #expect(SourceRanker.rank(sources, memory: memory()).map(\.id) == ["pack", "mine", "4k"])
        // Only once it's ready there.
        let waiting = [source("4k", quality: "4K"), source("pack", tags: ["Batch"], cached: false)]
        #expect(SourceRanker.rank(waiting, memory: memory()).map(\.id) == ["4k", "pack"])
    }

    @Test func aChoiceStillDownloadingDoesntJumpTheReadyOnes() {
        ChosenReleases.note("mine")
        let sources = [source("mine", cached: false), source("ready", quality: "720p")]
        #expect(SourceRanker.rank(sources, memory: memory()).map(\.id) == ["ready", "mine"])
    }

    @Test func choicesAreKeptAndForgottenInTime() {
        let old = Date().addingTimeInterval(-61 * 86_400)
        ChosenReleases.note("old", at: old)
        ChosenReleases.note("new")
        #expect(ChosenReleases.snapshot() == ["new"])
    }

    @Test func theIndexsBestLeadsTheReadyOnesPacksIncluded() {
        let sources = [source("4k", quality: "4K"), source("best", tags: ["Best", "Batch"], release: "[Group] Show (01-12)")]
        #expect(SourceRanker.rank(sources, memory: memory()).map(\.id) == ["best", "4k"])
    }

    @Test func theIndexsBestNeverJumpsAReadyRelease() {
        let sources = [source("best", tags: ["Best"], cached: false), source("ready", quality: "720p"),
                       source("other", cached: false)]
        #expect(SourceRanker.rank(sources, memory: memory()).map(\.id) == ["ready", "best", "other"])
    }

    @Test func aBigPackOfSmallFilesLosesToABetterSingle() {
        // 28 episodes in 20 GB is about 0.7 GB each; the single file is 2 GB.
        let pack = source("pack", tags: ["Batch"], release: "[Group] Show (01-28) [Batch]", sizeBytes: 20 * gb)
        let single = source("single", release: "[Group] Show - 05", sizeBytes: 2 * gb)
        #expect(pack.packEpisodes == 28)
        #expect(abs((pack.episodeBytes ?? 0) - 20 * gb / 28) < 1)
        #expect(pack.fileBytes == 0)
        #expect(single.episodeBytes == 2 * gb && single.fileBytes == 2 * gb)
        #expect(SourceRanker.rank([pack, single], memory: memory()).map(\.id) == ["single", "pack"])
    }

    @Test func aPackWithItsFileNamedIsThatFilesSize() {
        let pack = source("pack", tags: ["Batch"], release: "Show S01 1080p", file: "Show S01E05.mkv", sizeBytes: 3 * gb)
        #expect(pack.episodeBytes == 3 * gb && pack.fileBytes == 3 * gb)
    }

    @Test func theSizeLimitIsPerEpisode() {
        var rules = SourceRules()
        rules.maxSizeGB = 2
        rules.cachedOnly = false
        let pack = source("pack", tags: ["Batch"], release: "[Group] Show (01-28)", sizeBytes: 40 * gb)
        let big = source("big", sizeBytes: 5 * gb)
        let counted = source("counted", tags: ["Batch"], sizeBytes: 40 * gb, episodeCount: 10)
        #expect(SourceFinder.passes(pack, rules, hasDebrid: true))
        #expect(!SourceFinder.passes(big, rules, hasDebrid: true))
        #expect(!SourceFinder.passes(counted, rules, hasDebrid: true))
    }

    @Test func episodeSpansFromNames() {
        #expect(AnimeRelease.episodeSpan("[Group] Show (01-28) [1080p]") == 28)
        #expect(AnimeRelease.episodeSpan("[Group] Show (2019-2021) [1080p]") == nil)
        #expect(AnimeRelease.episodeSpan("[Group] Show - 05") == nil)
    }

    @Test func anExtensionsBestAndPacksAreRead() {
        let item = SourceExtension(id: "seadex", name: "SeaDex", version: "1", code: URL(string: "https://example.com/a.js")!,
                                   source: URL(string: "https://example.com/list.json")!)
        let json: [Any] = [
            ["hash": String(repeating: "a", count: 40), "title": "[Group] Show", "type": "best", "episodes": 12, "size": 12_000],
            ["hash": String(repeating: "b", count: 40), "title": "[Other] Show - 05", "type": "alt", "size": 1_000],
        ]
        let found = ExtensionResults.sources(json, from: item)
        #expect(found.count == 2)
        #expect(found[0].isIndexBest && found[0].isPack && found[0].packEpisodes == 12)
        #expect(found[0].episodeBytes == 1_000)
        #expect(!found[1].isIndexBest && !found[1].isPack)
    }

    @Test func aPackNumberedAcrossTheShowPicksByPosition() {
        let files = (29...40).map { DebridFile(id: $0 - 28, path: "/Show S2/[Group] Show - \($0).mkv", bytes: 500, selected: false) }
        let wanted = source("pack", tags: ["Batch"]).forEpisode(Episode(id: "tt1:2:3", season: 2, number: 3, title: "Ep"))
        #expect(DebridFetch.pickFile(files, source: wanted, episode: nil)?.path.hasSuffix("- 31.mkv") == true)
        // A pack that starts at 1, or just past it, never picks by position: a missing number isn't guessed.
        let plain = (1...5).map { DebridFile(id: $0, path: "/Show - 0\($0).mkv", bytes: 500 + Int64($0), selected: false) }
        #expect(DebridFetch.byPosition(plain, number: 9, season: nil) == nil)
        let missingFirst = (2...12).map { DebridFile(id: $0, path: "/Show - \($0).mkv", bytes: 500, selected: false) }
        #expect(DebridFetch.byPosition(missingFirst, number: 1, season: nil) == nil)
    }

    /// The player loads about 10 minutes ahead: the engine's own default (~40 s) ran dry on large files.
    @Test func thePlayerLoadsAboutTenMinutesAhead() {
        #expect(PlayerModel.forwardBufferSegments * 4 >= 600)
    }
}
