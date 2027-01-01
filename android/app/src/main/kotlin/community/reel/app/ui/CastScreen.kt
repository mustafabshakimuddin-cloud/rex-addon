package community.reel.app.ui

import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Cast
import androidx.compose.material.icons.rounded.CastConnected
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Forward10
import androidx.compose.material.icons.rounded.KeyboardArrowDown
import androidx.compose.material.icons.rounded.Pause
import androidx.compose.material.icons.rounded.PhoneAndroid
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.Replay10
import androidx.compose.material.icons.rounded.SkipNext
import androidx.compose.material.icons.rounded.Speed
import androidx.compose.material.icons.rounded.Stop
import androidx.compose.material.icons.rounded.Subtitles
import androidx.compose.material.icons.rounded.Tv
import androidx.compose.material.icons.rounded.VolumeUp
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.foundation.text.KeyboardOptions
import community.reel.app.ReelApplication
import community.reel.app.player.clock
import community.reel.app.player.rateLabel
import community.reel.app.system.CastNetwork
import community.reel.core.cast.CastCenter
import community.reel.core.cast.CastPeer
import community.reel.core.cast.CastTrack
import kotlinx.coroutines.delay

// On the phone

/** Opens the list of TVs; filled in while one is in use. In the player, what's on moves there. */
@Composable
fun CastButton(modifier: Modifier = Modifier) {
    val cast = Env.stores.cast?.observe() ?: return
    val router = Env.router
    RoundIconButton(if (cast.isOn) Icons.Rounded.CastConnected else Icons.Rounded.Cast, "Play on a TV", modifier,
        tint = if (cast.isOn) Theme.accent else Color.White) { router.choosingTV = true }
}

/** The list of TVs, the remote and the code to type, over everything. On a TV, the code it shows. */
@Composable
fun CastOverlays() {
    val stores = Env.stores
    val router = Env.router
    stores.receiver?.let { CastCodeScreen(); AskForLocalNetwork() }
    val cast = stores.cast?.observe() ?: return
    if (router.showingRemote) {
        if (cast.current == null && cast.sending == null) LaunchedEffect(Unit) { router.showingRemote = false }
        else FullScreen { CastRemote(cast) }
    }
    if (router.choosingTV) CastSheet(cast)
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun CastSheet(cast: CastCenter) {
    val router = Env.router
    val playback = Env.stores.playback
    val context = LocalContext.current
    val network = ReelApplication.instance.casting
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { network?.allowed() }
    DisposableEffect(Unit) {
        if (CastNetwork.needsPermission(context)) permission.launch(CastNetwork.PERMISSION)
        network?.isLooking = true
        onDispose {
            network?.isLooking = false
            cast.cancelPairing()
            cast.cancelWakingSetUp()
            // Closed before the TV was there: the player here carries on, and so does the next thing played.
            if (playback.session != null && cast.phase != CastCenter.Phase.CONNECTED) cast.leave()
        }
    }
    // A TV was chosen from the player: what's playing here carries on there, once the TV has answered.
    fun chosen() {
        playback.session?.let { session -> cast.moveToTV(session, playback.playerPosition?.invoke() ?: 0.0) }
        router.choosingTV = false
    }
    val phoneName = CastNetwork.deviceName(context)
    ModalBottomSheet(onDismissRequest = { router.choosingTV = false }, containerColor = Color(0.08f, 0.08f, 0.11f)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).navigationBarsPadding().padding(bottom = 24.dp), verticalArrangement = Arrangement.spacedBy(18.dp),
            horizontalAlignment = Alignment.CenterHorizontally) {
            val pairing = cast.pairingWith
            val waking = cast.wakingSetUp
            if (pairing != null) {
                CodeEntry("Type the code on %s".tr(pairing.name), 6, letters = false, checking = cast.checkingCode, cancel = { cast.cancelPairing() }) { cast.submit(it) }
                return@Column
            }
            if (waking != null) {
                CodeEntry("Type the new code on %s".tr(waking.name), 6, letters = true, checking = cast.checkingCode, cancel = { cast.cancelWakingSetUp() }) { cast.submitWakeCode(it) }
                return@Column
            }
            Text("Play on".tr(), style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
            cast.problem?.let { Text(it.tr(), color = Theme.warning, textAlign = TextAlign.Center, modifier = Modifier.padding(horizontal = 24.dp)) }
            FormSection {
                DeviceRow(Icons.Rounded.PhoneAndroid, "This phone".tr(), null, selected = !cast.isOn) { cast.leave(playHere = true); router.choosingTV = false }
                for (tv in cast.pairedTVs) {
                    FormDivider()
                    val here = cast.found.any { it.id == tv.id }
                    val mine = cast.tv?.id == tv.id
                    val status = when {
                        mine && cast.isWaking -> "Turning on…"
                        mine && cast.phase == CastCenter.Phase.CONNECTED -> "Connected"
                        mine && (cast.phase == CastCenter.Phase.CONNECTING || cast.phase == CastCenter.Phase.LOST && cast.problem == null) -> "Connecting…"
                        here -> "Reel is open"
                        tv.remote != null -> "Off. Reel can turn it on."
                        else -> "Open Reel on the TV first"
                    }
                    PairedRow(cast, tv, status.tr(), mine, phoneName) { cast.choose(tv); if (playback.session == null || cast.phase == CastCenter.Phase.CONNECTED) chosen() }
                }
            }
            val others = cast.found.filter { tv -> cast.pairedTVs.none { it.id == tv.id } }
            FormSection("New TVs", "Open Reel on an Android TV or Google TV on the same Wi-Fi and it shows here. You type a code from the TV once. Your debrid key stays on this phone: the TV only gets the link of the video it plays.") {
                if (others.isEmpty()) FormRow("Looking for TVs…") { CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp, color = Color.White) }
                others.forEachIndexed { index, tv ->
                    if (index > 0) FormDivider()
                    DeviceRow(Icons.Rounded.Tv, tv.name, "Pair".tr(), selected = false) { cast.pair(tv, phoneName) }
                }
            }
        }
    }
    LaunchedEffect(cast.phase) { if (cast.phase == CastCenter.Phase.CONNECTED && playback.session != null) chosen() }
}

@Composable
private fun DeviceRow(icon: ImageVector, name: String, detail: String?, selected: Boolean, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().focusCard(RoundedCornerShape(0.dp), onClick).padding(horizontal = 16.dp, vertical = 14.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, null, Modifier.size(24.dp), tint = if (selected) Theme.accent else Color.White)
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Text(name, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
            detail?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText) }
        }
        if (selected) Icon(Icons.Rounded.CheckCircle, null, tint = Theme.accent)
    }
}

/** A TV this phone knows: play there, have it turned on from here, or forget it. */
@Composable
private fun PairedRow(cast: CastCenter, tv: CastPeer, status: String, selected: Boolean, phoneName: String, onClick: () -> Unit) {
    var confirmForget by remember { mutableStateOf(false) }
    Column {
        DeviceRow(Icons.Rounded.Tv, tv.name, status, selected, onClick)
        Row(Modifier.padding(start = 42.dp, bottom = 6.dp)) {
            // Only while the TV is on: it has to show a code.
            if (tv.remote == null && (cast.found.any { it.id == tv.id } || selected && cast.phase == CastCenter.Phase.CONNECTED))
                TextButton({ cast.setUpWaking(tv, phoneName) }) { Text("Let this phone turn it on".tr(), color = Theme.accent) }
            TextButton({ confirmForget = true }) { Text("Forget".tr(), color = Theme.secondaryText) }
        }
    }
    if (confirmForget) AlertDialog(onDismissRequest = { confirmForget = false }, title = { Text("Forget %s?".tr(tv.name)) },
        text = { Text("To play there again, you'd pair it again with a new code.".tr()) },
        confirmButton = { TextButton({ cast.forget(tv); confirmForget = false }) { Text("Forget".tr(), color = Theme.problem) } },
        dismissButton = { TextButton({ confirmForget = false }) { Text("Cancel".tr()) } })
}

@Composable
private fun CodeEntry(title: String, length: Int, letters: Boolean, checking: Boolean, cancel: () -> Unit, submit: (String) -> Unit) {
    var code by remember { mutableStateOf("") }
    Column(Modifier.fillMaxWidth().padding(horizontal = 24.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(16.dp)) {
        Icon(Icons.Rounded.Tv, null, Modifier.size(40.dp), tint = Theme.accent)
        Text(title, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold, textAlign = TextAlign.Center)
        OutlinedTextField(code, { typed ->
            if (checking) return@OutlinedTextField
            code = typed.uppercase().filter { it.isDigit() || letters && it in 'A'..'F' }.take(length)
            if (code.length == length) submit(code)
        }, singleLine = true, enabled = !checking,
            textStyle = MaterialTheme.typography.headlineMedium.copy(fontFamily = FontFamily.Monospace, textAlign = TextAlign.Center, letterSpacing = 6.sp),
            keyboardOptions = KeyboardOptions(keyboardType = if (letters) KeyboardType.Ascii else KeyboardType.Number,
                capitalization = if (letters) KeyboardCapitalization.Characters else KeyboardCapitalization.None, autoCorrectEnabled = false),
            shape = RoundedCornerShape(16.dp), modifier = Modifier.widthIn(max = 280.dp))
        if (checking) CircularProgressIndicator(color = Color.White) else TextButton(cancel) { Text("Cancel".tr()) }
    }
}

/** What the TV plays, above the tabs: tap for the remote. */
@Composable
fun CastBar(modifier: Modifier = Modifier) {
    val cast = Env.stores.cast?.observe() ?: return
    val router = Env.router
    val target = cast.current?.target ?: cast.sending
    AnimatedVisibility(target != null, modifier, enter = slideInVertically { it } + fadeIn(), exit = slideOutVertically { it } + fadeOut()) {
        val shown = target ?: return@AnimatedVisibility
        Row(Modifier.fillMaxWidth().glass(RoundedCornerShape(20.dp)).focusCard(RoundedCornerShape(20.dp), { router.showingRemote = true }).padding(10.dp),
            verticalAlignment = Alignment.CenterVertically) {
            RemoteImage(shown.episode?.thumbnail ?: shown.item.background ?: shown.item.poster, Modifier.width(64.dp).height(40.dp).clip(RoundedCornerShape(10.dp)))
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Text(shown.displayTitle, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(castStatus(cast), style = MaterialTheme.typography.bodySmall, color = Theme.secondaryText, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            if (cast.isPlaying && cast.state.status != "loading") RoundIconButton(if (cast.state.status == "paused") Icons.Rounded.PlayArrow else Icons.Rounded.Pause, "Play or Pause") { cast.togglePlay() }
            else if (cast.phase != CastCenter.Phase.LOST || cast.problem == null) CircularProgressIndicator(Modifier.padding(10.dp).size(22.dp), strokeWidth = 2.dp, color = Color.White)
        }
    }
}

private fun castStatus(cast: CastCenter): String {
    val name = cast.tv?.name ?: "TV"
    return when {
        cast.isWaking -> "Turning on %s…".tr(name)
        cast.sending != null -> "Sending to %s…".tr(name)
        // Given up for now: why, and what to do.
        cast.phase == CastCenter.Phase.LOST && cast.problem != null -> cast.problem!!.tr()
        cast.phase == CastCenter.Phase.LOST || cast.phase == CastCenter.Phase.CONNECTING -> "Reconnecting to %s…".tr(name)
        cast.state.status == "failed" -> cast.state.error ?: "Couldn't play".tr()
        cast.state.status == "loading" -> "Opening on %s…".tr(name)
        cast.state.status == "paused" -> "Paused on %s".tr(name)
        else -> "Playing on %s".tr(name)
    }
}

/** The phone as the TV's remote. */
@Composable
private fun CastRemote(cast: CastCenter) {
    val router = Env.router
    val target = cast.current?.target ?: cast.sending ?: return
    val state = cast.state
    var now by remember { mutableDoubleStateOf(cast.position()) }
    var dragging by remember { mutableStateOf<Float?>(null) }
    LaunchedEffect(Unit) { while (true) { now = cast.position(); delay(500) } }
    BackHandler { router.showingRemote = false }
    Column(Modifier.fillMaxSize().statusBarsPadding().navigationBarsPadding().padding(horizontal = 24.dp, vertical = 8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            RoundIconButton(Icons.Rounded.KeyboardArrowDown, "Close") { router.showingRemote = false }
            Text(castStatus(cast), Modifier.weight(1f).padding(horizontal = 12.dp), textAlign = TextAlign.Center, color = Theme.secondaryText, maxLines = 2)
            CastButton()
        }
        Spacer(Modifier.weight(1f))
        RemoteImage(target.episode?.thumbnail ?: target.item.background ?: target.item.poster, Modifier.widthIn(max = 520.dp).fillMaxWidth().aspectRatio(16f / 9f).clip(RoundedCornerShape(24.dp)))
        Spacer(Modifier.height(24.dp))
        Text(target.item.name, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold, textAlign = TextAlign.Center, maxLines = 2, overflow = TextOverflow.Ellipsis)
        target.episode?.let { Text("${it.code} · ${it.title}", color = Theme.secondaryText, textAlign = TextAlign.Center, maxLines = 2, overflow = TextOverflow.Ellipsis) }
        Spacer(Modifier.height(18.dp))
        val duration = state.duration
        val shown = dragging?.toDouble() ?: now.coerceIn(0.0, maxOf(duration, 0.0))
        Column(Modifier.widthIn(max = 520.dp)) {
            Slider(if (duration > 0) shown.toFloat() else 0f, { dragging = it }, enabled = duration > 0, valueRange = 0f..maxOf(duration, 1.0).toFloat(),
                onValueChangeFinished = { dragging?.let { cast.seek(it.toDouble()); now = it.toDouble() }; dragging = null },
                colors = SliderDefaults.colors(thumbColor = Color.White, activeTrackColor = Theme.accent))
            Row {
                Text(clock(shown), fontSize = 12.sp, color = Theme.secondaryText)
                Spacer(Modifier.weight(1f))
                Text("-" + clock(maxOf(0.0, duration - shown)), fontSize = 12.sp, color = Theme.secondaryText)
            }
        }
        Spacer(Modifier.height(12.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(28.dp), verticalAlignment = Alignment.CenterVertically) {
            BigButton(Icons.Rounded.Replay10, "Back 10 Seconds", 56) { cast.skip(-10.0); now = cast.position() }
            BigButton(if (state.status == "paused") Icons.Rounded.PlayArrow else Icons.Rounded.Pause, "Play or Pause", 84) { cast.togglePlay() }
            BigButton(Icons.Rounded.Forward10, "Ahead 10 Seconds", 56) { cast.skip(10.0); now = cast.position() }
        }
        Spacer(Modifier.height(22.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(14.dp), verticalAlignment = Alignment.CenterVertically) {
            TrackMenu(Icons.Rounded.VolumeUp, "Audio", state.audio, state.audioOn, off = false) { track -> track?.let(cast::selectAudio) }
            TrackMenu(Icons.Rounded.Subtitles, "Subtitles", state.subtitles, state.subtitleOn, off = true) { cast.selectSubtitles(it) }
            SpeedMenu(state.rate.toFloat()) { cast.changeRate(it) }
            if (state.nextReady || cast.upcoming != null) RoundIconButton(Icons.Rounded.SkipNext, "Next Episode") { cast.playNext() }
            RoundIconButton(Icons.Rounded.Stop, "Stop") { cast.stop(); router.showingRemote = false }
        }
        Spacer(Modifier.weight(1f))
    }
}

@Composable
private fun BigButton(icon: ImageVector, description: String, size: Int, onClick: () -> Unit) {
    Box(Modifier.size(size.dp).glass(CircleShape).focusCard(CircleShape, onClick), contentAlignment = Alignment.Center) {
        Icon(icon, description.tr(), Modifier.size((size / 2).dp))
    }
}

@Composable
private fun TrackMenu(icon: ImageVector, title: String, tracks: List<CastTrack>, selected: String?, off: Boolean, pick: (CastTrack?) -> Unit) {
    var open by remember { mutableStateOf(false) }
    if (tracks.isEmpty()) return
    Box {
        RoundIconButton(icon, title) { open = true }
        DropdownMenu(open, { open = false }) {
            if (off) DropdownMenuItem({ Text("Off".tr()) }, { pick(null); open = false }, trailingIcon = { if (selected == null) Icon(Icons.Rounded.CheckCircle, null, tint = Theme.accent) })
            for (track in tracks) DropdownMenuItem({ Text(track.label) }, { pick(track); open = false },
                trailingIcon = { if (track.id == selected) Icon(Icons.Rounded.CheckCircle, null, tint = Theme.accent) })
        }
    }
}

@Composable
private fun SpeedMenu(rate: Float, pick: (Float) -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box {
        RoundIconButton(Icons.Rounded.Speed, "Speed") { open = true }
        DropdownMenu(open, { open = false }) {
            for (value in listOf(0.5f, 0.75f, 1f, 1.25f, 1.5f, 2f)) DropdownMenuItem({ Text(if (value == 1f) "Normal".tr() else rateLabel(value)) }, { pick(value); open = false },
                trailingIcon = { if (kotlin.math.abs(rate - value) < 0.01f) Icon(Icons.Rounded.CheckCircle, null, tint = Theme.accent) })
        }
    }
}

// On the TV

/** The code a new phone has to type, over whatever is on. */
@Composable
private fun CastCodeScreen() {
    val receiver = Env.stores.receiver?.observe() ?: return
    val pairing = receiver.pairing ?: return
    BackHandler { receiver.cancelPairing() }
    AlertDialog(onDismissRequest = { receiver.cancelPairing() },
        title = { Text("%s wants to play on this TV".tr(pairing.phone), textAlign = TextAlign.Center) },
        text = {
            Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Text("Type this code on the phone. Don't recognise it? Press Cancel.".tr(), textAlign = TextAlign.Center)
                Text(pairing.code.chunked(3).joinToString(" "), fontSize = 52.sp, fontWeight = FontWeight.Bold, fontFamily = FontFamily.Monospace, letterSpacing = 4.sp)
            }
        },
        confirmButton = { TextButton({ receiver.cancelPairing() }) { Text("Cancel".tr()) } })
}

/** From Android 17, a TV asks once before phones on the Wi-Fi can reach it. */
@Composable
private fun AskForLocalNetwork() {
    val stores = Env.stores
    val context = LocalContext.current
    val settings = stores.settings.observe()
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { if (it) ReelApplication.instance.casting?.allowed() }
    LaunchedEffect(settings.setupFinished) {
        val receiver = stores.receiver ?: return@LaunchedEffect
        if (!settings.setupFinished || !receiver.isOn || receiver.askedForNetwork || !CastNetwork.needsPermission(context)) return@LaunchedEffect
        receiver.askedForNetwork = true
        permission.launch(CastNetwork.PERMISSION)
    }
}

/** Settings on the TV: whether phones may play here, and which. */
@Composable
fun CastPhonesScreen() {
    val receiver = Env.stores.receiver?.observe() ?: return
    val context = LocalContext.current
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { if (it) ReelApplication.instance.casting?.allowed() }
    FormPage("Phones") {
        FormSection(footer = "On the phone, open Reel on the same Wi-Fi and tap the TV button. This TV shows a code once for each new phone. It never gets a debrid key: the phone sends the link of one video at a time, and it's forgotten when the video ends.") {
            ToggleRow("Play from phones", receiver.isOn, icon = Icons.Rounded.Cast) {
                receiver.isOn = it
                if (it) { receiver.start(); if (CastNetwork.needsPermission(context)) permission.launch(CastNetwork.PERMISSION) } else receiver.stop()
            }
        }
        if (receiver.phones.isNotEmpty()) FormSection("Paired Phones", "Select a phone to remove it. It can't play here again until it's paired again.") {
            receiver.phones.forEachIndexed { index, phone ->
                if (index > 0) FormDivider()
                FormRow(phone.name, icon = Icons.Rounded.PhoneAndroid, value = "Remove".tr(), onClick = { receiver.remove(phone) })
            }
        }
    }
}
