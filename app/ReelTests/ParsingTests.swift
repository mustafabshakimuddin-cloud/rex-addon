import Foundation
import Testing
@testable import Reel

/// Release parsing: what a Stremio stream's free text says, pulled apart.
struct ParsingTests {
    private func stream(name: String, title: String, url: String? = "https://torrentio.strem.fun/resolve/realdebrid/KEY/abc/null/0/file.mkv",
                        hash: String? = "ABCDEF", index: Int? = 0) -> StreamSource? {
        var raw = StremioStreams.RawStream()
        raw.name = name
        raw.title = title
        raw.url = url
        raw.infoHash = hash
        raw.fileIdx = index
        return raw.source(index: 0, addon: "Torrentio", addonHost: "torrentio.strem.fun")
    }

    @Test func torrentioLine() throws {
        let source = try #require(stream(
            name: "[RD+] Torrentio\n4k DV | HDR",
            title: "Movie.2024.2160p.WEB-DL.DV.HDR.Atmos-FLUX\nMovie.2024.2160p.WEB-DL.DV.HDR.Atmos-FLUX.mkv\n👤 42 💾 18.3 GB ⚙️ TorrentGalaxy\n🇬🇧 / 🇫🇷"))
        #expect(source.quality == "4K")
        #expect(source.isCached)
        #expect(source.tags.contains("DV"))
        #expect(source.tags.contains("HDR"))
        #expect(source.tags.contains("Atmos"))
        #expect(source.seeders == 42)
        #expect(source.size == "18.3 GB")
        #expect(abs(source.sizeBytes - 18.3 * 1_073_741_824) < 1)
        #expect(source.provider == "TorrentGalaxy")
        #expect(source.releaseGroup == "FLUX")
        #expect(source.infoHash == "abcdef")
        #expect(source.needsResolve)
    }

    @Test func tsExtensionIsNotACam() throws {
        let source = try #require(stream(name: "[RD+] Comet", title: "Some.Show.S01E01.WEB.h264-GRP.ts"))
        #expect(source.quality == "Other")
        let cam = try #require(stream(name: "[RD+] Comet", title: "Movie.2025.HDTS.x264-GRP"))
        #expect(cam.quality == "CAM")
    }

    @Test func threeDAndCodecs() throws {
        let source = try #require(stream(name: "[RD+] Torrentio\n1080p", title: "Avatar.2009.1080p.3D.HSBS.BluRay.x265-GRP"))
        #expect(source.tags.contains("3D"))
        #expect(source.tags.contains("HEVC"))
        let plus = try #require(stream(name: "[RD+] Torrentio\n4k", title: "Movie.2160p.HDR10+.AV1-GRP"))
        #expect(plus.tags.contains("HDR10+"))
        #expect(plus.tags.contains("AV1"))
    }

    @Test func hashFromAPlaybackLink() throws {
        let hash = "0123456789abcdef0123456789abcdef01234567"
        #expect(StremioStreams.hashInPath("https://addon.example/resolve/realdebrid/KEY/\(hash)/null/0/Film.mkv") == hash)
        #expect(StremioStreams.hashInPath("https://comet.example/playback/eyJ9/\(hash)/1/x") == hash)
        #expect(StremioStreams.hashInPath("https://download.real-debrid.com/d/ABC/Film.mkv") == nil)
        let source = try #require(stream(name: "[RD+] Addon\n1080p", title: "Film.1080p-X",
                                          url: "https://addon.example/resolve/realdebrid/KEY/\(hash.uppercased())/null/0/Film.mkv", hash: nil))
        #expect(source.infoHash == hash)
    }

    @Test func filters() throws {
        let threeD = try #require(stream(name: "[RD+] Comet", title: "Film.2010.1080p.3D.SBS-X"))
        #expect(!SourceFinder.passes(threeD, SourceRules(excludedQualities: ["threed"]), hasDebrid: true))
        let few = try #require(stream(name: "[RD download] Torrentio\n1080p", title: "Film.1080p-X\n👤 3 💾 2 GB"))
        #expect(!few.isCached)
        #expect(!SourceFinder.passes(few, SourceRules(cachedOnly: false, minSeeders: 10), hasDebrid: true))
        #expect(!SourceFinder.passes(few, SourceRules(cachedOnly: true), hasDebrid: true))
        // A bare torrent no account could be asked about stays until Play finds out.
        var bare = few
        bare.url = nil
        bare.infoHash = "abc"
        bare.notChecked = true
        #expect(SourceFinder.passes(bare, SourceRules(cachedOnly: true), hasDebrid: true))
    }

    @Test func mergeKeepsCachedCopy() throws {
        let uncached = try #require(stream(name: "[RD download] Torrentio\n1080p", title: "Film.1080p-X"))
        var cached = try #require(stream(name: "[RD+] Comet", title: "Film.1080p-X"))
        cached.addon = "Comet"
        let merged = SourceFinder.merge([[uncached], [cached]])
        #expect(merged.count == 1)
        #expect(merged.first?.addon == "Comet")
    }

    @Test func errorVideos() throws {
        let denied = try #require(URL(string: "https://torrentio.strem.fun/videos/failed_access_v2.mp4"))
        #expect(ResolveError(errorVideo: denied) == .accessDenied)
        let selfHosted = try #require(URL(string: "https://my.host/videos/downloading_v2.mp4"))
        #expect(ResolveError(errorVideo: selfHosted) == .downloading)
        let file = try #require(URL(string: "https://download.real-debrid.com/d/ABC/videos/Film.mkv"))
        #expect(ResolveError(errorVideo: file) == nil)
    }

    @Test func redaction() {
        let text = "https://torrentio.strem.fun/realdebrid=SECRETKEY|sort=size/resolve/realdebrid/SECRETKEY/abc?apikey=SECRET2"
        let clean = Redact.text(text)
        #expect(!clean.contains("SECRETKEY"))
        #expect(!clean.contains("SECRET2"))
        #expect(Redact.text("Authorization: Bearer abc.def") == "Authorization: Bearer •••")
        #expect(!Redact.text("link=https%3A%2F%2Fx.example%2F%3Fapikey%3DSECRET3%26y%3D1").contains("SECRET3"))
    }

    @Test func sizesWithCommasAndBinaryUnits() {
        #expect(StremioStreams.RawStream.bytes("1,234.56 MB") == 1234.56 * 1024 * 1024)
        #expect(StremioStreams.RawStream.bytes("1,5 GB") == 1.5 * 1024 * 1024 * 1024)
        #expect(StremioStreams.RawStream.bytes("1,234 MB") == 1234 * 1024 * 1024)
        #expect(StremioStreams.RawStream.bytes("1.4 GiB") == 1.4 * 1024 * 1024 * 1024)
        #expect(StremioStreams.RawStream.bytes("700MiB") == 700 * 1024 * 1024)
        #expect(StremioStreams.RawStream.bytes("512 B") == 512)
    }

    @Test func languages() {
        #expect(Languages.codes(for: "fre") == ["fr", "fre", "fra"])
        #expect(Languages.matches("de", preferred: "ger"))
        #expect(Languages.codes(for: "dut").contains("nl"))
        #expect(!Languages.searchTerms(for: "may").contains("may"))
        #expect(Languages.searchTerms(for: "ita").contains("italian"))
    }

    @Test func realDebridAccount() throws {
        let json: [String: Any] = ["username": "someone", "type": "premium", "expiration": "2030-01-02T03:04:05.000Z"]
        let info = try DebridAccount.parse(.realdebrid, json)
        #expect(info.username == "someone")
        #expect(info.premium == true)
        #expect(info.expires != nil)
        #expect(DebridAccount.supports(.realdebrid))
        #expect(!DebridAccount.supports(.offcloud))
    }
}

struct ExportTests {
    @Test func calendarFile() {
        let show = MediaItem(id: "tt0903747", kind: .series, name: "Breaking, Bad")
        let episode = Episode(id: "tt0903747:1:1", season: 1, number: 1, title: "Pilot; Part 1",
                              released: Date(timeIntervalSince1970: 1_800_000_000))
        let text = CalendarExport.ics([CalendarEpisode(item: show, episode: episode, date: episode.released!)])
        #expect(text.hasPrefix("BEGIN:VCALENDAR\r\n"))
        #expect(text.contains(#"SUMMARY:Breaking\, Bad S01E01"#))
        #expect(text.contains(#"DESCRIPTION:Pilot\; Part 1"#))
        #expect(text.contains("DTSTART;VALUE=DATE:20270115"))
        #expect(text.hasSuffix("END:VCALENDAR\r\n"))
    }

    @Test func flagsCountAsLanguage() {
        var raw = StremioStreams.RawStream()
        raw.name = "[RD+] Torrentio\n1080p"
        raw.title = "Film.2020.1080p-GRP\n👤 5 💾 2 GB ⚙️ YTS\n🇩🇪 / 🇬🇧"
        raw.url = "https://example.com/x"
        let source = raw.source(index: 0, addon: "Torrentio", addonHost: nil)!
        #expect(source.languages == "🇩🇪 / 🇬🇧")
        #expect(SourcePreferences.mentions(language: "ger", in: source))
        #expect(!SourcePreferences.mentions(language: "fre", in: source))
    }
}

struct MockTests {
    @Test func mockAnswersEverythingTheTourAsks() throws {
        let catalog = MockServer.answer(for: URL(string: "https://cinemeta-catalogs.strem.io/top/catalog/movie/top.json")!)
        #expect(catalog.0 == 200)
        let metas = try #require((try JSONSerialization.jsonObject(with: catalog.2) as? [String: Any])?["metas"] as? [[String: Any]])
        #expect(metas.count == 12)
        let streams = MockServer.answer(for: URL(string: "https://torrentio.strem.fun/stream/movie/tt9900001.json")!)
        #expect(String(data: streams.2, encoding: .utf8)?.contains("2160p") == true)
        let series = MockServer.answer(for: URL(string: "https://v3-cinemeta.strem.io/meta/series/tt0903747.json")!)
        #expect(String(data: series.2, encoding: .utf8)?.contains("videos") == true)
    }
}

struct WireFormatTests {
    private struct Numbered: Decodable {
        let value: Int?
        enum CodingKeys: String, CodingKey { case value }
        init(from decoder: Decoder) throws {
            value = try decoder.container(keyedBy: CodingKeys.self).flexInt(.value)
        }
    }

    private func number(_ json: String) throws -> Int? {
        try JSONDecoder().decode(Numbered.self, from: Data(json.utf8)).value
    }

    /// An addon's season or episode number may arrive as text, a float, or a value no Int can
    /// hold; the last must be dropped, not stop the app.
    @Test func flexibleNumbers() throws {
        #expect(try number(#"{"value": 3}"#) == 3)
        #expect(try number(#"{"value": "4"}"#) == 4)
        #expect(try number(#"{"value": 5.0}"#) == 5)
        #expect(try number(#"{"value": 1e300}"#) == nil)
        #expect(try number(#"{}"#) == nil)
    }

    @Test func traktStampsWithAndWithoutMilliseconds() throws {
        let precise = try #require(ISO8601DateFormatter.traktDate("2015-01-25T22:01:32.000Z"))
        let whole = try #require(ISO8601DateFormatter.traktDate("2015-01-25T22:01:32Z"))
        #expect(precise == whole)
        #expect(ISO8601DateFormatter.traktDate("yesterday") == nil)
    }
}
