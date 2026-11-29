package community.reel.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId

/** Anime Mode: anime-only lists, the kids rule for anime, Library's shelves, the timetable and Home. */
class AnimeModeTests {
    @Before fun setUp() {
        freshPlatform()
        ContentBlocklist.current = ContentBlocklist()
        AnimeMappingStore.current = AnimeMappingIndex(listOf(AnimeMappingEntry(anilistID = 21, imdbIDs = listOf("tt0388629"))))
    }

    private fun library() = Library(File(Platform.folder, "library.json"))

    private fun anime(id: Int, episodes: Int? = 12, status: String = "FINISHED", tags: List<String> = emptyList(), film: Boolean = false) =
        MediaItem("anilist:$id", if (film) MediaKind.MOVIE else MediaKind.SERIES, "A$id",
            anime = AnimeInfo(anilistID = id, episodes = episodes, status = status, format = if (film) "MOVIE" else "TV",
                labels = ContentLabels(anilistGenres = listOf("Action"), anilistTags = tags.map { RankedTag(it, 80) })))

    @Test fun animeModeListsHoldAnimeOnly() {
        val library = library()
        val row = listOf(
            MediaItem("tt0111161", MediaKind.MOVIE, "Film", genres = listOf("Drama")),
            MediaItem("tt0388629", MediaKind.SERIES, "One Piece", genres = listOf("Animation")),   // known to the mapping
            anime(5),
        )
        assertEquals(3, library.shown(row, false).size)
        library.animeOnly = true
        assertEquals(listOf("tt0388629", "anilist:5"), library.shown(row, false).map { it.id })
    }

    @Test fun kidsSeeAniListTitlesTaggedKidsOnly() {
        val library = library()
        library.kidsOnly = true
        val row = listOf(anime(1, tags = listOf("Kids")), anime(2, tags = listOf("Shounen")),
            MediaItem("tt0388629", MediaKind.SERIES, "One Piece", genres = listOf("Animation")))
        assertEquals(listOf("anilist:1", "tt0388629"), library.shown(row, false).map { it.id })
    }

    @Test fun libraryShelvesFollowLocalProgress() {
        val library = library()
        val planned = anime(10)
        val watching = anime(11, episodes = 2)
        val done = anime(12, episodes = 2)
        val airing = anime(13, episodes = 2, status = "RELEASING")
        val film = anime(14, film = true)
        val notAnime = MediaItem("tt0111161", MediaKind.MOVIE, "Film")
        for (item in listOf(planned, watching, done, airing, film, notAnime)) library.toggleWatchlist(item)
        fun ep(item: MediaItem, n: Int) = Episode("anilist:${item.anime!!.anilistID}:$n", 1, n, "E$n")
        library.markWatched(PlaybackTarget(watching, ep(watching, 1)))
        library.markWatched(PlaybackTarget(done, ep(done, 1)))
        library.markWatched(PlaybackTarget(done, ep(done, 2)))
        // Every episode so far of a show still airing is still Watching.
        library.markWatched(PlaybackTarget(airing, ep(airing, 1)))
        library.markWatched(PlaybackTarget(airing, ep(airing, 2)))
        library.markWatched(PlaybackTarget(film))
        val shelves = library.animeShelves()
        assertEquals(setOf("anilist:11", "anilist:13"), shelves.watching.map { it.id }.toSet())
        assertEquals(listOf("anilist:10"), shelves.planning.map { it.id })
        assertEquals(setOf("anilist:12", "anilist:14"), shelves.completed.map { it.id }.toSet())
    }

    @Test fun shelvesFollowTheContentRules() {
        val library = library()
        val nsfw = MediaItem("anilist:20", MediaKind.SERIES, "Risqué",
            anime = AnimeInfo(anilistID = 20, labels = ContentLabels(anilistGenres = listOf("Ecchi"))))
        library.toggleWatchlist(nsfw)
        assertTrue(library.animeShelves().planning.isEmpty())
        library.contentFilter = ContentFilter(blockNSFW = false)
        assertEquals(listOf("anilist:20"), library.animeShelves().planning.map { it.id })
    }

    private fun airing(id: Int, episode: Int, at: String) = AniList.Airing(anime(id), episode, Instant.parse(at))

    @Test fun timetableGroupsByLocalDay() {
        val tokyo = ZoneId.of("Asia/Tokyo")
        val entries = listOf(
            airing(1, 5, "2026-11-29T16:00:00Z"),   // 30 Nov 01:00 in Tokyo
            airing(2, 3, "2026-11-29T10:00:00Z"),   // 29 Nov 19:00
            airing(3, 8, "2026-11-29T09:00:00Z"),   // 29 Nov 18:00
            airing(3, 8, "2026-11-29T09:00:00Z"),   // listed twice by a paging overlap
        )
        val days = AiringTimetable.days(entries, tokyo)
        assertEquals(listOf(LocalDate.of(2026, 11, 29), LocalDate.of(2026, 11, 30)), days.map { it.date })
        assertEquals(listOf("anilist:3", "anilist:2"), days[0].entries.map { it.item.id })
        // My List only.
        assertEquals(listOf("anilist:1"), AiringTimetable.days(entries, tokyo, only = setOf(1)).flatMap { it.entries }.map { it.item.id })
    }

    @Test fun countdowns() {
        val now = Instant.parse("2026-11-29T12:00:00Z")
        assertEquals(AiringTimetable.Countdown(2, 4, 30), AiringTimetable.countdown(now, Instant.parse("2026-12-01T16:30:00Z")))
        assertEquals(AiringTimetable.Countdown(0, 0, 1), AiringTimetable.countdown(now, now.plusSeconds(20)))
        assertTrue(AiringTimetable.countdown(now, now.minusSeconds(60)).hasAired)
        val (start, end) = AiringTimetable.week(now, ZoneId.of("UTC"))
        assertEquals(Instant.parse("2026-11-29T00:00:00Z"), start)
        assertEquals(Instant.parse("2026-12-06T00:00:00Z"), end)
    }

    @Test fun animeHomeKeepsItsOwnLayout() {
        val settings = AppSettings()
        assertEquals(AnimeHomeSection.entries.toList(), settings.visibleAnimeHomeSections)
        settings.animeHomeHidden = setOf(AnimeHomeSection.FILMS)
        assertFalse(AnimeHomeSection.FILMS in AppSettings().visibleAnimeHomeSections)
        // The normal Home is untouched.
        assertTrue(HomeSection.POPULAR_MOVIES in AppSettings().visibleHomeSections)
        val fall = Instant.parse("2026-11-29T00:00:00Z")
        assertEquals(AnimeQuery(AniList.Sort.POPULARITY, AniList.Season.WINTER, 2027), AnimeHomeSection.NEXT_SEASON.query(fall))
    }

    @Test fun profilesStartOutsideAnimeMode() {
        assertFalse(Profile("a", "A", "star").animeMode)
        assertFalse(ReelJson.decodeFromString<List<Profile>>("""[{"id":"a","name":"A","symbol":"star"}]""").single().animeMode)
    }
}
