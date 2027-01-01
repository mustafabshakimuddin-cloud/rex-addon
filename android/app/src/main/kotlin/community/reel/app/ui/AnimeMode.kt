package community.reel.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.rounded.CalendarMonth
import androidx.compose.material.icons.rounded.CropFree
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.WifiOff
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import community.reel.core.AiringTimetable
import community.reel.core.AniList
import community.reel.core.AnimeHomeSection
import community.reel.core.AnimeQuery
import community.reel.core.MediaItem
import community.reel.core.Platform
import community.reel.core.now
import community.reel.core.readable
import kotlinx.coroutines.launch
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

/** How long until an episode airs, in a few characters: "2d 4h", "5h 12m", "12m". */
fun countdownText(at: Instant, from: Instant = now()): String {
    val left = AiringTimetable.countdown(from, at)
    return when {
        left.hasAired -> "Aired".tr()
        left.days > 0 -> "in %1\$dd %2\$dh".tr(left.days.toInt(), left.hours.toInt())
        left.hours > 0 -> "in %1\$dh %2\$dm".tr(left.hours.toInt(), left.minutes.toInt())
        else -> "in %dm".tr(left.minutes.toInt())
    }
}

private val timeFormat = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT)

/** Home in Anime Mode: AniList's lists and your own anime, in the order chosen for it. */
@Composable
fun AnimeHomeScreen() {
    val stores = Env.stores
    val router = Env.router
    val settings = stores.settings.observe()
    val library = stores.library.observe()
    val sections = settings.visibleAnimeHomeSections
    val metrics = CardMetrics.current()
    val list = rememberLazyListState()
    var hero by remember(library.contentFilter) { mutableStateOf<List<MediaItem>>(emptyList()) }
    var heroError by remember { mutableStateOf<String?>(null) }
    var attempt by remember { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(library.contentFilter, attempt, AnimeHomeSection.HERO in sections) {
        if (AnimeHomeSection.HERO !in sections) return@LaunchedEffect
        runCatching { AniList.trending(library.contentFilter).items.filter { it.background != null }.take(6) }
            .onSuccess { hero = it; heroError = null }.onFailure { if (it !is kotlinx.coroutines.CancellationException) heroError = it.readable() }
    }
    ScrollToTop(AppTab.HOME, list)
    val heroFirst = sections.firstOrNull() == AnimeHomeSection.HERO && hero.isNotEmpty()
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val width = maxWidth
        val height = maxHeight
        LazyColumn(state = list, modifier = Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 40.dp), verticalArrangement = Arrangement.spacedBy(30.dp)) {
            if (!heroFirst) item {
                Text("Home".tr(), style = MaterialTheme.typography.displaySmall, fontWeight = FontWeight.Bold,
                    modifier = Modifier.statusBarsPadding().padding(start = 20.dp, top = 8.dp))
            }
            for (section in sections) item(key = "anime|${section.raw}") {
                when (section) {
                    AnimeHomeSection.HERO -> {
                        val items = library.shown(hero, false)
                        if (items.isNotEmpty()) HeroCarousel(items, width, minOf(heroHeight(width), height * 0.66f))
                        else heroError?.let { error -> StateMessage("Offline", error, icon = Icons.Rounded.WifiOff, actionTitle = "Retry") { attempt += 1 } }
                    }
                    AnimeHomeSection.CONTINUE_WATCHING -> {
                        val entries = library.continueWatching.filter { library.isAnimeTitle(it.item) }
                        if (entries.isNotEmpty()) ShelfRow("Continue Watching", entries, key = { it.id }) { entry -> ContinueLink(entry, metrics.landscape) }
                    }
                    AnimeHomeSection.AIRING_TODAY -> AiringTodayRow(metrics.poster)
                    AnimeHomeSection.MY_LIST -> {
                        val items = library.shown(library.watchlist, false)
                        if (items.isNotEmpty()) ShelfRow("My List", items, key = { it.id }) { PosterLink(it, metrics.poster, menu = false) }
                    }
                    else -> section.query()?.let { query -> AnimeShelf(section.title, query) }
                }
            }
            if (sections.isEmpty()) item {
                StateMessage("Home is empty", "Every section is hidden. Choose what Home shows in Settings.", icon = Icons.Rounded.CropFree,
                    actionTitle = "Home Screen Settings") { router.openSettings(SettingsPage.HOME_SCREEN) }
            }
        }
        Row(Modifier.align(Alignment.TopEnd).statusBarsPadding().padding(end = 16.dp, top = 4.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            if (Env.stores.cast != null) CastButton()
            ProfileSwitcher()
            RoundIconButton(Icons.Rounded.Settings, "Settings") { scope.launch { router.openSettings() } }
        }
    }
}

/** Episodes airing today, with the time each airs. */
@Composable
private fun AiringTodayRow(width: Dp) {
    val library = Env.stores.library.observe()
    var entries by remember(library.contentFilter) { mutableStateOf<List<AniList.Airing>>(emptyList()) }
    LaunchedEffect(library.contentFilter) {
        val zone = ZoneId.systemDefault()
        val start = now().atZone(zone).toLocalDate().atStartOfDay(zone).toInstant()
        entries = runCatching { AniList.airing(start, start.plusSeconds(86_400), library.contentFilter).first }.getOrNull().orEmpty()
    }
    val shown = library.shown(entries.map { it.item }, false).map { it.id }.toSet()
    val today = entries.filter { it.item.id in shown }.distinctBy { "${it.item.id}:${it.episode}" }
    if (today.isEmpty()) return
    ShelfRow("Airing Today", today, key = { "${it.item.id}:${it.episode}" }) { entry -> AiringCard(entry, width) }
}

/** A poster with the episode and when it airs underneath. */
@Composable
private fun AiringCard(entry: AniList.Airing, width: Dp) {
    Column(Modifier.width(width), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        PosterLink(entry.item, width)
        Text("Episode %d".tr(entry.episode), style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.SemiBold, maxLines = 1)
        Text(timeFormat.format(entry.airingAt.atZone(ZoneId.systemDefault())) + " · " + countdownText(entry.airingAt),
            style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** Calendar in Anime Mode: a week of episodes from AniList's airing schedule, by day. */
@Composable
fun AiringTimetableScreen() {
    val stores = Env.stores
    val router = Env.router
    val library = stores.library.observe()
    val metrics = CardMetrics.current()
    var mine by remember { mutableStateOf(Platform.defaults.string("timetable.scope") != "all") }
    var entries by remember(library.contentFilter) { mutableStateOf<List<AniList.Airing>?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var attempt by remember { mutableIntStateOf(0) }
    val list = rememberLazyListState()
    ScrollToTop(AppTab.CALENDAR, list)
    LaunchedEffect(library.contentFilter, attempt) {
        error = null
        val (start, end) = AiringTimetable.week()
        try {
            val all = mutableListOf<AniList.Airing>()
            var page = 1
            // A week is a few hundred episodes; ten pages is plenty and stays inside AniList's limit.
            while (page <= 10) {
                val (found, more) = AniList.airing(start, end, library.contentFilter, page)
                all += found
                if (!more) break
                page += 1
            }
            entries = all
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            error = e.readable()
        }
    }
    // Yours: AniList titles in My List or with progress here.
    val yours = (library.watchlist.map { it } + library.progressMap.values.map { it.item })
        .mapNotNull { it.anime?.anilistID ?: it.id.removePrefix("anilist:").toIntOrNull() }.toSet()
    val loaded = entries
    val shown = loaded?.let { all -> library.shown(all.map { it.item }, false).map { it.id }.toSet() } ?: emptySet()
    val days = loaded?.let { all -> AiringTimetable.days(all.filter { it.item.id in shown }, only = if (mine) yours else null) } ?: emptyList()
    Page("Calendar", large = true) {
        LazyColumn(state = list, contentPadding = PaddingValues(vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(18.dp), modifier = Modifier.fillMaxSize()) {
            item {
                SingleChoiceSegmentedButtonRow(Modifier.padding(horizontal = 20.dp).widthIn(max = 360.dp).fillMaxWidth()) {
                    listOf(true to "My Anime", false to "Everything").forEachIndexed { index, (value, title) ->
                        SegmentedButton(mine == value, { mine = value; Platform.defaults.putString("timetable.scope", if (value) "mine" else "all") },
                            SegmentedButtonDefaults.itemShape(index, 2)) { Text(title.tr()) }
                    }
                }
            }
            when {
                error != null && loaded == null -> item {
                    StateMessage("Couldn't load the schedule", error ?: "", icon = Icons.Rounded.WifiOff, actionTitle = "Retry") { attempt += 1 }
                }
                loaded == null -> item { Box(Modifier.fillMaxWidth().padding(top = 60.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = Theme.accent) } }
                days.isEmpty() && mine -> item {
                    StateMessage("Nothing of yours airs this week", "Add anime that's airing to My List, and its episodes appear here.",
                        icon = Icons.Rounded.CalendarMonth, actionTitle = "Show Everything") { mine = false }
                }
                days.isEmpty() -> item { StateMessage("Nothing airs this week", "AniList lists no episodes for the next seven days.", icon = Icons.Rounded.CalendarMonth) }
                else -> for (day in days) {
                    item(key = day.date.toString()) {
                        Text(day.date.format(DateTimeFormatter.ofLocalizedDate(FormatStyle.FULL)), style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.Bold, modifier = Modifier.padding(horizontal = 20.dp))
                    }
                    items(day.entries, key = { "${day.date}|${it.item.id}|${it.episode}" }) { entry ->
                        Row(Modifier.fillMaxWidth().focusCard(RoundedCornerShape(12.dp), { router.push(Route.Title(entry.item)) }).padding(horizontal = 20.dp, vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp)) {
                            Text(timeFormat.format(entry.airingAt.atZone(ZoneId.systemDefault())), style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.SemiBold, modifier = Modifier.width(64.dp))
                            RemoteImage(entry.item.poster, Modifier.width(48.dp).height(68.dp).clip(RoundedCornerShape(8.dp)))
                            Column(Modifier.weight(1f)) {
                                Text(entry.item.name, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                Text("Episode %d".tr(entry.episode) + (entry.item.anime?.episodes?.let { " / $it" } ?: ""),
                                    style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText)
                            }
                            Text(countdownText(entry.airingAt), style = MaterialTheme.typography.bodySmall, color = Theme.accent)
                        }
                    }
                }
            }
        }
    }
}

/** Seasons: one season's anime at a time, stepping back and forward a season. */
@Composable
fun SeasonBrowserScreen() {
    val current = remember { AniList.Season.of() }
    var season by remember { mutableStateOf(current.first) }
    var year by remember { mutableIntStateOf(current.second) }
    PushedPage("Seasons".tr()) {
        AnimeGrid(AnimeQuery(AniList.Sort.POPULARITY, season, year)) {
            item(span = { androidx.compose.foundation.lazy.grid.GridItemSpan(maxLineSpan) }) {
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Row(Modifier.padding(horizontal = 20.dp), verticalAlignment = Alignment.CenterVertically) {
                        RoundIconButton(Icons.AutoMirrored.Rounded.ArrowBack, "Previous Season") {
                            if (season == AniList.Season.WINTER) { season = AniList.Season.FALL; year -= 1 } else season = AniList.Season.entries[season.ordinal - 1]
                        }
                        Spacer(Modifier.width(12.dp))
                        Text(seasonName(season).tr() + " $year", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                        Spacer(Modifier.width(12.dp))
                        RoundIconButton(Icons.AutoMirrored.Rounded.ArrowForward, "Next Season") {
                            if (season == AniList.Season.FALL) { season = AniList.Season.WINTER; year += 1 } else season = AniList.Season.entries[season.ordinal + 1]
                        }
                    }
                    SingleChoiceSegmentedButtonRow(Modifier.padding(horizontal = 20.dp).widthIn(max = 460.dp).fillMaxWidth()) {
                        AniList.Season.entries.forEachIndexed { index, value ->
                            SegmentedButton(season == value, { season = value }, SegmentedButtonDefaults.itemShape(index, 4)) { Text(seasonName(value).tr(), maxLines = 1) }
                        }
                    }
                }
            }
        }
    }
}

fun seasonName(season: AniList.Season): String = season.name.lowercase().replaceFirstChar(Char::uppercase)

/**
 * Library in Anime Mode: Watching, Planning and Completed, from what you've watched here; with
 * AniList connected, its own statuses, Paused and Dropped too.
 */
@Composable
fun AnimeLibraryShelves() {
    val library = Env.stores.library.observe()
    val anilist = Env.stores.anilist.observe()
    val kitsu = Env.stores.kitsu.observe()
    val mal = Env.stores.mal.observe()
    val metrics = CardMetrics.current()
    val tracker = listOf(anilist, mal, kitsu).firstOrNull { it.isConnected }
    val groups = if (tracker != null) {
        val shelves = tracker.shelves(library)
        listOf("Watching" to shelves.watching, "Planning" to shelves.planning, "Paused" to shelves.paused,
            "Completed" to shelves.completed, "Dropped" to shelves.dropped)
    } else {
        val shelves = library.animeShelves()
        listOf("Watching" to shelves.watching, "Planning" to shelves.planning, "Completed" to shelves.completed)
    }
    Column(verticalArrangement = Arrangement.spacedBy(30.dp)) {
        for ((title, items) in groups) {
            if (items.isEmpty()) continue
            ShelfRow(title, items, key = { it.id }, subtitle = "%d titles".tr(items.size)) { PosterLink(it, metrics.poster) }
        }
    }
}
