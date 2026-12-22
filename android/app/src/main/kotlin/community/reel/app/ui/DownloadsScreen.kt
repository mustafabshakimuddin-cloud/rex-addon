package community.reel.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Download
import androidx.compose.material.icons.rounded.HourglassTop
import androidx.compose.material.icons.rounded.Inbox
import androidx.compose.material.icons.rounded.Info
import androidx.compose.material.icons.rounded.Movie
import androidx.compose.material.icons.rounded.MoreHoriz
import androidx.compose.material.icons.rounded.Pause
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.SdStorage
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import community.reel.core.DebridCloud
import community.reel.core.DebridTransfer
import community.reel.core.FetchOrigins
import community.reel.core.DownloadItem
import community.reel.core.PlaybackErrors
import community.reel.core.formatBytes
import kotlinx.coroutines.launch
import java.time.Instant

enum class DownloadFilter(val title: String) { ALL("All"), ACTIVE("Active"), SAVED("Saved"), PROBLEMS("Problems") }

/**
 * Every download in one live list: a summary of what's moving and how much room is left, then each
 * title with its progress, speed and the controls its state allows.
 */
@Composable
fun DownloadsScreen() {
    val stores = Env.stores
    val downloads = stores.downloads.observe()
    val library = stores.library.observe()
    var filter by remember { mutableStateOf(DownloadFilter.ALL) }
    var menu by remember { mutableStateOf(false) }
    var confirmCleanup by remember { mutableStateOf(false) }
    val shown = when (filter) {
        DownloadFilter.ALL -> downloads.ordered
        DownloadFilter.ACTIVE -> downloads.ordered.filter { it.state == DownloadItem.State.Downloading || it.state == DownloadItem.State.Paused }
        DownloadFilter.SAVED -> downloads.finished
        DownloadFilter.PROBLEMS -> downloads.problems
    }
    // Finished downloads of things you have also finished watching.
    val watched = downloads.finished.filter { library.isWatched(it.target) }
    fun count(option: DownloadFilter) = when (option) {
        DownloadFilter.ALL -> downloads.items.size
        DownloadFilter.ACTIVE -> downloads.active.size + downloads.paused.size
        DownloadFilter.SAVED -> downloads.finished.size
        DownloadFilter.PROBLEMS -> downloads.problems.size
    }
    PushedPage("Downloads", actions = {
        if (downloads.items.isNotEmpty()) Box {
            RoundIconButton(Icons.Rounded.MoreHoriz, "Manage") { menu = true }
            DropdownMenu(menu, { menu = false }) {
                if (downloads.active.isNotEmpty()) MenuItem("Pause All", Icons.Rounded.Pause) { downloads.pauseAll(); menu = false }
                if (downloads.paused.isNotEmpty() || downloads.problems.isNotEmpty()) MenuItem("Resume All", Icons.Rounded.Download) {
                    (downloads.paused + downloads.problems).forEach { stores.playback.retryDownload(it, stores.settings) }; menu = false
                }
                HorizontalDivider()
                if (watched.isNotEmpty()) MenuItem("Delete Watched Downloads", Icons.Rounded.Delete, destructive = true) { confirmCleanup = true; menu = false }
            }
        }
    }) {
        val queue = stores.debridQueue.observe()
        val transfers = stores.debridTransfers.observe()
        // The service's own progress, refreshed every few seconds while this screen is open.
        DisposableEffect(Unit) {
            transfers.watch()
            onDispose { transfers.unwatch() }
        }
        // The debrid part shows once an account can be read, or when releases were sent to one.
        val showsDebrid = transfers.readable.isNotEmpty() || queue.items.isNotEmpty()
        val live = transfers.visible
        // Queued releases the service doesn't list (yet): waiting their turn, failed, or on an
        // account that can't be read. The rest show as the service's own entry.
        val listed = transfers.transfers.map { it.hash }.toSet()
        val queueOnly = queue.items.filter { item ->
            val hash = item.source.infoHash?.lowercase()
            val onService = item.status == community.reel.core.DebridQueue.Status.FETCHING || item.status == community.reel.core.DebridQueue.Status.READY
            hash == null || !onService || hash !in listed
        }
        LazyColumn(contentPadding = PaddingValues(horizontal = 20.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.widthIn(max = 860.dp)) {
            // What the debrid accounts are downloading, live from each service, and the releases
            // sent to them from the source list that the service doesn't list yet.
            if (showsDebrid) {
                item {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("On Your Debrid Service".tr(), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                        if (queue.items.any { it.status == community.reel.core.DebridQueue.Status.READY || it.status == community.reel.core.DebridQueue.Status.FAILED }) {
                            TextButton(onClick = { queue.clearFinished() }) { Text("Clear Finished".tr()) }
                        }
                    }
                }
                items(transfers.problems.entries.sortedBy { it.key.title }, key = { "problem-" + it.key.raw }) { entry ->
                    Text("Couldn't read %s: %s".tr(entry.key.title, entry.value), style = MaterialTheme.typography.bodySmall, color = Theme.warning)
                }
                items(live, key = { "live-" + it.id }) { transfer -> DebridTransferRow(transfer) }
                items(queueOnly, key = { "rd-" + it.id }) { item -> DebridQueueRow(item) }
                if (live.isEmpty() && queueOnly.isEmpty()) item {
                    // Names the services that were read, and what finished there before today, so an
                    // empty list still shows whose it is and that it was read.
                    val names = transfers.readable.map { it.service.title }.distinct()
                    val older = transfers.transfers.size
                    val emptyText = when {
                        !transfers.loaded -> "Looking at your debrid service…".tr()
                        names.isEmpty() -> "Nothing is downloading on your debrid service.".tr()
                        else -> "Nothing is downloading on %s.".tr(names.joinToString(" & ")) +
                            (if (older > 0) " " + "%d older torrents are on the account.".tr(older) else "")
                    }
                    Text(emptyText,
                        color = Theme.secondaryText, modifier = Modifier.fillMaxWidth().padding(vertical = 18.dp))
                }
            }
            if (downloads.items.isEmpty()) {
                if (showsDebrid) item {
                    Text("Nothing saved for offline yet.".tr(), color = Theme.secondaryText, modifier = Modifier.fillMaxWidth().padding(top = 24.dp))
                } else item {
                    StateMessage("No downloads", "Use the download button on a film, or long-press an episode, to save it for watching offline.", icon = Icons.Rounded.Download)
                }
                return@LazyColumn
            }
            item { DownloadsSummary() }
            item {
                SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().padding(vertical = 8.dp)) {
                    DownloadFilter.entries.forEachIndexed { index, option ->
                        SegmentedButton(filter == option, { filter = option }, SegmentedButtonDefaults.itemShape(index, DownloadFilter.entries.size)) {
                            Text("${option.title.tr()} ${count(option)}", fontSize = 12.sp, maxLines = 1)
                        }
                    }
                }
            }
            if (shown.isEmpty()) item {
                Text((if (filter == DownloadFilter.PROBLEMS) "Nothing has failed." else "Nothing here.").tr(), color = Theme.secondaryText,
                    modifier = Modifier.fillMaxWidth().padding(vertical = 30.dp))
            }
            items(shown, key = { it.id }) { DownloadRow(it) }
        }
    }
    if (confirmCleanup) AlertDialog(onDismissRequest = { confirmCleanup = false }, title = { Text("Delete %d downloads you have watched?".tr(watched.size)) },
        text = { Text("They can be downloaded again later.".tr()) },
        confirmButton = { TextButton({ watched.forEach(downloads::delete); confirmCleanup = false }) { Text("Delete".tr(), color = Theme.problem) } },
        dismissButton = { TextButton({ confirmCleanup = false }) { Text("Cancel".tr()) } })
}

/** What's moving, how fast, and how much room is left. */
@Composable
private fun DownloadsSummary() {
    val downloads = Env.stores.downloads
    val active = downloads.active
    val written = active.sumOf { it.written }
    val expected = active.sumOf { it.expected }
    val speed = active.mapNotNull { downloads.speeds[it.id] }.sum()
    val used = downloads.usedBytes
    val free = downloads.freeBytes
    Column(Modifier.fillMaxWidth().glass(RoundedCornerShape(20.dp)).padding(14.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
        Row(verticalAlignment = Alignment.Top) {
            Column(Modifier.weight(1f)) {
                Text(if (active.isEmpty()) "Nothing downloading".tr() else if (active.size == 1) "1 downloading".tr() else "%d downloading".tr(active.size),
                    style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                Text(if (active.isNotEmpty() && expected > 0) "%s of %s".tr(formatBytes(written), formatBytes(expected)) + if (speed > 0) " · ${formatBytes(speed.toLong())}/s" else ""
                    else "%d saved for offline".tr(downloads.finished.size), style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText)
            }
            if (downloads.problems.isNotEmpty()) StatusPill("%d failed".tr(downloads.problems.size), Icons.Rounded.Warning, Theme.problem)
        }
        if (active.isNotEmpty() && expected > 0) LinearProgressIndicator(progress = { written.toFloat() / expected }, Modifier.fillMaxWidth(), color = Theme.accent)
        if (free != null) Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            val total = (used + free).toFloat()
            Box(Modifier.fillMaxWidth().height(8.dp).clip(CircleShape).background(Theme.surface)) {
                Box(Modifier.fillMaxWidth(if (total > 0) maxOf(0.02f, used / total) else 0f).height(8.dp).clip(CircleShape).background(Theme.accentGradient))
            }
            Row {
                Icon(Icons.Rounded.SdStorage, null, Modifier.size(14.dp), tint = Theme.secondaryText)
                Text(" " + "%s downloads".tr(formatBytes(used)), fontSize = 12.sp, color = Theme.secondaryText, modifier = Modifier.weight(1f))
                Text("%s free".tr(formatBytes(free)), fontSize = 12.sp, color = Theme.secondaryText)
            }
        }
    }
}

@Composable
private fun DownloadRow(item: DownloadItem) {
    val stores = Env.stores
    val router = Env.router
    val downloads = stores.downloads
    val library = stores.library
    val settings = stores.settings
    var menu by remember { mutableStateOf(false) }
    val status = when (val state = item.state) {
        DownloadItem.State.Finished -> if (item.expected > 0) formatBytes(item.expected) else "Downloaded".tr()
        DownloadItem.State.Downloading -> if (item.expected <= 0) "Starting…".tr() else {
            var text = "%d%% of %s".tr((item.fraction * 100).toInt(), formatBytes(item.expected))
            downloads.remainingSeconds(item)?.let { text += " · " + remaining(it) }
            text
        }
        DownloadItem.State.Paused -> "Paused · %d%%".tr((item.fraction * 100).toInt())
        is DownloadItem.State.Failed -> state.message
    }
    Box {
        Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(Theme.surface)
            .focusCard(RoundedCornerShape(16.dp), { if (item.isFinished) stores.playback.play(item.target, settings, library) else menu = true }, { menu = true })
            .padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.width(112.dp).height(63.dp).clip(RoundedCornerShape(10.dp))) {
                RemoteImage(item.target.episode?.thumbnail ?: item.target.item.background ?: item.target.item.poster, Modifier.width(112.dp).height(63.dp))
                if (library.isWatched(item.target)) Icon(Icons.Rounded.CheckCircle, null, Modifier.align(Alignment.BottomEnd).padding(4.dp).size(16.dp), tint = Theme.cached)
            }
            Spacer(Modifier.width(14.dp))
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(5.dp)) {
                Text(item.target.displayTitle, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                Row(verticalAlignment = Alignment.CenterVertically) {
                    QualityBadge(item.source.quality); Spacer(Modifier.width(6.dp))
                    Text(status, fontSize = 12.sp, color = if (item.state is DownloadItem.State.Failed) Theme.problem else Theme.secondaryText, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                if (!item.isFinished) LinearProgressIndicator(progress = { item.fraction.toFloat() }, Modifier.fillMaxWidth(), color = Theme.accent)
            }
            Spacer(Modifier.width(4.dp))
            when (item.state) {
                DownloadItem.State.Finished -> RoundIconButton(Icons.Rounded.PlayArrow, "Play %s".tr(item.target.displayTitle)) { stores.playback.play(item.target, settings, library) }
                DownloadItem.State.Downloading -> RoundIconButton(Icons.Rounded.Pause, "Pause") { downloads.pause(item) }
                DownloadItem.State.Paused -> RoundIconButton(Icons.Rounded.Download, "Resume") { stores.playback.retryDownload(item, settings) }
                is DownloadItem.State.Failed -> RoundIconButton(Icons.Rounded.Refresh, "Retry") { stores.playback.retryDownload(item, settings) }
            }
        }
        DropdownMenu(menu, { menu = false }) {
            if (item.isFinished) MenuItem("Play", Icons.Rounded.PlayArrow) { stores.playback.play(item.target, settings, library); menu = false }
            MenuItem("Go to Title", Icons.Rounded.Info) { router.push(Route.Title(item.target.item)); menu = false }
            MenuItem("Delete Download", Icons.Rounded.Delete, destructive = true) { downloads.delete(item); menu = false }
        }
    }
}

private fun remaining(seconds: Double): String {
    val total = seconds.toLong()
    val text = if (total >= 3600) "${total / 3600}h ${(total % 3600) / 60}m" else if (total >= 60) "${total / 60}m ${total % 60}s" else "${total}s"
    return "%s left".tr(text)
}

/** Everything already in the debrid account, newest first. Nothing here adds to the account. */
@Composable
fun DebridCloudScreen() {
    val stores = Env.stores
    val router = Env.router
    val settings = stores.settings
    var entries by remember { mutableStateOf<List<DebridCloud.Entry>>(emptyList()) }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }
    var query by remember { mutableStateOf("") }
    var attempt by remember { mutableStateOf(0) }
    // Every service of yours that can list its files, not only the first; one shown at a time.
    val accounts = settings.usableAccounts.filter { DebridCloud.supports(it.service) }
    var picked by remember { mutableStateOf<community.reel.core.DebridService?>(null) }
    val account = accounts.firstOrNull { it.service == picked } ?: accounts.firstOrNull()
    val service = account?.service ?: settings.debridService
    LaunchedEffect(attempt, account?.service) {
        entries = emptyList()
        error = null
        val shownAccount = account ?: run { loading = false; return@LaunchedEffect }
        loading = true
        runCatching { DebridCloud.list(shownAccount.service, shownAccount.key) }.onSuccess { entries = it; error = null }
            .onFailure { if (it !is kotlinx.coroutines.CancellationException) error = PlaybackErrors.describe(it) }
        loading = false
    }
    // A release still on its way shows the service's own progress, refreshed live.
    val transfers = stores.debridTransfers.observe()
    DisposableEffect(Unit) {
        transfers.watch()
        onDispose { transfers.unwatch() }
    }
    val words = query.lowercase().split(" ").filter { it.isNotEmpty() }
    val shown = entries.filter { entry -> words.all { entry.name.lowercase().contains(it) } }.sortedByDescending { it.added ?: Instant.MIN }
    PushedPage("%s Files".tr(service.title)) {
        LazyColumn(contentPadding = PaddingValues(horizontal = 20.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            if (accounts.size > 1) item {
                SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                    accounts.forEachIndexed { index, option ->
                        SegmentedButton(option.service == service, { picked = option.service }, SegmentedButtonDefaults.itemShape(index, accounts.size)) {
                            Text(option.service.title, fontSize = 12.sp, maxLines = 1)
                        }
                    }
                }
            }
            item {
                OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth(), singleLine = true, shape = RoundedCornerShape(14.dp),
                    placeholder = { Text("Search your files".tr()) }, leadingIcon = { Icon(Icons.Rounded.Search, null) })
            }
            when {
                loading && entries.isEmpty() -> item { Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = Theme.accent) } }
                error != null && entries.isEmpty() -> item { StateMessage("Couldn't load your files", error ?: "", actionTitle = "Retry") { attempt++ } }
                entries.isEmpty() -> item { StateMessage("Nothing here yet", "Releases you play or download through %s appear here.".tr(service.title), icon = Icons.Rounded.Inbox) }
            }
            items(shown, key = { it.id }) { entry ->
                val live = transfers.transfers.firstOrNull { it.service == service && it.torrentID == entry.id }
                val ready = entry.ready || live?.isReady == true
                Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(Theme.surface)
                    .let { if (ready) it.focusCard(RoundedCornerShape(14.dp), { router.push(Route.CloudFiles(entry, service)) }) else it }.padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(entry.name, fontWeight = FontWeight.SemiBold, maxLines = 2)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                        if (entry.bytes > 0) Text(formatBytes(entry.bytes), fontSize = 12.sp, color = Theme.secondaryText)
                        entry.added?.let { Text(mediumDate(it), fontSize = 12.sp, color = Theme.secondaryText) }
                        if (!ready && live == null) { Icon(Icons.Rounded.HourglassTop, null, Modifier.size(13.dp), tint = Theme.warning); Text("Not ready".tr(), fontSize = 12.sp, color = Theme.warning) }
                    }
                    if (live != null && !ready) {
                        if (live.state == DebridTransfer.State.Downloading) ProgressBar(minOf(live.percent, 100.0) / 100, Modifier.fillMaxWidth())
                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Rounded.HourglassTop, null, Modifier.size(13.dp), tint = Theme.secondaryText)
                            Text(transferProgress(live), fontSize = 12.sp, color = if (live.state is DebridTransfer.State.Failed) Theme.warning else Theme.secondaryText)
                        }
                    }
                }
            }
        }
    }
}

/** The video files of one release in the account. */
@Composable
fun CloudFilesScreen(entry: DebridCloud.Entry, service: community.reel.core.DebridService, account: String? = null) {
    val stores = Env.stores
    val settings = stores.settings
    // The account the release is in: the one named, else the first of yours for that service.
    val key = account?.let { fingerprint -> stores.debridTransfers.readable.firstOrNull { it.fingerprint == fingerprint }?.key }
        ?: settings.usableAccounts.firstOrNull { it.service == service }?.key ?: ""
    val scope = rememberCoroutineScope()
    var files by remember { mutableStateOf<List<DebridCloud.File>>(emptyList()) }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }
    var opening by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(entry.id) {
        runCatching { DebridCloud.files(entry, service, key) }.onSuccess { files = it }
            .onFailure { if (it !is kotlinx.coroutines.CancellationException) error = PlaybackErrors.describe(it) }
        loading = false
    }
    PushedPage(entry.name) {
        LazyColumn(contentPadding = PaddingValues(horizontal = 20.dp, vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            when {
                loading && files.isEmpty() -> item { Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(color = Theme.accent) } }
                error != null && files.isEmpty() -> item { StateMessage("Couldn't list the files", error ?: "") }
                files.isEmpty() -> item { StateMessage("No video files", "This release has nothing that plays.", icon = Icons.Rounded.Movie) }
            }
            items(files.sortedBy { it.name.lowercase() }, key = { it.id }) { file ->
                Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(Theme.surface).focusCard(RoundedCornerShape(14.dp), {
                    if (opening != null) return@focusCard
                    opening = file.id
                    scope.launch {
                        try {
                            stores.playback.playCloudFile(file.name, file.bytes, DebridCloud.link(file, service, key))
                        } catch (e: kotlinx.coroutines.CancellationException) {
                            // The screen closed while the link was fetched: nothing went wrong.
                            throw e
                        } catch (e: Exception) {
                            stores.playback.errorMessage = PlaybackErrors.describe(e)
                        } finally {
                            opening = null
                        }
                    }
                }).padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text(file.name, fontWeight = FontWeight.Medium, maxLines = 2)
                        if (file.bytes > 0) Text(formatBytes(file.bytes), fontSize = 12.sp, color = Theme.secondaryText)
                    }
                    if (opening == file.id) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = Theme.accent)
                    else Icon(Icons.Rounded.PlayArrow, null, tint = Theme.accent)
                }
            }
        }
    }
}


/** One release sent to a debrid service: how far it is, and Play once it's ready. */
@Composable
private fun DebridQueueRow(item: community.reel.core.DebridQueue.Item) {
    val stores = Env.stores
    val queue = stores.debridQueue
    var menu by remember { mutableStateOf(false) }
    val status = item.status
    Box {
        Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(Theme.surface)
            .focusCard(RoundedCornerShape(16.dp), {
                if (status == community.reel.core.DebridQueue.Status.READY) stores.playback.play(item.target, stores.settings, stores.library, automatic = true)
                else menu = true
            }, { menu = true }).padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(item.target.displayTitle, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                Text(item.source.release, style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText, maxLines = 1, overflow = TextOverflow.Ellipsis)
                when (status) {
                    community.reel.core.DebridQueue.Status.WAITING -> Text("Waiting".tr(), style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText)
                    community.reel.core.DebridQueue.Status.FETCHING -> {
                        ProgressBar(item.percent / 100, Modifier.fillMaxWidth())
                        Text(listOfNotNull("%d%%".format(item.percent.toInt()), item.speed?.let { "%.1f MB/s".format(it / 1_000_000.0) }).joinToString(" · "),
                            style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText)
                    }
                    community.reel.core.DebridQueue.Status.READY -> Text("Ready to play".tr(), style = MaterialTheme.typography.bodySmall, color = Theme.cached)
                    community.reel.core.DebridQueue.Status.FAILED -> Text(item.error ?: "Couldn't fetch this release.".tr(), style = MaterialTheme.typography.bodySmall, color = Theme.warning, maxLines = 2)
                }
            }
            if (status == community.reel.core.DebridQueue.Status.READY) Icon(Icons.Rounded.PlayArrow, "Play".tr(), tint = Theme.accent)
        }
        DropdownMenu(menu, { menu = false }) {
            if (status == community.reel.core.DebridQueue.Status.READY) MenuItem("Play", Icons.Rounded.PlayArrow) {
                menu = false; stores.playback.play(item.target, stores.settings, stores.library, automatic = true)
            }
            if (status == community.reel.core.DebridQueue.Status.FAILED) MenuItem("Try Again", Icons.Rounded.Refresh) { menu = false; queue.retry(item.id) }
            MenuItem("Remove", Icons.Rounded.Delete, destructive = true) { menu = false; queue.remove(item.id) }
        }
    }
}


/**
 * One torrent on a debrid account, live from the service: what it's for, when Reel fetched it, how
 * far along it is, and Play once it's ready. Tapping one still on its way opens the waiting screen again.
 */
@Composable
private fun DebridTransferRow(transfer: DebridTransfer) {
    val stores = Env.stores
    val playback = stores.playback.observe()
    val scope = rememberCoroutineScope()
    var menu by remember { mutableStateOf(false) }
    var confirmRemove by remember { mutableStateOf(false) }
    val origin = remember(transfer.hash) { FetchOrigins.origin(transfer.hash) }
    val underWay = transfer.hash.isNotEmpty() && playback.fetching?.source?.infoHash?.lowercase() == transfer.hash
    // Ready, but not fetched by Reel for a known episode: its files open, and one plays from there.
    val account = stores.debridTransfers.readable.let { all -> all.firstOrNull { it.fingerprint == transfer.account } ?: all.firstOrNull { it.service == transfer.service } }
    val opensFiles = transfer.isReady && origin == null && !underWay && account != null && DebridCloud.supports(transfer.service)
    val canOpen = underWay || opensFiles || (origin != null && transfer.state !is DebridTransfer.State.Failed)
    val router = Env.router
    fun open() {
        if (underWay) playback.showFetch()
        else if (origin != null) playback.play(origin.target, stores.settings, stores.library, source = origin.source)
        else if (opensFiles && account != null) scope.launch {
            runCatching { DebridCloud.list(account.service, account.key) }.onSuccess { entries ->
                val entry = DebridCloud.entry(transfer, entries)
                if (entry != null) router.push(Route.CloudFiles(entry, account.service, account.fingerprint))
                else playback.errorMessage = "%s no longer lists this release.".tr(account.service.title)
            }.onFailure { if (it !is kotlinx.coroutines.CancellationException) playback.errorMessage = PlaybackErrors.describe(it) }
        }
    }
    Box {
        Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(Theme.surface)
            .focusCard(RoundedCornerShape(16.dp), { if (canOpen) open() else menu = true }, { menu = true }).padding(12.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(origin?.target?.displayTitle ?: transfer.name, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (origin != null) Text(transfer.name, style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText, maxLines = 1, overflow = TextOverflow.Ellipsis)
                when (val state = transfer.state) {
                    DebridTransfer.State.Downloading -> {
                        ProgressBar(minOf(transfer.percent, 100.0) / 100, Modifier.fillMaxWidth())
                        Text(transferDetail(transfer), style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText)
                    }
                    is DebridTransfer.State.Queued -> Text(transferWaiting(state.step, transfer.percent), style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText)
                    DebridTransfer.State.Ready -> Text((if (origin == null && !opensFiles) "Ready on the service" else "Ready to play").tr(), style = MaterialTheme.typography.bodySmall, color = Theme.cached)
                    is DebridTransfer.State.Failed -> Text(state.message, style = MaterialTheme.typography.bodySmall, color = Theme.warning, maxLines = 2)
                }
                Text(listOfNotNull(transfer.service.title, transfer.bytes.takeIf { it > 0 }?.let(::formatBytes)).joinToString(" · "),
                    fontSize = 11.sp, color = Theme.secondaryText)
            }
            if (canOpen) Icon(if (transfer.isReady) Icons.Rounded.PlayArrow else Icons.Rounded.HourglassTop, null, tint = Theme.accent)
        }
        DropdownMenu(menu, { menu = false }) {
            if (canOpen) MenuItem(if (transfer.isReady) "Play" else "Show Progress", if (transfer.isReady) Icons.Rounded.PlayArrow else Icons.Rounded.HourglassTop) {
                menu = false; open()
            }
            MenuItem("Remove from %s".tr(transfer.service.title), Icons.Rounded.Delete, destructive = true) { menu = false; confirmRemove = true }
        }
    }
    if (confirmRemove) AlertDialog(onDismissRequest = { confirmRemove = false },
        title = { Text("Remove this from %s?".tr(transfer.service.title)) },
        text = { Text(transfer.name) },
        confirmButton = {
            TextButton({
                confirmRemove = false
                scope.launch {
                    try {
                        stores.debridTransfers.remove(transfer)
                        // A queued release for the same torrent goes too, or it would only fail later.
                        stores.debridQueue.items.filter { it.source.infoHash?.lowercase() == transfer.hash }.forEach { stores.debridQueue.remove(it.id) }
                    } catch (e: kotlinx.coroutines.CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        playback.errorMessage = PlaybackErrors.describe(e)
                    }
                }
            }) { Text("Remove".tr(), color = Theme.problem) }
        },
        dismissButton = { TextButton({ confirmRemove = false }) { Text("Cancel".tr()) } })
}

/** "42% · 3.1 MB/s · 12 sharing" */
private fun transferDetail(transfer: DebridTransfer): String {
    val parts = mutableListOf("%d%%".format(transfer.percent.toInt()))
    transfer.speed?.takeIf { it > 0 }?.let { parts += formatBytes(it) + "/s" }
    transfer.seeders?.let { parts += "%d sharing".tr(it) }
    return parts.joinToString(" · ")
}

private fun transferWaiting(step: String, percent: Double): String {
    val text = when (step.lowercase()) {
        "queued", "waiting" -> "Queued"
        "magnet_conversion", "metadl" -> "Reading the torrent"
        "waiting_files_selection" -> "Choosing the file"
        "compressing", "uploading", "finishing", "moving" -> "Finishing up"
        "paused" -> "Paused"
        else -> "Getting ready"
    }.tr()
    return if (percent > 0 && percent < 100) "$text · ${percent.toInt()}%" else text
}

/** How far along a transfer is, in one line: "42% · 3.1 MB/s · 12 sharing", or the step it's at. */
internal fun transferProgress(transfer: DebridTransfer): String = when (val state = transfer.state) {
    DebridTransfer.State.Downloading -> transferDetail(transfer)
    is DebridTransfer.State.Queued -> transferWaiting(state.step, transfer.percent)
    DebridTransfer.State.Ready -> "Ready to play".tr()
    is DebridTransfer.State.Failed -> state.message
}
