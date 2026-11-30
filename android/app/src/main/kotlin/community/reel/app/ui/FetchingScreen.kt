package community.reel.app.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import community.reel.core.AnimeRelease
import community.reel.core.DebridFetch
import community.reel.core.PlaybackCenter
import community.reel.core.formatBytes

/**
 * Reel's own waiting screen while a debrid service fetches a release that wasn't cached: the episode,
 * how far along it is, and what to do meanwhile. Playback starts by itself when it's ready.
 */
@Composable
fun FetchingScreen(fetching: PlaybackCenter.Fetching) {
    val playback = Env.stores.playback
    BackHandler { playback.hideFetch() }
    val target = fetching.target
    val state = fetching.state
    Box(Modifier.fillMaxSize().background(Color.Black)) {
        RemoteImage(target.episode?.thumbnail ?: target.item.background ?: target.item.poster, Modifier.fillMaxSize())
        Box(Modifier.fillMaxSize().background(Brush.verticalGradient(0f to Color.Black.copy(alpha = 0.55f), 1f to Color.Black.copy(alpha = 0.92f))))
        Column(Modifier.align(Alignment.Center).widthIn(max = 520.dp).fillMaxWidth().padding(24.dp),
            horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
            Text(target.item.name, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold, textAlign = TextAlign.Center)
            target.episode?.let { Text("${it.code} · ${it.title}", color = Theme.secondaryText, textAlign = TextAlign.Center) }
            Box(Modifier.size(120.dp), contentAlignment = Alignment.Center) {
                val percent = (state as? DebridFetch.State.Downloading)?.percent
                if (percent != null) {
                    CircularProgressIndicator(progress = { (percent / 100).toFloat() }, modifier = Modifier.size(120.dp), color = Theme.accent, strokeWidth = 8.dp)
                    Text("${percent.toInt()}%", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                } else {
                    CircularProgressIndicator(modifier = Modifier.size(120.dp), color = Theme.accent, strokeWidth = 8.dp)
                }
            }
            Text(headline(state, fetching.service.title), fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
            detail(state)?.let { Text(it, color = Theme.secondaryText, style = MaterialTheme.typography.bodySmall, textAlign = TextAlign.Center) }
            val release = AnimeRelease.parse(fetching.source.release, fetching.source.file)
            Text(listOfNotNull(release.group, fetching.source.quality, fetching.source.size).joinToString(" · "),
                color = Theme.secondaryText, style = MaterialTheme.typography.bodySmall, textAlign = TextAlign.Center)
            fetching.notice?.let { Text(it, color = Theme.warning, style = MaterialTheme.typography.bodySmall, textAlign = TextAlign.Center) }
            Column(Modifier.padding(top = 8.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                PillButton("Play When Ready".tr(), prominent = true) { playback.hideFetch() }
                TextButton({ playback.fetchAnother() }) { Text("Try Another Source".tr()) }
                TextButton({ playback.cancelFetch() }) { Text("Cancel".tr(), color = Theme.problem) }
            }
        }
    }
}

private fun headline(state: DebridFetch.State, service: String): String = when (state) {
    DebridFetch.State.Adding -> "Sending the release to %s".tr(service)
    is DebridFetch.State.Waiting -> (if (state.status == "queued") "Queued on %s" else "%s is getting ready").tr(service)
    is DebridFetch.State.Downloading -> "%s is fetching this".tr(service)
    is DebridFetch.State.Ready -> "Ready".tr()
}

private fun detail(state: DebridFetch.State): String? {
    val downloading = state as? DebridFetch.State.Downloading ?: return "It plays by itself as soon as it's ready.".tr()
    val parts = mutableListOf<String>()
    downloading.speed?.takeIf { it > 0 }?.let { parts += "${formatBytes(it)}/s" }
    downloading.seeders?.let { parts += "%d sharing".tr(it) }
    return parts.joinToString(" · ").ifEmpty { null }
}
