import Foundation
import Testing
@testable import Reel

/// AniList: what is asked for, what comes back, and keeping inside its rate limit.
struct AniListTests {
    // A real answer (2026-11-29), trimmed: Redo of Healer (adult, not hentai) and Frieren.
    private let answer = #"""
    {"data":{"Page":{"pageInfo":{"hasNextPage":true},"media":[
      {"id":113425,"idMal":40750,"format":"TV","status":"FINISHED","season":"WINTER","seasonYear":2021,"episodes":12,"isAdult":true,
       "genres":["Action","Adventure","Ecchi","Fantasy"],"title":{"romaji":"Kaifuku Jutsushi no Yarinaoshi","english":"Redo of Healer","native":"回復術士のやり直し"},
       "coverImage":{"extraLarge":"https://s4.anilist.co/file/anilistcdn/media/anime/cover/large/bx113425-tYGRUa5pgZje.jpg","color":"#1a78d6"},
       "bannerImage":"https://s4.anilist.co/file/anilistcdn/media/anime/banner/113425-hcwuSZsuYMtt.jpg","description":"In a dark world of monsters,<br>adventurers &amp; mages","averageScore":57,
       "startDate":{"year":2021},"nextAiringEpisode":null,"tags":[{"name":"Revenge","rank":94,"category":"Theme-Drama","isAdult":false},{"name":"Threesome","rank":92,"category":"Sexual Content","isAdult":true}]},
      {"id":154587,"idMal":52991,"format":"TV","status":"FINISHED","season":"FALL","seasonYear":2023,"episodes":28,"isAdult":false,
       "genres":["Adventure","Drama","Fantasy"],"title":{"romaji":"Sousou no Frieren","english":"Frieren: Beyond Journey’s End","native":"葬送のフリーレン"},
       "coverImage":{"extraLarge":"https://s4.anilist.co/file/anilistcdn/media/anime/cover/large/bx154587-qQTzQnEJJ3oB.jpg","color":"#bbf1a1"},
       "bannerImage":null,"description":"The adventure is over <i>but</i> life goes on","averageScore":90,"startDate":{"year":2023},
       "nextAiringEpisode":{"episode":29,"airingAt":1800000000},"tags":[{"name":"Travel","rank":96,"category":"Theme-Other","isAdult":false}]}
    ]}}}
    """#

    private var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(answer.utf8))) as? [String: Any] ?? [:] }

    @Test func titlesComeBackWithLabelsAndIds() throws {
        let page = AniList.pageOf(json, filter: ContentFilter(blockNSFW: false))
        #expect(page.hasNext)
        let frieren = try #require(page.items.last)
        #expect(frieren.id == "anilist:154587")
        #expect(frieren.kind == .series)
        #expect(frieren.name == "Frieren: Beyond Journey’s End")
        #expect(frieren.rating == "9.0")
        #expect(frieren.year == "2023")
        #expect(frieren.overview == "The adventure is over but life goes on")
        #expect(frieren.anime?.malID == 52991)
        #expect(frieren.anime?.titleRomaji == "Sousou no Frieren")
        #expect(frieren.anime?.nextEpisode == 29)
        #expect(frieren.anime?.nextEpisodeAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(ContentPolicy.tier(frieren, blocklist: ContentBlocklist()) == .safe)
        let redo = try #require(page.items.first)
        #expect(redo.overview == "In a dark world of monsters,\nadventurers & mages")
        #expect(ContentPolicy.tier(redo, blocklist: ContentBlocklist()) == .nsfw)
    }

    @Test func resultsAreFilteredAgainInTheApp() {
        // Even if AniList let an NSFW title through, a blocking profile doesn't see it.
        let saved = ContentBlocklist.current
        ContentBlocklist.current = ContentBlocklist()
        defer { ContentBlocklist.current = saved }
        #expect(AniList.pageOf(json, filter: ContentFilter(blockNSFW: true)).items.map(\.id) == ["anilist:154587"])
        #expect(AniList.pageOf(json, filter: ContentFilter(blockNSFW: false)).items.count == 2)
    }

    @Test func hentaiIsAlwaysLeftOutAndNSFWOnlyWhenBlocked() {
        let blocking = AniList.contentVariables(ContentFilter(blockNSFW: true))
        #expect(blocking["genreNotIn"] as? [String] == ["Hentai", "Ecchi"])
        #expect(blocking["isAdult"] as? Bool == false)
        let allowing = AniList.contentVariables(ContentFilter(blockNSFW: false))
        #expect(allowing["genreNotIn"] as? [String] == ["Hentai"])
        #expect(allowing["isAdult"] == nil)
        // Kids always block NSFW.
        #expect(AniList.contentVariables(ContentFilter(kidsOnly: true, blockNSFW: false))["isAdult"] as? Bool == false)
    }

    @Test func aTooManyRequestsAnswerWaitsAndRetries() async {
        let waits = Waits()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let limiter = AniList.RateLimiter(clock: { start }, sleep: { await waits.add($0) })
        await limiter.record(status: 429, remaining: 0, reset: nil, retryAfter: 7)
        await limiter.awaitTurn()
        #expect(await waits.all == [7])
        // After the wait, requests go straight through.
        await limiter.record(status: 200, remaining: 28, reset: nil, retryAfter: nil)
        await limiter.awaitTurn()
        #expect(await waits.all == [7])
    }

    @Test func everyRequestWaitsOutA429NotJustTheFirst() async {
        let waits = Waits()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        // A real pause, so the second request comes while the first is still waiting.
        let limiter = AniList.RateLimiter(clock: { start }, sleep: { seconds in
            await waits.add(seconds)
            try? await Task.sleep(nanoseconds: 200_000_000)
        })
        await limiter.record(status: 429, remaining: 0, reset: nil, retryAfter: 7)
        async let first: Void = limiter.awaitTurn()
        async let second: Void = limiter.awaitTurn()
        _ = await (first, second)
        #expect(await waits.all == [7, 7])
    }

    @Test func runningOutWaitsForTheReset() async {
        let waits = Waits()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let limiter = AniList.RateLimiter(clock: { start }, sleep: { await waits.add($0) })
        await limiter.record(status: 200, remaining: 0, reset: start.addingTimeInterval(20), retryAfter: nil)
        await limiter.awaitTurn()
        #expect(await waits.all == [20])
        #expect(await limiter.remaining == 0)
    }

    @Test func seasonsFollowTheCalendar() {
        let fall = AniList.Season.of(ISO8601DateFormatter().date(from: "2026-11-29T00:00:00Z")!)
        #expect(fall.season == .fall && fall.year == 2026)
        let winter = AniList.Season.of(ISO8601DateFormatter().date(from: "2027-01-02T00:00:00Z")!)
        #expect(winter.season == .winter && winter.year == 2027)
    }
}

private actor Waits {
    private(set) var all: [TimeInterval] = []
    func add(_ wait: TimeInterval) { all.append(wait) }
}
