import Foundation
import Testing
@testable import Reel

/// Real release and file names from Torrentio's anime trackers (2026-11-29). The same rows as the
/// Android tests, so both apps read a name alike.
struct AnimeReleaseTests {
    private struct Row {
        var release: String, file: String?
        var group: String?, batch: Bool, audio: AnimeRelease.Audio?, source: AnimeRelease.Source?
        var season: Int?, episode: Int?, crc: String?, version: Int?, multiSubs: Bool
        init(_ release: String, _ file: String?, group: String?, batch: Bool, audio: AnimeRelease.Audio?, source: AnimeRelease.Source?,
             season: Int?, episode: Int?, crc: String?, version: Int?, multiSubs: Bool) {
            self.release = release; self.file = file; self.group = group; self.batch = batch; self.audio = audio
            self.source = source; self.season = season; self.episode = episode; self.crc = crc; self.version = version
            self.multiSubs = multiSubs
        }
    }

    private let rows: [Row] = [
        Row("[SubsPlease] Sousou no Frieren - 05 (1080p) [8E3F8FA5].mkv", "[SubsPlease] Sousou no Frieren - 05 (1080p) [8E3F8FA5].mkv",
            group: "SubsPlease", batch: false, audio: nil, source: nil, season: nil, episode: 5, crc: "8E3F8FA5", version: nil, multiSubs: false),
        Row("[SubsPlease] Sousou no Frieren (01-28) (1080p) [V2] [Batch]", "[SubsPlease] Sousou no Frieren - 05v3 (1080p) [DF23F017].mkv",
            group: "SubsPlease", batch: true, audio: nil, source: nil, season: nil, episode: 5, crc: "DF23F017", version: 3, multiSubs: false),
        Row("[Erai-raws] Sousou no Frieren - 01 ~ 28 [1080p][HEVC][BATCH][Multiple Subtitle] [ENG][POR-BR]", "[Erai-raws] Sousou no Frieren - 05 [1080p][HEVC][A6B51C71].mkv",
            group: "Erai-raws", batch: true, audio: nil, source: nil, season: nil, episode: 5, crc: "A6B51C71", version: nil, multiSubs: true),
        Row("[Salieri] Frieren - Beyond Journey's End S1 - BD (1080p) (HDR) [Dual Audio]", "[Salieri] Frieren - Beyond Journey's End - 05 (1080p) (HDR) [Dual Audio].mkv",
            group: "Salieri", batch: true, audio: .dual, source: .bd, season: nil, episode: 5, crc: nil, version: nil, multiSubs: false),
        Row("Frieren Beyond Journeys End S01 Season 1 1080p CR WEBRip Dual Audio 10bits x265-Rapta", "Frieren - Beyond Journey's End - S01E05.mkv",
            group: nil, batch: true, audio: .dual, source: .web, season: 1, episode: 5, crc: nil, version: nil, multiSubs: false),
        Row("[ToonsHub] Frieren: Beyond Journey's End S01 E01-E14 2160p B-Global WEB-DL x264 (Multi-Subs) [Batch - Part 1]", "Frieren- Beyond Journey's End E5 Phantoms of the Dead 2160p B-Global WEB-DL x264 [Japanese] (AAC 2.0",
            group: "ToonsHub", batch: true, audio: nil, source: .web, season: nil, episode: 5, crc: nil, version: nil, multiSubs: true),
        Row("[wham] Sousou no Frieren | Frieren: Beyond Journey's End - S01 (BD 1080p AV1 Opus AAC Dual Audio)", "[wham] Sousou no Frieren - 05 (BD 1080p AV1 Opus AAC Dual Audio).mkv",
            group: "wham", batch: true, audio: .dual, source: .bd, season: nil, episode: 5, crc: nil, version: nil, multiSubs: false),
        Row("Sousou no Frieren - Beyond Journeys End S1 Ger Dub (1080p) HDR", "Sousou no Frieren HDR - 05.mkv",
            group: nil, batch: true, audio: .dub, source: nil, season: nil, episode: 5, crc: nil, version: nil, multiSubs: false),
        Row("Frieren Beyond Journeys End S01E05 Phantoms of the Dead 1080p AMZN WEB-DL DDP2.0 H 264-VARYG (Sousou no Friere", "Frieren.Beyond.Journeys.End.S01E05.Phantoms.of.the.Dead.1080p.AMZN.WEB-DL.DDP2.0.H.264-VARYG.mkv",
            group: nil, batch: false, audio: nil, source: .web, season: 1, episode: 5, crc: nil, version: nil, multiSubs: false),
        Row("[DB] Sousou no Frieren | Frieren: Beyond Journey's End [Dual Audio 10bit 1080p][HEVC-x265]", "[DB]Sousou no Frieren_-_05_(Dual Audio_10bit_1080p_x265).mkv",
            group: "DB", batch: false, audio: .dual, source: nil, season: nil, episode: 5, crc: nil, version: nil, multiSubs: false),
        Row("[Anitsu] Sousou no Frieren (Frieren: Beyond Journey's End) S01 [BD 1080p x265 Opus] [DUAL JAP PT-BR] [SUB PT-B", "[Anitsu] Sousou no Frieren - S01E05 [BD 1080p x265 Opus] [DUAL][B337993D].mkv",
            group: "Anitsu", batch: true, audio: .dual, source: .bd, season: 1, episode: 5, crc: "B337993D", version: nil, multiSubs: false),
        Row("[Trix] Shingeki no Kyojin (S01-04 + OVAs) (COMPLETE) [Dual Audio] (BD 1080p AV1 Opus)", "[Trix] Shingeki no Kyojin S03E13 (50) (BD 1080p AV1) [2F5039B9].mkv",
            group: "Trix", batch: true, audio: .dual, source: .bd, season: 3, episode: 13, crc: "2F5039B9", version: nil, multiSubs: false),
        Row("[EMBER] Shingeki no Kyojin (2013-2021) (Season 1+2+3+4 {Part 1}) [BDRip] [1080p Dual Audio HEVC 10 bits]", "S03E13- The Town Where Everything Began [3B28B611].mkv",
            group: "EMBER", batch: true, audio: .dual, source: .bd, season: 3, episode: 13, crc: "3B28B611", version: nil, multiSubs: false),
        Row("[Anime Time] Attack On Titan (Complete Collection) (S01-S04+OVA+Movies+Junior High) [BD] [Dual Audio][1080p]", "[Anime Time] Attack on Titan - 50.mkv",
            group: "Anime Time", batch: true, audio: .dual, source: .bd, season: nil, episode: 50, crc: nil, version: nil, multiSubs: false),
        Row("[MTBB] Shingeki no Kyojin S3 (BD 1080p) | Attack on Titan S3", "[MTBB] Shingeki no Kyojin - 50 (BD 1080p) [D06C5D57].mkv",
            group: "MTBB", batch: true, audio: nil, source: .bd, season: nil, episode: 50, crc: "D06C5D57", version: nil, multiSubs: false),
        Row("[LostYears] Attack on Titan S03E13 (50) (WEB 1080p Hi10 AAC) [Dual Audio] (Shingeki no Kyojin)", "[LostYears] Attack on Titan S03E13 (50) (WEB 1080p Hi10 AAC) .[16305B3D].mkv",
            group: "LostYears", batch: false, audio: .dual, source: .web, season: 3, episode: 13, crc: "16305B3D", version: nil, multiSubs: false),
        Row("Attack.on.Titan.S03.Bluray.REMUX.1080p.TRUHD.51.AC351.TRUHD20.AC320.Eng+Jap.EngSubs", "Attack on Titan S03E13 2019 Bluray 1080p TRUEHD 5.1 Hybrid-REMUX Dual Audio -ZR-.mkv",
            group: nil, batch: true, audio: .dual, source: .bd, season: 3, episode: 13, crc: nil, version: nil, multiSubs: false),
        Row("Shingeki no Kyojin S3 - 50 [1080p]", "[HorribleSubs] Shingeki no Kyojin S3 - 50 [1080p].mkv",
            group: "HorribleSubs", batch: false, audio: nil, source: nil, season: 3, episode: 50, crc: nil, version: nil, multiSubs: false),
        Row("[anime4life.] Attack on Titan Complete Series + Specials BD_1080p Dolby TrueHD Dual Audio", "Attack On Titan 50.mkv",
            group: "anime4life.", batch: true, audio: .dual, source: .bd, season: nil, episode: 50, crc: nil, version: nil, multiSubs: false),
        Row("[SCY] Attack on Titan 01-59 (seasons 1-3) (BD 1080p Hi10 FLAC) [Dual-Audio][Unofficial Batch]", "[SCY] Attack on Titan Season 3 - 13 (BD 1080p Hi10 FLAC) [F304CA70].mkv",
            group: "SCY", batch: true, audio: .dual, source: .bd, season: 3, episode: 13, crc: "F304CA70", version: nil, multiSubs: false),
        Row("[GbR] Sousou no Frieren - 05 [2160p H.265].mkv", "[GbR] Sousou no Frieren - 05 [2160p H.265].mkv",
            group: "GbR", batch: false, audio: nil, source: nil, season: nil, episode: 5, crc: nil, version: nil, multiSubs: false),
    ]

    @Test func realReleaseNames() {
        for (index, row) in rows.enumerated() {
            let parsed = AnimeRelease.parse(row.release, file: row.file)
            let label = "row \(index): \(row.release.prefix(50))"
            #expect(parsed.group == row.group, "\(label) group")
            #expect(parsed.isBatch == row.batch, "\(label) batch")
            #expect(parsed.audio == row.audio, "\(label) audio")
            #expect(parsed.source == row.source, "\(label) source")
            #expect(parsed.season == row.season, "\(label) season")
            #expect(parsed.episode == row.episode, "\(label) episode")
            #expect(parsed.crc == row.crc, "\(label) crc")
            #expect(parsed.version == row.version, "\(label) version")
            #expect(parsed.multiSubs == row.multiSubs, "\(label) multi-subs")
        }
    }

    @Test func yearRangesAndBitDepthsAreNotEpisodeRanges() {
        #expect(!AnimeRelease.isBatch("[Group] Movie (2013-2021 Edition) 1080p 10-bit"))
        #expect(!AnimeRelease.isBatch("[Group] Show - 12 (1080p) [ABCDEF12]"))
    }
}
