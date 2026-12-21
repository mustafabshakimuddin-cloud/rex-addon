package community.reel.core

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.io.IOException
import java.time.Instant

/** Anime list accounts (AniList, Kitsu): sign-in, the list, and changes sent back (queued when they can't be). */
class TrackerStoreTests {
    private class FakeAccount(override val tracker: Tracker = Tracker.ANILIST) : TrackerAccount {
        var list = mutableListOf<TrackerEntry>()
        val saved = mutableListOf<TrackerChange>()
        var failure: Exception? = null
        var refreshed = 0
        val tokensUsed = mutableListOf<String>()
        /** Runs once during the next save, to change things while it's on its way. */
        var duringSave: (() -> Unit)? = null
        override suspend fun viewer(token: String) = TrackerViewer(7, "Ren", null)
        override suspend fun list(token: String, userID: Int): List<TrackerEntry> { tokensUsed += token; failure?.let { throw it }; return list }
        override suspend fun save(token: String, userID: Int, mediaID: Int, status: String?, progress: Int?, score: Int?) {
            failure?.let { throw it }
            duringSave?.let { duringSave = null; it() }
            saved += TrackerChange(mediaID, status, progress, score)
        }
        override suspend fun refresh(token: TrackerToken): TrackerToken {
            refreshed += 1
            return TrackerToken("FRESH", now().plusSeconds(2_592_000), "R2")
        }
    }

    private lateinit var account: FakeAccount
    private lateinit var store: TrackerStore
    private lateinit var library: Library

    @Before fun setUp() {
        freshPlatform()
        // Changes are sent by the test itself, not by a background launch.
        Platform.scope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.Unconfined)
        AnimeMappingStore.current = AnimeMappingIndex(listOf(
            AnimeMappingEntry(anilistID = 104578, kitsuID = 41982, imdbIDs = listOf("tt2560140"), tvdbSeason = 3, tvdbEpisodeOffset = 12, type = "TV"),
            AnimeMappingEntry(anilistID = 154587, kitsuID = 46474, type = "TV"),
        ))
        account = FakeAccount()
        store = TrackerStore(account)
        library = Library(File(Platform.folder, "library.json"))
        store.attach(library)
    }

    private fun anime(id: Int, episodes: Int = 12, status: String = "FINISHED") =
        MediaItem("anilist:$id", MediaKind.SERIES, "A$id", anime = AnimeInfo(anilistID = id, episodes = episodes, status = status))

    private fun entry(id: Int, status: String, progress: Int = 0) = TrackerEntry(id, status, progress, item = anime(id))

    private fun connect(store: TrackerStore = this.store, token: TrackerToken = AniList.token("reel://anilist#access_token=TOKEN&token_type=Bearer&expires_in=31536000")!!) =
        runBlocking { store.connect(token) }

    @Test fun readsTheTokenAniListSendsBack() {
        val at = Instant.parse("2026-11-29T00:00:00Z")
        val token = AniList.token("reel://anilist#access_token=abc.def%3D&token_type=Bearer&expires_in=31536000", at)!!
        assertEquals("abc.def=", token.accessToken)
        assertEquals(at.plusSeconds(31_536_000), token.expiresAt)
        assertTrue(token.expiresWithin(400, at))
        assertNull(AniList.token("reel://anilist#error=access_denied"))
    }

    @Test fun connectingReadsTheListAndListsWhatsInProgress() {
        account.list = mutableListOf(entry(1, "CURRENT", 3), entry(2, "PLANNING"), entry(3, "COMPLETED", 12), entry(4, "PAUSED", 1))
        connect()
        assertTrue(store.isConnected)
        assertEquals("Ren", store.viewer?.name)
        assertEquals(4, store.entries.size)
        // Watching and paused titles join My List; Planning and Completed stay on AniList's shelves.
        assertEquals(setOf("anilist:1", "anilist:4"), library.watchlist.map { it.id }.toSet())
        // Importing doesn't echo back to AniList.
        assertTrue(account.saved.isEmpty())
    }

    @Test fun finishingAnEpisodeMovesProgressForwardOnly() {
        account.list = mutableListOf(entry(1, "CURRENT", 3))
        connect()
        val show = anime(1)
        library.markWatched(PlaybackTarget(show, Episode("anilist:1:4", 1, 4, "E4")))
        assertEquals(listOf(TrackerChange(1, "CURRENT", 4)), account.saved)
        // An earlier episode doesn't move it back.
        library.markWatched(PlaybackTarget(show, Episode("anilist:1:2", 1, 2, "E2")))
        assertEquals(1, account.saved.size)
        assertEquals(4, store.entries[1]?.progress)
    }

    @Test fun anEpisodeWatchedWhileTheLastOneIsSentIsntLost() {
        account.list = mutableListOf(entry(1, "CURRENT", 1))
        connect()
        val show = anime(1)
        account.duringSave = { library.markWatched(PlaybackTarget(show, Episode("anilist:1:3", 1, 3, "E3"))) }
        library.markWatched(PlaybackTarget(show, Episode("anilist:1:2", 1, 2, "E2")))
        runBlocking { store.flush() }
        assertEquals(3, account.saved.last().progress)
        assertTrue(store.pending.isEmpty())
    }

    @Test fun aSyncThatEndsAfterAProfileSwitchLeavesTheNewProfileAlone() {
        connect()
        // A change waits offline, then goes at the next sync; the profile changes while it's sent.
        account.failure = IOException("offline", java.net.UnknownHostException())
        store.rate(anime(3), 8)
        account.failure = null
        account.list = mutableListOf(entry(9, "CURRENT", 2))
        account.duringSave = { store.switchProfile(Profile("p2", "Other", "star")) }
        runBlocking { store.sync() }
        assertFalse(store.isConnected)
        assertTrue(store.entries.isEmpty())
        assertTrue(store.pending.isEmpty())
        assertFalse(store.isSyncing)
    }

    @Test fun theLastEpisodeOfAFinishedShowCompletesIt() {
        connect()
        library.markWatched(PlaybackTarget(anime(5, episodes = 2), Episode("anilist:5:2", 1, 2, "E2")))
        assertEquals(TrackerChange(5, "COMPLETED", 2), account.saved.last())
        // A show still airing stays Watching.
        library.markWatched(PlaybackTarget(anime(6, episodes = 2, status = "RELEASING"), Episode("anilist:6:2", 1, 2, "E2")))
        assertEquals(TrackerChange(6, "CURRENT", 2), account.saved.last())
    }

    @Test fun cinemetaEpisodesReachTheirAniListEntry() {
        connect()
        // S03E13 on Cinemeta is episode 1 of Season 3 Part 2 on AniList.
        library.markWatched(PlaybackTarget(MediaItem("tt2560140", MediaKind.SERIES, "AoT"), Episode("tt2560140:3:13", 3, 13, "E")))
        assertEquals(TrackerChange(104578, "CURRENT", 1), account.saved.last())
    }

    @Test fun listingAddsPlanningUnlessItsThere() {
        account.list = mutableListOf(entry(1, "CURRENT", 3))
        connect()
        library.toggleWatchlist(anime(9))
        assertEquals(TrackerChange(9, "PLANNING"), account.saved.last())
        val before = account.saved.size
        library.toggleWatchlist(anime(1))
        library.toggleWatchlist(anime(1))
        assertEquals(before, account.saved.size)
    }

    @Test fun offlineChangesWaitAndAreSentLater() = runBlocking {
        connect()
        account.failure = IOException("offline", java.net.UnknownHostException())
        library.markWatched(PlaybackTarget(anime(1), Episode("anilist:1:1", 1, 1, "E1")))
        library.markWatched(PlaybackTarget(anime(1), Episode("anilist:1:2", 1, 2, "E2")))
        assertTrue(account.saved.isEmpty())
        // Two changes to one title are one change.
        assertEquals(listOf(TrackerChange(1, "CURRENT", 2)), store.pending)
        // They survive a restart.
        assertEquals(1, TrackerStore(account).pending.size)
        account.failure = null
        store.sync()
        assertEquals(listOf(TrackerChange(1, "CURRENT", 2)), account.saved)
        assertTrue(store.pending.isEmpty())
    }

    @Test fun aRefusedTokenSignsOut() = runBlocking {
        connect()
        account.failure = TrackerSignedOut(Tracker.ANILIST)
        store.sync()
        assertFalse(store.isConnected)
        assertEquals(TrackerSignedOut(Tracker.ANILIST).message, store.syncError)
    }

    @Test fun scoresAreSentOutOfAHundred() {
        connect()
        store.rate(anime(3), 8)
        assertEquals(TrackerChange(3, score = 80), account.saved.last())
    }

    @Test fun shelvesFollowAniListAndTheContentRules() {
        ContentBlocklist.current = ContentBlocklist()
        val ecchi = TrackerEntry(8, "CURRENT", item = MediaItem("anilist:8", MediaKind.SERIES, "E",
            anime = AnimeInfo(anilistID = 8, labels = ContentLabels(anilistGenres = listOf("Ecchi")))))
        account.list = mutableListOf(entry(1, "CURRENT"), entry(2, "PLANNING"), entry(3, "COMPLETED"), entry(4, "PAUSED"), entry(5, "DROPPED"), ecchi)
        connect()
        val shelves = store.shelves(library)
        assertEquals(listOf("anilist:1"), shelves.watching.map { it.id })
        assertEquals(listOf("anilist:2"), shelves.planning.map { it.id })
        assertEquals(listOf("anilist:3"), shelves.completed.map { it.id })
        assertEquals(listOf("anilist:4"), shelves.paused.map { it.id })
        assertEquals(listOf("anilist:5"), shelves.dropped.map { it.id })
    }

    @Test fun eachProfileHasItsOwnAccount() {
        connect()
        store.switchProfile(Profile("p2", "Other", "star"))
        assertFalse(store.isConnected)
        store.switchProfile(Profile.default)
        assertTrue(store.isConnected)
    }

    @Test fun readsAniListsListAnswer() {
        val json = parseJson("""{"data":{"MediaListCollection":{"lists":[
          {"entries":[{"mediaId":154587,"status":"CURRENT","progress":5,"score":90,"media":{"id":154587,"format":"TV","title":{"romaji":"Sousou no Frieren"},"genres":["Adventure"],"isAdult":false}}]},
          {"entries":[{"mediaId":21,"status":"PLANNING","progress":0,"score":0,"media":{"id":21,"format":"TV","title":{"romaji":"One Piece"},"genres":["Action"],"isAdult":false}}]}]}}}""")!!
        val entries = AniList.entries(json)
        assertEquals(listOf(154587, 21), entries.map { it.mediaID })
        assertEquals(90, entries[0].score)
        assertEquals("anilist:154587", entries[0].item.id)
    }
    // Kitsu: the same store, keyed by Kitsu's ids.

    private fun kitsuStore(): Pair<TrackerStore, FakeAccount> {
        val kitsu = FakeAccount(Tracker.KITSU)
        val kitsuStore = TrackerStore(kitsu)
        kitsuStore.attach(library)
        return kitsuStore to kitsu
    }

    @Test fun kitsuGetsItsOwnIdsForEveryTitle() {
        val (kitsuStore, kitsu) = kitsuStore()
        connect()
        connect(kitsuStore, TrackerToken("K", now().plusSeconds(2_592_000), "R"))
        // An AniList title, through the mapping; a Cinemeta episode, through the episode table.
        library.markWatched(PlaybackTarget(anime(154587, episodes = 28), Episode("anilist:154587:3", 1, 3, "E3")))
        library.markWatched(PlaybackTarget(MediaItem("tt2560140", MediaKind.SERIES, "AoT"), Episode("tt2560140:3:13", 3, 13, "E")))
        assertEquals(listOf(TrackerChange(46474, "CURRENT", 3), TrackerChange(41982, "CURRENT", 1)), kitsu.saved)
        // Both services hear the same episodes, each in its own ids.
        assertEquals(listOf(TrackerChange(154587, "CURRENT", 3), TrackerChange(104578, "CURRENT", 1)), account.saved)
    }

    @Test fun kitsuTokensAreRefreshedBeforeTheyEnd() = runBlocking {
        val (kitsuStore, kitsu) = kitsuStore()
        connect(kitsuStore, TrackerToken("OLD", now().plusSeconds(3_600), "R"))
        assertEquals(1, kitsu.refreshed)
        assertEquals(listOf("FRESH"), kitsu.tokensUsed)
        assertEquals("FRESH", kitsuStore.token?.accessToken)
        // A fresh one is used as it is.
        kitsuStore.sync()
        assertEquals(1, kitsu.refreshed)
    }

    @Test fun titlesWithNoKitsuIdAreLeftAlone() {
        val (kitsuStore, kitsu) = kitsuStore()
        connect(kitsuStore, TrackerToken("K", now().plusSeconds(2_592_000), "R"))
        library.markWatched(PlaybackTarget(anime(999), Episode("anilist:999:1", 1, 1, "E1")))
        assertTrue(kitsu.saved.isEmpty())
        assertFalse(kitsuStore.canTrack(anime(999)))
    }
}
