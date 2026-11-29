import Foundation
import Testing
@testable import Reel

/// Anime Mode: the timetable, countdowns, Home's sections and the profile setting.
struct AnimeModeTests {
    private func anime(_ id: Int) -> MediaItem {
        MediaItem(id: "anilist:\(id)", kind: .series, name: "A\(id)", anime: AnimeInfo(anilistID: id))
    }

    private func airing(_ id: Int, _ episode: Int, _ at: String) -> AniList.Airing {
        AniList.Airing(item: anime(id), episode: episode, airingAt: ISO8601DateFormatter().date(from: at)!)
    }

    @Test func timetableGroupsByLocalDay() {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let entries = [
            airing(1, 5, "2026-11-29T16:00:00Z"),   // 30 Nov 01:00 in Tokyo
            airing(2, 3, "2026-11-29T10:00:00Z"),   // 29 Nov 19:00
            airing(3, 8, "2026-11-29T09:00:00Z"),   // 29 Nov 18:00
            airing(3, 8, "2026-11-29T09:00:00Z"),   // listed twice by a paging overlap
        ]
        let days = AiringTimetable.days(entries, calendar: tokyo)
        #expect(days.count == 2)
        #expect(days.first?.entries.map(\.item.id) == ["anilist:3", "anilist:2"])
        #expect(AiringTimetable.days(entries, calendar: tokyo, only: [1]).flatMap(\.entries).map(\.item.id) == ["anilist:1"])
    }

    @Test func countdowns() {
        let now = ISO8601DateFormatter().date(from: "2026-11-29T12:00:00Z")!
        #expect(AiringTimetable.countdown(from: now, to: now.addingTimeInterval(2 * 86_400 + 4 * 3600 + 30 * 60))
                == AiringTimetable.Countdown(days: 2, hours: 4, minutes: 30))
        #expect(AiringTimetable.countdown(from: now, to: now.addingTimeInterval(20)) == AiringTimetable.Countdown(days: 0, hours: 0, minutes: 1))
        #expect(AiringTimetable.countdown(from: now, to: now.addingTimeInterval(-60)).hasAired)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let week = AiringTimetable.week(now: now, calendar: utc)
        #expect(week.start == ISO8601DateFormatter().date(from: "2026-11-29T00:00:00Z"))
        #expect(week.end == ISO8601DateFormatter().date(from: "2026-12-06T00:00:00Z"))
    }

    @Test func homeSectionsAskAniList() {
        let fall = ISO8601DateFormatter().date(from: "2026-11-29T00:00:00Z")!
        #expect(AnimeHomeSection.nextSeason.query(fall) == AnimeQuery(sort: .popularity, season: .winter, year: 2027))
        #expect(AnimeHomeSection.myList.query(fall) == nil)
    }

    @Test func profilesStartOutsideAnimeMode() throws {
        #expect(!Profile(id: "a", name: "A", symbol: "star.fill").animeMode)
        let old = try JSONDecoder().decode([Profile].self, from: Data(#"[{"id":"a","name":"A","symbol":"star.fill"}]"#.utf8))
        #expect(old.first?.animeMode == false)
    }
}
