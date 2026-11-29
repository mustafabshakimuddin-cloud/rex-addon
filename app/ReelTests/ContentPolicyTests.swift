import Foundation
import Testing
@testable import Reel

/// Hentai is never shown; NSFW anime only when a profile allows it; titles not yet known are shown.
struct ContentPolicyTests {
    private let none = ContentBlocklist()

    private func anime(_ id: Int, _ labels: ContentLabels?, genres: [String] = []) -> MediaItem {
        MediaItem(id: "anilist:\(id)", kind: .series, name: "Title \(id)", genres: genres,
                  anime: AnimeInfo(anilistID: id, malID: id + 100_000, labels: labels))
    }

    private func tier(_ item: MediaItem, _ list: ContentBlocklist? = nil) -> ContentTier {
        ContentPolicy.tier(item, blocklist: list ?? none)
    }

    // Each row: what the catalogues say, and where that leaves the title.
    @Test func verdicts() {
        let rows: [(ContentLabels, ContentTier)] = [
            (ContentLabels(anilistGenres: ["Hentai"]), .hentai),
            (ContentLabels(anilistGenres: ["hentai"]), .hentai),
            (ContentLabels(malGenres: ["Hentai"]), .hentai),
            (ContentLabels(malRating: "rx"), .hentai),
            (ContentLabels(malRating: "Rx - Hentai"), .hentai),
            // Adult, R18 and NSFW flags are broader than hentai: behind the toggle, never always-blocked.
            (ContentLabels(anilistGenres: ["Action", "Ecchi"], anilistAdult: true), .nsfw),
            (ContentLabels(anilistGenres: ["Drama", "Psychological"], anilistAdult: true), .nsfw),
            (ContentLabels(anilistGenres: ["Comedy", "Ecchi"]), .nsfw),
            (ContentLabels(anilistTags: [RankedTag("Nudity", rank: 50, category: "Cast-Traits")]), .nsfw),
            (ContentLabels(anilistTags: [RankedTag("Nudity", rank: 49, category: "Cast-Traits")]), .safe),
            (ContentLabels(anilistTags: [RankedTag("Large Breasts", rank: 60, category: "Sexual Content", isAdult: true)]), .nsfw),
            (ContentLabels(anilistTags: [RankedTag("Large Breasts", rank: 59, category: "Sexual Content", isAdult: true)]), .safe),
            (ContentLabels(anilistTags: [RankedTag("Tentacles", rank: 80, isAdult: true)]), .nsfw),
            (ContentLabels(malGenres: ["Erotica"]), .nsfw),
            (ContentLabels(malRating: "r+"), .nsfw),
            (ContentLabels(malRating: "R+ - Mild Nudity"), .nsfw),
            (ContentLabels(malRating: "R - 17+ (violence & profanity)"), .safe),
            (ContentLabels(kitsuNSFW: true), .nsfw),
            (ContentLabels(anilistGenres: ["Adventure", "Drama", "Fantasy"], anilistAdult: false), .safe),
            (ContentLabels(), .safe),
        ]
        for (index, row) in rows.enumerated() {
            #expect(tier(anime(index + 1, row.0)) == row.1, "row \(index)")
        }
    }

    // Titles AniList marks adult without the Hentai genre (checked 2026-11-29): risqué, not hentai.
    @Test func riskyButNotHentaiStaysBehindTheToggle() {
        let titles: [(String, [String])] = [
            ("Redo of Healer", ["Action", "Adventure", "Ecchi", "Fantasy"]),
            ("Interspecies Reviewers", ["Comedy", "Ecchi", "Fantasy"]),
            ("Belladonna of Sadness", ["Drama", "Psychological"]),
        ]
        for (index, row) in titles.enumerated() {
            let item = anime(900 + index, ContentLabels(anilistGenres: row.1, anilistAdult: true))
            #expect(tier(item) == .nsfw, "\(row.0)")
            #expect(!ContentPolicy.isShown(item, filter: ContentFilter(blockNSFW: true), blocklist: none), "\(row.0)")
            #expect(ContentPolicy.isShown(item, filter: ContentFilter(blockNSFW: false), blocklist: none), "\(row.0)")
        }
    }

    @Test func hentaiIsNeverShownWhateverTheSettings() {
        let item = anime(1, ContentLabels(anilistGenres: ["Hentai"]))
        for kids in [false, true] {
            for block in [false, true] {
                #expect(!ContentPolicy.isShown(item, filter: ContentFilter(kidsOnly: kids, blockNSFW: block), blocklist: none))
            }
        }
    }

    @Test func unknownTitlesAreShown() {
        let unknown = anime(2, nil)
        #expect(tier(unknown) == .unknown)
        #expect(ContentPolicy.isShown(unknown, filter: ContentFilter(blockNSFW: true), blocklist: none))
        // A plain Cinemeta title, never matched to an anime catalogue.
        let film = MediaItem(id: "tt0111161", kind: .movie, name: "Film", genres: ["Drama"])
        #expect(tier(film) == .unknown)
        #expect(ContentPolicy.isShown(film, filter: ContentFilter(), blocklist: none))
    }

    @Test func blocklistHitsAreKnownEvenWithoutLabels() {
        let list = ContentBlocklist(hentai: ["mal:100003", "tt9999999"], nsfw: ["kitsu:77"])
        #expect(tier(anime(3, nil), list) == .hentai)
        // Matched by the title's own id, as a Cinemeta title would be.
        #expect(tier(MediaItem(id: "tt9999999", kind: .movie, name: "X"), list) == .hentai)
        let kitsu = MediaItem(id: "tt1", kind: .series, name: "Y", anime: AnimeInfo(kitsuID: 77))
        #expect(tier(kitsu, list) == .nsfw)
        // A miss proves nothing: still unknown.
        #expect(tier(anime(4, nil), list) == .unknown)
    }

    @Test func adultAnimationFromCinemetaIsNSFWNotHentai() {
        let item = MediaItem(id: "tt5", kind: .movie, name: "Z", genres: ["Animation", "Adult"])
        #expect(tier(item) == .nsfw)
        #expect(tier(MediaItem(id: "tt5", kind: .movie, name: "Z", genres: ["Animation", "Comedy"])) == .unknown)
    }

    @Test func kidsAlwaysBlockNSFW() {
        let nsfw = anime(6, ContentLabels(anilistGenres: ["Ecchi"]))
        #expect(!ContentPolicy.isShown(nsfw, filter: ContentFilter(kidsOnly: true, blockNSFW: false), blocklist: none))
    }

    @Test func titlesSavedBeforeAnimeInfoStillLoad() throws {
        let old = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"id":"tt1","kind":"movie","name":"Old"}"#.utf8))
        #expect(old.anime == nil)
        let json = #"{"id":"anilist:5","kind":"series","anime":{"anilistID":5,"labels":{"anilistGenres":["Ecchi"],"future":"field"}}}"#
        let withAnime = try JSONDecoder().decode(MediaItem.self, from: Data(json.utf8))
        #expect(withAnime.anime?.labels != nil)
        #expect(tier(withAnime) == .nsfw)
        // And back again.
        let again = try JSONDecoder().decode(MediaItem.self, from: JSONEncoder().encode(withAnime))
        #expect(again == withAnime)
    }

    @Test func adultTrackersAndStrayReleasesAreDropped() {
        #expect(ContentPolicy.isAdultTracker("https://sukebei.nyaa.si/?page=rss"))
        #expect(!ContentPolicy.isAdultTracker("https://nyaa.si/?page=rss"))
        func source(_ release: String, provider: String? = nil) -> StreamSource {
            StreamSource(id: release, addon: "Torrentio", addonHost: nil, quality: "1080p", tags: [], release: release, file: nil,
                         size: nil, sizeBytes: 0, seeders: nil, provider: provider, languages: nil, debridTag: nil, cached: true,
                         url: nil, infoHash: nil, fileIndex: nil, bingeGroup: nil)
        }
        #expect(ContentPolicy.isAdultRelease(source("[Group] Something [Hentai] [1080p]")))
        #expect(!ContentPolicy.isAdultRelease(source("[SubsPlease] Frieren - 05 (1080p)")))
        #expect(ContentPolicy.isAdultRelease(source("[SubsPlease] Frieren - 05 (1080p)", provider: "Sukebei")))
    }

    @Test func badBlocklistDownloadsAreIgnored() {
        #expect(ContentBlocklist.decode(Data("not json".utf8)) == nil)
        #expect(ContentBlocklist.decode(Data(#"{"version":1,"hentai":[]}"#.utf8)) == nil)
        #expect(ContentBlocklist.decode(Data(#"{"version":1,"hentai":["anilist:1"],"nsfw":[]}"#.utf8)) != nil)
    }

    @Test func profilesBlockNSFWByDefaultAndOldFilesAgree() throws {
        let old = try JSONDecoder().decode([Profile].self, from: Data(#"[{"id":"a","name":"A","symbol":"star.fill","isKids":false}]"#.utf8))
        #expect(old.first?.blockNSFW == true)
        #expect(Profile(id: "k", name: "Kid", symbol: "star.fill", isKids: true, blockNSFW: false).contentFilter.blocksNSFW)
    }
}
