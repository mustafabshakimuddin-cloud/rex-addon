package community.reel.app.ui

import androidx.compose.foundation.background
import androidx.compose.ui.draw.clip
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridScope
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Inbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import community.reel.core.AnimeQuery
import community.reel.core.MediaItem
import community.reel.core.Platform
import community.reel.core.readable
import kotlinx.coroutines.launch

/** Explore's anime: AniList's lists as shelves, then one per genre. */
@Composable
fun AnimeExploreRows(header: @Composable () -> Unit) {
    val shelves = remember { AnimeQuery.shelves() }
    val list = rememberLazyListState()
    ScrollToTop(AppTab.EXPLORE, list)
    LazyColumn(state = list, contentPadding = PaddingValues(vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(30.dp)) {
        item { header() }
        items(shelves, key = { "anime|${it.first}" }) { (title, query) -> AnimeShelf(title, query) }
    }
}

/** An AniList list as a shelf that fetches its titles the first time it appears. */
@Composable
fun AnimeShelf(title: String, query: AnimeQuery) {
    val stores = Env.stores
    val router = Env.router
    val library = stores.library.observe()
    val settings = stores.settings.observe()
    val metrics = CardMetrics.current()
    var loaded by remember(query, library.contentFilter) { mutableStateOf<List<MediaItem>>(emptyList()) }
    var failed by remember(query) { mutableStateOf(false) }
    var attempt by remember { mutableIntStateOf(0) }
    LaunchedEffect(query, library.contentFilter, attempt) {
        failed = false
        runCatching { query.page(library.contentFilter).items.take(20) }.onSuccess { loaded = it }
            .onFailure { if (it !is kotlinx.coroutines.CancellationException) failed = true }
    }
    val items = library.shown(loaded, settings.hideWatched)
    if (items.isNotEmpty()) {
        ShelfRow(title.tr(), items, key = { it.id }, onSeeAll = { router.push(Route.AnimeGrid(title, query)) }) { PosterLink(it, metrics.poster) }
        return
    }
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        SectionHeader(title.tr(), Modifier.padding(horizontal = 20.dp))
        when {
            failed -> Row(Modifier.padding(horizontal = 20.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("Couldn't load this row.".tr(), style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText)
                TextButton({ attempt += 1 }) { Text("Retry".tr()) }
            }
            loaded.isNotEmpty() -> Text("You've watched everything here.".tr(), style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText,
                modifier = Modifier.padding(horizontal = 20.dp))
            else -> LazyRow(contentPadding = PaddingValues(horizontal = 20.dp), horizontalArrangement = Arrangement.spacedBy(14.dp), userScrollEnabled = false) {
                items(6) { Box(Modifier.width(metrics.poster).height(metrics.poster * 1.5f).clip(RoundedCornerShape(14.dp)).background(Theme.surface)) }
            }
        }
    }
}

/** Explore's Grid layout for anime: one list at a time, narrowed by genre. */
@Composable
fun AnimeExploreGrid(header: @Composable () -> Unit) {
    val lists = remember { AnimeQuery.shelves().take(6) }
    var chosen by remember { mutableIntStateOf(Platform.defaults.int("explore.animeList")?.coerceIn(0, lists.size - 1) ?: 0) }
    var genre by remember { mutableStateOf<String?>(null) }
    var format by remember { mutableStateOf<String?>(null) }
    val query = lists[chosen].second.let { base -> base.copy(genre = genre ?: base.genre, format = format ?: base.format) }
    AnimeGrid(query) {
        item(span = { GridItemSpan(maxLineSpan) }) {
            Column(verticalArrangement = Arrangement.spacedBy(14.dp)) {
                header()
                LazyRow(contentPadding = PaddingValues(horizontal = 20.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    items(lists.indices.toList()) { index ->
                        Chip(lists[index].first.substringBefore(" · ").tr(), selected = chosen == index) {
                            chosen = index; Platform.defaults.putInt("explore.animeList", index)
                        }
                    }
                }
                LazyRow(contentPadding = PaddingValues(horizontal = 20.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    item { Chip("Any Format".tr(), selected = format == null) { format = null } }
                    items(AnimeFormats) { (value, title) -> Chip(title.tr(), selected = format == value) { format = value } }
                }
                LazyRow(contentPadding = PaddingValues(horizontal = 20.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    item { Chip("All".tr(), selected = genre == null) { genre = null } }
                    items(AnimeQuery.genres) { value -> Chip(value.tr(), selected = genre == value) { genre = value } }
                }
            }
        }
    }
}

/** AniList's formats a grid can narrow to, with their names. */
val AnimeFormats = listOf("TV" to "TV", "MOVIE" to "Films", "OVA" to "OVA", "ONA" to "ONA", "SPECIAL" to "Specials")

/** An AniList list as a grid that loads the next page as the last poster appears. */
@Composable
fun AnimeGrid(query: AnimeQuery, header: LazyGridScope.() -> Unit = {}) {
    val stores = Env.stores
    val library = stores.library.observe()
    val settings = stores.settings.observe()
    val metrics = CardMetrics.current()
    val scope = rememberCoroutineScope()
    val items = remember(query, library.contentFilter) { mutableStateListOf<MediaItem>() }
    var page by remember(query, library.contentFilter) { mutableIntStateOf(1) }
    var done by remember(query, library.contentFilter) { mutableStateOf(false) }
    var loading by remember(query, library.contentFilter) { mutableStateOf(false) }
    var error by remember(query, library.contentFilter) { mutableStateOf<String?>(null) }
    val state = rememberLazyGridState()
    suspend fun loadMore() {
        if (loading || done) return
        loading = true
        try {
            val next = query.page(library.contentFilter, page)
            val known = items.map { it.id }.toSet()
            items += next.items.filter { it.id !in known }
            page += 1
            done = !next.hasNext
            error = null
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            error = e.readable()
        } finally {
            loading = false
        }
    }
    LaunchedEffect(query, library.contentFilter) { loadMore() }
    LaunchedEffect(state, query, library.contentFilter) {
        snapshotFlow { state.layoutInfo.visibleItemsInfo.lastOrNull()?.index to state.layoutInfo.totalItemsCount }.collect { (last, total) ->
            if (last != null && total > 0 && last >= total - 4) loadMore()
        }
    }
    val shown = library.shown(items.toList(), settings.hideWatched)
    LazyVerticalGrid(GridCells.Adaptive(metrics.poster), state = state, contentPadding = PaddingValues(vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(22.dp), horizontalArrangement = Arrangement.spacedBy(14.dp), modifier = Modifier.fillMaxSize()) {
        header()
        items(shown, key = { it.id }) { Box(Modifier.padding(horizontal = 6.dp), contentAlignment = Alignment.TopCenter) { PosterLink(it, metrics.poster) } }
        item(span = { GridItemSpan(maxLineSpan) }) {
            val failure = error
            when {
                loading -> Box(Modifier.fillMaxWidth().padding(16.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = Theme.accent) }
                failure != null -> StateMessage("Couldn't load", failure, actionTitle = "Retry") { scope.launch { loadMore() } }
                items.isEmpty() && done -> StateMessage("Nothing here", "This list has no titles right now.", icon = Icons.Rounded.Inbox)
            }
        }
    }
}

/** "See All" from an anime shelf. */
@Composable
fun AnimeGridScreen(route: Route.AnimeGrid) = PushedPage(route.title.tr()) { AnimeGrid(route.query) }
