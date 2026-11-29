package community.reel.core

import community.reel.core.AnimeRelease.Audio
import community.reel.core.AnimeRelease.Source
import org.junit.Assert.assertEquals
import org.junit.Test

/** Real release and file names from Torrentio's anime trackers (2026-11-29). */
class AnimeReleaseTests {
    private data class Row(
        val release: String, val file: String?,
        val group: String?, val batch: Boolean, val audio: Audio?, val source: Source?,
        val season: Int?, val episode: Int?, val crc: String? = null, val version: Int? = null, val multiSubs: Boolean = false,
    )

    private val rows = listOf(
        Row("[SubsPlease] Sousou no Frieren - 05 (1080p) [8E3F8FA5].mkv", "[SubsPlease] Sousou no Frieren - 05 (1080p) [8E3F8FA5].mkv",
            "SubsPlease", false, null, null, null, 5, crc = "8E3F8FA5"),
        Row("[SubsPlease] Sousou no Frieren (01-28) (1080p) [V2] [Batch]", "[SubsPlease] Sousou no Frieren - 05v3 (1080p) [DF23F017].mkv",
            "SubsPlease", true, null, null, null, 5, crc = "DF23F017", version = 3),
        Row("[Erai-raws] Sousou no Frieren - 01 ~ 28 [1080p][HEVC][BATCH][Multiple Subtitle] [ENG][POR-BR]", "[Erai-raws] Sousou no Frieren - 05 [1080p][HEVC][A6B51C71].mkv",
            "Erai-raws", true, null, null, null, 5, crc = "A6B51C71", multiSubs = true),
        Row("[Salieri] Frieren - Beyond Journey's End S1 - BD (1080p) (HDR) [Dual Audio]", "[Salieri] Frieren - Beyond Journey's End - 05 (1080p) (HDR) [Dual Audio].mkv",
            "Salieri", true, Audio.DUAL, Source.BD, null, 5),
        Row("Frieren Beyond Journeys End S01 Season 1 1080p CR WEBRip Dual Audio 10bits x265-Rapta", "Frieren - Beyond Journey's End - S01E05.mkv",
            null, true, Audio.DUAL, Source.WEB, 1, 5),
        Row("[ToonsHub] Frieren: Beyond Journey's End S01 E01-E14 2160p B-Global WEB-DL x264 (Multi-Subs) [Batch - Part 1]", "Frieren- Beyond Journey's End E5 Phantoms of the Dead 2160p B-Global WEB-DL x264 [Japanese] (AAC 2.0",
            "ToonsHub", true, null, Source.WEB, null, 5, multiSubs = true),
        Row("[wham] Sousou no Frieren | Frieren: Beyond Journey's End - S01 (BD 1080p AV1 Opus AAC Dual Audio)", "[wham] Sousou no Frieren - 05 (BD 1080p AV1 Opus AAC Dual Audio).mkv",
            "wham", true, Audio.DUAL, Source.BD, null, 5),
        Row("Sousou no Frieren - Beyond Journeys End S1 Ger Dub (1080p) HDR", "Sousou no Frieren HDR - 05.mkv",
            null, true, Audio.DUB, null, null, 5),
        Row("Frieren Beyond Journeys End S01E05 Phantoms of the Dead 1080p AMZN WEB-DL DDP2.0 H 264-VARYG (Sousou no Friere", "Frieren.Beyond.Journeys.End.S01E05.Phantoms.of.the.Dead.1080p.AMZN.WEB-DL.DDP2.0.H.264-VARYG.mkv",
            null, false, null, Source.WEB, 1, 5),
        Row("[DB] Sousou no Frieren | Frieren: Beyond Journey's End [Dual Audio 10bit 1080p][HEVC-x265]", "[DB]Sousou no Frieren_-_05_(Dual Audio_10bit_1080p_x265).mkv",
            "DB", false, Audio.DUAL, null, null, 5),
        Row("[Anitsu] Sousou no Frieren (Frieren: Beyond Journey's End) S01 [BD 1080p x265 Opus] [DUAL JAP PT-BR] [SUB PT-B", "[Anitsu] Sousou no Frieren - S01E05 [BD 1080p x265 Opus] [DUAL][B337993D].mkv",
            "Anitsu", true, Audio.DUAL, Source.BD, 1, 5, crc = "B337993D"),
        Row("[Trix] Shingeki no Kyojin (S01-04 + OVAs) (COMPLETE) [Dual Audio] (BD 1080p AV1 Opus)", "[Trix] Shingeki no Kyojin S03E13 (50) (BD 1080p AV1) [2F5039B9].mkv",
            "Trix", true, Audio.DUAL, Source.BD, 3, 13, crc = "2F5039B9"),
        Row("[EMBER] Shingeki no Kyojin (2013-2021) (Season 1+2+3+4 {Part 1}) [BDRip] [1080p Dual Audio HEVC 10 bits]", "S03E13- The Town Where Everything Began [3B28B611].mkv",
            "EMBER", true, Audio.DUAL, Source.BD, 3, 13, crc = "3B28B611"),
        Row("[Anime Time] Attack On Titan (Complete Collection) (S01-S04+OVA+Movies+Junior High) [BD] [Dual Audio][1080p]", "[Anime Time] Attack on Titan - 50.mkv",
            "Anime Time", true, Audio.DUAL, Source.BD, null, 50),
        Row("[MTBB] Shingeki no Kyojin S3 (BD 1080p) | Attack on Titan S3", "[MTBB] Shingeki no Kyojin - 50 (BD 1080p) [D06C5D57].mkv",
            "MTBB", true, null, Source.BD, null, 50, crc = "D06C5D57"),
        Row("[LostYears] Attack on Titan S03E13 (50) (WEB 1080p Hi10 AAC) [Dual Audio] (Shingeki no Kyojin)", "[LostYears] Attack on Titan S03E13 (50) (WEB 1080p Hi10 AAC) .[16305B3D].mkv",
            "LostYears", false, Audio.DUAL, Source.WEB, 3, 13, crc = "16305B3D"),
        Row("Attack.on.Titan.S03.Bluray.REMUX.1080p.TRUHD.51.AC351.TRUHD20.AC320.Eng+Jap.EngSubs", "Attack on Titan S03E13 2019 Bluray 1080p TRUEHD 5.1 Hybrid-REMUX Dual Audio -ZR-.mkv",
            null, true, Audio.DUAL, Source.BD, 3, 13),
        Row("Shingeki no Kyojin S3 - 50 [1080p]", "[HorribleSubs] Shingeki no Kyojin S3 - 50 [1080p].mkv",
            "HorribleSubs", false, null, null, 3, 50),
        Row("[anime4life.] Attack on Titan Complete Series + Specials BD_1080p Dolby TrueHD Dual Audio", "Attack On Titan 50.mkv",
            "anime4life.", true, Audio.DUAL, Source.BD, null, 50),
        Row("[SCY] Attack on Titan 01-59 (seasons 1-3) (BD 1080p Hi10 FLAC) [Dual-Audio][Unofficial Batch]", "[SCY] Attack on Titan Season 3 - 13 (BD 1080p Hi10 FLAC) [F304CA70].mkv",
            "SCY", true, Audio.DUAL, Source.BD, 3, 13, crc = "F304CA70"),
        Row("[GbR] Sousou no Frieren - 05 [2160p H.265].mkv", "[GbR] Sousou no Frieren - 05 [2160p H.265].mkv",
            "GbR", false, null, null, null, 5),
    )

    @Test fun realReleaseNames() {
        val problems = mutableListOf<String>()
        fun assertEquals(label: String, expected: Any?, actual: Any?) { if (expected != actual) problems += "$label: expected $expected, got $actual" }
        for ((index, row) in rows.withIndex()) {
            val parsed = AnimeRelease.parse(row.release, row.file)
            val label = "row $index: ${row.release.take(50)}"
            assertEquals("$label group", row.group, parsed.group)
            assertEquals("$label batch", row.batch, parsed.isBatch)
            assertEquals("$label audio", row.audio, parsed.audio)
            assertEquals("$label source", row.source, parsed.source)
            assertEquals("$label season", row.season, parsed.season)
            assertEquals("$label episode", row.episode, parsed.episode)
            assertEquals("$label crc", row.crc, parsed.crc)
            assertEquals("$label version", row.version, parsed.version)
            assertEquals("$label multi-subs", row.multiSubs, parsed.multiSubs)
        }
        org.junit.Assert.assertTrue(problems.joinToString("\n"), problems.isEmpty())
    }

    @Test fun yearRangesAndBitDepthsAreNotEpisodeRanges() {
        assertEquals(false, AnimeRelease.isBatch("[Group] Movie (2013-2021 Edition) 1080p 10-bit"))
        assertEquals(false, AnimeRelease.isBatch("[Group] Show - 12 (1080p) [ABCDEF12]"))
    }

    @Test fun fromAStreamSource() {
        val source = StreamSource("1", "Torrentio", quality = "1080p", release = "[SubsPlease] Sousou no Frieren (01-28) (1080p) [Batch]",
            file = "[SubsPlease] Sousou no Frieren - 05 (1080p) [8E3F8FA5].mkv")
        assertEquals("SubsPlease", source.animeRelease.group)
        assertEquals(true, source.animeRelease.isBatch)
        assertEquals(5, source.animeRelease.episode)
    }
}
