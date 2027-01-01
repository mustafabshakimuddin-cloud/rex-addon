package community.reel.app.player

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.snapshotFlow
import androidx.media3.common.Player
import community.reel.core.cast.CastMessage
import community.reel.core.cast.CastPlay
import community.reel.core.cast.CastReceiver
import community.reel.core.cast.CastState
import community.reel.core.cast.CastTrack
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.conflate

/**
 * A video a phone sent: tells the phone how it's going, every two seconds and on every change, and
 * does what its remote asks.
 */
@Composable
fun CastReports(play: CastPlay, receiver: CastReceiver, model: PlayerController, /** An error that a fresh link may still fix. */ retrying: () -> Boolean) {
    fun state(): CastState = CastState(
        status = when {
            model.errorMessage != null && !retrying() && !receiver.waitsForPhone -> "failed"
            model.errorMessage != null -> if (model.hasFirstFrame) "buffering" else "loading"
            model.state == Player.STATE_ENDED -> "ended".takeIf { !receiver.waitsForPhone } ?: "buffering"
            !model.hasFirstFrame -> "loading"
            model.state == Player.STATE_BUFFERING -> "buffering"
            model.isPlaying -> "playing"
            else -> "paused"
        },
        id = play.id, videoID = play.target.videoID, title = play.target.displayTitle,
        // Until it opens, the place it will start from: zero would count as having gone back.
        at = if (model.hasFirstFrame) model.time.currentTime else play.at,
        duration = model.duration, rate = model.rate.toDouble(),
        audio = model.audioTracks.map { CastTrack(it.id, label(TrackLabel.title(it), TrackLabel.audioDetail(it)), it.language) },
        subtitles = model.subtitleTracks.map { CastTrack(it.id, label(TrackLabel.title(it), if (it.isForced) "Forced" else TrackLabel.subtitleDetail(it)), it.language) },
        audioOn = model.activeAudio, subtitleOn = model.activeSubtitle, error = model.errorMessage,
    )

    LaunchedEffect(play.id) {
        while (true) { receiver.report(state()); delay(2000) }
    }
    LaunchedEffect(play.id) {
        snapshotFlow {
            listOf(model.state, model.isPlaying, model.hasFirstFrame, model.errorMessage, model.activeAudio, model.activeSubtitle, model.rate,
                model.duration, model.audioTracks.size, model.subtitleTracks.size, retrying())
        }.conflate().collect { receiver.report(state()) }
    }
    DisposableEffect(play.id) {
        val onCommand: (CastMessage) -> Unit = { message ->
            when (message.what) {
                "play" -> model.player.play()
                "pause" -> model.player.pause()
                "seek" -> message.value?.let { model.seek(it) }
                "rate" -> message.value?.let { model.changeRate(it.toFloat().coerceIn(0.25f, 3f)) }
                "audio" -> model.audioTracks.firstOrNull { it.id == message.track }?.let(model::selectAudio)
                "subtitles" -> model.selectSubtitle(model.subtitleTracks.firstOrNull { it.id == message.track })
                "next" -> receiver.playNext()
            }
            receiver.report(state())
        }
        receiver.onCommand = onCommand
        onDispose {
            if (receiver.onCommand === onCommand) receiver.onCommand = null
            // The last word on where it got to; the link goes with it.
            receiver.report(state())
            receiver.ended(play.id)
        }
    }
}

private fun label(title: String, detail: String) = if (detail.isEmpty()) title else "$title · $detail"
