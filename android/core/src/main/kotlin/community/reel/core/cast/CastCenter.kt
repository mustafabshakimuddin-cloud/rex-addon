package community.reel.core.cast

import community.reel.core.AppLog
import community.reel.core.AppSettings
import community.reel.core.Episode
import community.reel.core.HTTP
import community.reel.core.JSONFile
import community.reel.core.Languages
import community.reel.core.Library
import community.reel.core.Observed
import community.reel.core.PlaybackCenter
import community.reel.core.PlaybackErrors
import community.reel.core.PlaybackPlan
import community.reel.core.PlaybackTarget
import community.reel.core.Platform
import community.reel.core.PlayerSession
import community.reel.core.ProfileStore
import community.reel.core.ReelJson
import community.reel.core.SnapshotWriter
import community.reel.core.StreamSource
import community.reel.core.Trakt
import community.reel.core.ViewingChoice
import community.reel.core.ViewingPreferences
import community.reel.core.now
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.decodeFromJsonElement
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.util.UUID

/**
 * The phone's side of casting: finds and pairs with TVs, sends them what Play would have opened
 * here, and is their remote. The debrid accounts, the history and the search for the next episode
 * all stay on the phone; a TV gets one checked link at a time (see [CastLink]).
 */
class CastCenter(
    private val playback: PlaybackCenter, private val library: Library, private val settings: AppSettings,
    private val scrobble: (Trakt.ScrobbleAction, PlaybackTarget, Double, Double) -> Unit = { _, _, _, _ -> },
    private val dice: CastDice = CastDice.real,
    private val remote: TVRemote = TVRemote(),
) : Observed() {
    /** A TV with Reel open on this network. */
    data class Found(val id: String, val name: String, val host: String, val port: Int)

    enum class Phase { OFF, CONNECTING, CONNECTED, LOST }

    private val pairings = CastPairings(CastPairings.TVS)
    val pairedTVs: List<CastPeer> get() = pairings.peers

    /** What the network shows, kept up to date by the app while the picker is open or a TV is in use. */
    var found: List<Found> = emptyList()
        set(value) {
            field = value
            for (tv in value) if (pairings.peer(tv.id)?.let { it.host != tv.host || it.port != tv.port || it.name != tv.name } == true)
                pairings.update(tv.id) { it.copy(host = tv.host, port = tv.port, name = tv.name) }
            changed()
        }

    /** The TV everything plays on, until you go back to this phone. */
    var tv: CastPeer? = null; private set
    var phase = Phase.OFF; private set
    /** What went wrong with the connection, for the picker. */
    var problem: String? = null; private set
    /** The TV waiting for its code to be typed here. */
    var pairingWith: Found? = null; private set
    /** The code was typed and is being checked. */
    var checkingCode = false; private set
    private var typedCode: CompletableDeferred<String>? = null

    /** What is on its way to the TV: its link is being fetched and checked. */
    var sending: PlaybackTarget? = null; private set
    /** What the TV plays for this phone. */
    var current: Casting? = null; private set
    /** The TV's last word on how it's going, and when it came. */
    var state = CastState(); private set
    private var stateAt = 0L
    /** The episode after this one, once known. */
    var upcoming: Episode? = null; private set

    /** A video this phone sent: enough to renew its link, so it's kept on the phone in case the app closes. */
    @Serializable
    data class Casting(val id: String, val target: PlaybackTarget, val source: StreamSource, val url: String, val isCloud: Boolean = false,
                       val alternates: List<StreamSource> = emptyList()) {
        fun session(at: Double?) = PlayerSession(target, url, source, at, alternates, isLocal = isCloud, isCloud = isCloud)
    }

    @Serializable
    private data class Saved(val tv: String? = null, val current: Casting? = null, val next: Casting? = null,
                             /** Whose library each video sent belongs to, by video. */
                             val owners: Map<String, String> = emptyMap(),
                             /** When the TV was last used, in seconds since 1970. */
                             val usedAt: Long = 0)

    private val file = JSONFile.file("cast.json")
    private val writer = SnapshotWriter(file)
    private var saved = JSONFile.read(file) { ReelJson.decodeFromJsonElement<Saved>(it) } ?: Saved()
        set(value) { field = value; writer.schedule(0.5) { ReelJson.encodeToString(value) } }

    private var connection: CastConnection? = null
    private var linkJob: Job? = null
    private var sendJob: Job? = null
    private var nextJob: Job? = null
    /** Sent, or to be sent once connected, and not yet confirmed by the TV: whatever it says about anything else is old news. */
    private var unanswered: CastPlay? = null
    private var preparedAhead = false
    private var triedNext = false
    private var hasPlayed = false
    private var lastAction: Trakt.ScrobbleAction? = null
    private var lastCommit = now()

    /** The TV being set up for turning on, once it shows its second code. */
    var wakingSetUp: CastPeer? = null; private set
    private var wakingJob: Job? = null
    private var typedWakeCode: CompletableDeferred<String>? = null
    /** The TV is being turned on. */
    var isWaking = false; private set

    init {
        playback.playElsewhere = ::take
        // A video this phone sent may still be on: the TV is asked when the app comes back.
        saved.current?.let { current = it }
        saved.tv?.let { id -> tv = pairings.peer(id) }
        if (tv == null) current = null
    }

    /** Not used for an hour: Play goes back to this phone unless the TV still has something of ours on. */
    private val isStale: Boolean get() = now().epochSecond - saved.usedAt > STALE_AFTER

    private fun used() { if (now().epochSecond - saved.usedAt > 60) saved = saved.copy(usedAt = now().epochSecond) }

    val isOn: Boolean get() = tv != null
    val isPlaying: Boolean get() = current != null && state.isActive

    /** Where the TV is now: its last word, carried forward while it plays. */
    fun position(): Double {
        val moved = if (state.status == "playing") (System.nanoTime() - stateAt) / 1e9 * state.rate else 0.0
        val at = state.at + maxOf(0.0, moved)
        return if (state.duration > 0) at.coerceAtMost(state.duration) else at
    }

    // Choosing a TV

    fun choose(peer: CastPeer) {
        if (tv?.id == peer.id && phase != Phase.LOST && phase != Phase.OFF) return
        if (tv?.id != peer.id) { finishCurrent(); state = CastState() }
        tv = peer
        saved = saved.copy(tv = peer.id, usedAt = now().epochSecond)
        connect(peer, wake = true)
    }

    /** Back in the foreground: pick the TV up again, with whatever it kept for this phone. */
    fun resume() {
        val peer = tv ?: return
        if (connection?.isOpen == true || linkJob?.isActive == true) return
        if (isStale && current == null) { leave(); return }
        connect(peer)
    }

    /**
     * About to go to the background, where a phone may be paused: send the next episode's link now,
     * so the TV can carry on without it.
     */
    fun goingAway() {
        library.commitLive()
        if (isPlaying && !state.nextReady) prepareNext()
    }

    /** Stop using the TV. With [playHere], what it was playing carries on on this phone. */
    fun leave(playHere: Boolean = false) {
        val back = if (playHere && isPlaying) current?.session(position().takeIf { it > 5 }) else null
        if (isPlaying) command("stop")
        finishCurrent()
        disconnect()
        tv = null
        saved = saved.copy(tv = null)
        changed()
        if (back != null) playback.session = back
    }

    /** Unpairs: the TV forgets this phone too, if it's on. */
    fun forget(peer: CastPeer) {
        if (tv?.id == peer.id) {
            connection?.finish(CastMessage("bye", what = "forget"))
            connection = null
            leave()
        }
        pairings.remove(peer.id)
        changed()
    }

    private fun disconnect() {
        linkJob?.cancel()
        linkJob = null
        sendJob?.cancel()
        nextJob?.cancel()
        unanswered = null
        sending = null
        connection?.finish(CastMessage("bye"))
        connection = null
        phase = Phase.OFF
    }

    /** With [wake], a TV that doesn't answer is turned on first, if it was set up for that. */
    private fun connect(peer: CastPeer, wake: Boolean = false) {
        linkJob?.cancel()
        connection?.close()
        connection = null
        problem = null
        phase = Phase.CONNECTING
        changed()
        linkJob = Platform.scope.launch(Platform.main) {
            var tries = 0
            var mayWake = wake
            while (true) {
                val ended = CompletableDeferred<Unit>()
                try {
                    val known = pairings.peer(peer.id) ?: throw CastException.refused("unknown")
                    val key = pairings.key(peer.id) ?: throw CastException.refused("unknown")
                    val place = found.firstOrNull { it.id == peer.id }
                    val host = place?.host ?: known.host ?: throw IOException("The TV isn't on this network.")
                    val (socket, greeting) = open(host, place?.port ?: known.port) { CastHandshake.greet(it, pairings.myID, "", key, dice) }
                    if (greeting.tvID != peer.id) { runCatching { socket.close() }; throw IOException("Another device answered.") }
                    adopt(socket, greeting.channel, peer.id, ended)
                    tries = 0
                    ended.await()
                } catch (e: CancellationException) {
                    throw e
                } catch (e: CastException) {
                    if (e.why == CastException.Why.CLOSED) { tries += 1 } else {
                        if (e.why == CastException.Why.UNKNOWN_PHONE) pairings.remove(peer.id)
                        fail(e.message ?: "")
                        return@launch
                    }
                } catch (e: Exception) {
                    tries += 1
                }
                val pinned = pairings.peer(peer.id)?.remote
                if (mayWake && pinned != null) {
                    mayWake = false
                    turnOn(pairings.peer(peer.id) ?: peer, pinned)
                    continue
                }
                phase = Phase.LOST
                if (tries >= MAX_TRIES) { fail(problem ?: "%s didn't answer. Open Reel on it and check both are on the same Wi-Fi.".format(peer.name)); return@launch }
                changed()
                delay(minOf(5_000L, 500L * (1 + tries)))
            }
        }
    }

    /** Turns the TV on and opens Reel there. What it says about failing is kept for the screen; connecting goes on. */
    private suspend fun turnOn(peer: CastPeer, pinned: String) {
        val host = found.firstOrNull { it.id == peer.id }?.host ?: peer.host ?: return
        isWaking = true
        changed()
        try {
            remote.open(host, pinned)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            AppLog.record("Turn on ${peer.name}", e)
            problem = if (e is CastException) e.message else "%s couldn't be turned on from here. Turn it on and open Reel there.".format(peer.name)
        } finally {
            isWaking = false
            changed()
        }
    }

    // Setting a TV up to be turned on

    /** Asks the TV's own remote service to pair, which shows a second code; [submitWakeCode] takes it. */
    fun setUpWaking(peer: CastPeer, phoneName: String) {
        cancelWakingSetUp()
        problem = null
        val typed = CompletableDeferred<String>()
        typedWakeCode = typed
        wakingJob = Platform.scope.launch(Platform.main) {
            var pairing: TVRemote.Pairing? = null
            try {
                val host = found.firstOrNull { it.id == peer.id }?.host ?: peer.host ?: throw IOException("no address")
                pairing = remote.begin(host, phoneName)
                wakingSetUp = peer
                changed()
                val code = typed.await()
                checkingCode = true
                changed()
                val pinned = remote.finish(pairing, code)
                pairings.update(peer.id) { it.copy(remote = pinned) }
                if (tv?.id == peer.id) tv = pairings.peer(peer.id)
            } catch (e: CancellationException) {
                pairing?.cancel()
                throw e
            } catch (e: Exception) {
                AppLog.record("Set up turning on ${peer.name}", e)
                problem = if (e is CastException) e.message else "%s doesn't let phones turn it on. You can still open Reel there yourself.".format(peer.name)
            }
            typedWakeCode = null
            wakingSetUp = null
            checkingCode = false
            changed()
        }
    }

    fun submitWakeCode(code: String) { typedWakeCode?.complete(code) }

    fun cancelWakingSetUp() {
        if (typedWakeCode == null) return
        wakingJob?.cancel()
        typedWakeCode = null
        wakingSetUp = null
        checkingCode = false
        changed()
    }

    private fun fail(message: String) {
        if (isStale) { leave(); return }
        phase = Phase.LOST
        problem = message
        sending = null
        // Something was meant to play there: say why it doesn't, wherever you are in the app.
        if (unanswered != null) { playback.errorMessage = message; finishCurrent() }
        if (tv?.let { pairings.peer(it.id) } == null) { tv = null; phase = Phase.OFF; saved = saved.copy(tv = null); finishCurrent() }
        changed()
    }

    private suspend fun <T> open(host: String, port: Int, greet: (CastFrames) -> T): Pair<Socket, T> {
        val socket = Socket()
        try {
            return withContext(Dispatchers.IO) {
                socket.tcpNoDelay = true
                socket.connect(InetSocketAddress(host, port), CONNECT_MS)
                socket.soTimeout = CastConnection.HELLO_MS
                socket to greet(CastFrames(socket.getInputStream(), socket.getOutputStream()))
            }
        } catch (e: Throwable) {
            runCatching { socket.close() }
            throw e
        }
    }

    /** The TV's first sealed message opens only if it has the pairing key, so nothing is said before that. */
    private suspend fun adopt(socket: Socket, channel: CastChannel, id: String, ended: CompletableDeferred<Unit>) {
        try {
            withContext(Dispatchers.IO) {
                val ready = channel.receive()
                if (ready.t != "ready") throw CastException.protocol()
                channel.trust()
                channel.send(CastMessage("hi", version = community.reel.core.AppConfig.version))
            }
        } catch (e: Throwable) {
            runCatching { socket.close() }
            throw e
        }
        val connection = CastConnection(socket, channel, id)
        this.connection = connection
        phase = Phase.CONNECTED
        problem = null
        connection.start(emptyList(), { if (this.connection === connection) handle(it) }) {
            if (this.connection === connection) this.connection = null
            ended.complete(Unit)
        }
        Platform.scope.launch(Platform.main) {
            while (connection.isOpen) { connection.send(CastMessage("ping")); delay(CastConnection.PING_MS) }
        }
        unanswered?.let { connection.send(CastMessage("play", play = it)) }
        changed()
    }

    // Pairing

    /** Asks a TV to pair. It shows a code, which [submit] takes. */
    fun pair(with: Found, phoneName: String) {
        cancelPairing()
        problem = null
        val typed = CompletableDeferred<String>()
        typedCode = typed
        linkJob?.cancel()
        connection?.finish(CastMessage("bye"))
        connection = null
        linkJob = Platform.scope.launch(Platform.main) {
            var socket: Socket? = null
            try {
                val (opened, greeting) = open(with.host, with.port) { CastHandshake.greet(it, pairings.myID, phoneName, null, dice) }
                socket = opened
                opened.soTimeout = CastConnection.PAIRING_MS
                pairingWith = with
                changed()
                val code = typed.await()
                checkingCode = true
                changed()
                val key = withContext(Dispatchers.IO) {
                    CastHandshake.provePhone(greeting.channel, code, dice).also {
                        if (greeting.channel.receive().t != "paired") throw CastException.protocol()
                    }
                }
                val peer = CastPeer(greeting.tvID, CastPairings.clean(greeting.tvName, "TV"), with.host, with.port)
                pairings.add(peer, key)
                endPairing()
                finishCurrent()
                state = CastState()
                tv = peer
                saved = saved.copy(tv = peer.id, usedAt = now().epochSecond)
                // The same connection carries on, now that both sides know each other.
                val ended = CompletableDeferred<Unit>()
                adopt(opened, greeting.channel, peer.id, ended)
                // Closed by the connection from here on: ending this job must not cut off its last words.
                socket = null
                ended.await()
                connect(peer)
            } catch (e: CancellationException) {
                socket?.let { runCatching { it.close() } }
                throw e
            } catch (e: Exception) {
                socket?.let { runCatching { it.close() } }
                endPairing()
                problem = if (e is CastException) e.message else "%s didn't answer. Open Reel on it and check both are on the same Wi-Fi.".format(with.name)
                phase = if (tv == null) Phase.OFF else Phase.LOST
                changed()
            }
        }
    }

    fun submit(code: String) { typedCode?.complete(code) }

    fun cancelPairing() {
        if (pairingWith == null && typedCode == null) return
        linkJob?.cancel()
        linkJob = null
        endPairing()
        changed()
        // The TV that was in use before is picked up again.
        resume()
    }

    private fun endPairing() {
        pairingWith = null
        checkingCode = false
        typedCode = null
    }

    // Sending

    /** Play, while a TV is chosen: it goes there. */
    private fun take(session: PlayerSession): Boolean {
        val tv = tv ?: return false
        if (session.isLocal && !session.isCloud) {
            playback.listNotice = "The copy saved on this phone can't play on %s. Pick a release to stream there.".format(tv.name)
            playback.chooseSource(session.target)
            return true
        }
        send(session)
        return true
    }

    /** From the player here to the TV, at the same place. */
    fun moveToTV(session: PlayerSession, at: Double) {
        playback.session = null
        take(session.copy(startAt = at.takeIf { it > 5 } ?: session.startAt))
    }

    private fun send(session: PlayerSession) {
        sendJob?.cancel()
        sending = session.target
        problem = null
        saved = saved.copy(usedAt = now().epochSecond)
        changed()
        sendJob = Platform.scope.launch(Platform.main) {
            try {
                val url = CastLink.forTV(session.url, session.source, settings)
                val casting = Casting(UUID.randomUUID().toString(), session.target, session.source, url, session.isCloud, session.alternates)
                finishCurrent()
                begin(casting)
                val play = play(casting, session.startAt ?: 0.0)
                state = CastState("loading", id = play.id, title = casting.target.displayTitle, at = play.at)
                stateAt = System.nanoTime()
                unanswered = play
                if (connection?.isOpen == true) connection?.send(CastMessage("play", play = play))
                else if (linkJob?.isActive != true || phase == Phase.LOST) connect(tv ?: return@launch, wake = true)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                AppLog.record("Send ${session.target.displayTitle}", e)
                val reason = PlaybackErrors.describe(e)
                if (session.isCloud || HTTP.isOffline(e)) playback.errorMessage = reason else playback.passOver(session, reason, settings)
            } finally {
                sending = null
                changed()
            }
        }
    }

    private fun play(casting: Casting, at: Double): CastPlay {
        val target = casting.target
        // A subtitle track picked for this series before wins over the rules for anime.
        val anime = library.isAnimeTitle(target.item) && ViewingPreferences.choice(target.item.id)?.subtitleLanguage == null
        val tracks = PlaybackPlan.tracks(target, settings, library)
        return CastPlay(casting.id, target.forTV(CastLink.secrets(settings)), casting.url, quality = casting.source.quality, release = casting.source.release,
            size = casting.source.size, fileBytes = casting.source.sizeBytes.takeIf { it > 0 }, at = at, audio = tracks.audio, subtitles = tracks.subtitles,
            rate = (ViewingPreferences.choice(target.item.id)?.rate ?: 1f).toDouble(), anime = anime, animeAudio = if (anime) settings.animeAudio.raw else null,
            autoNext = settings.autoPlayNext)
    }

    private fun begin(casting: Casting) {
        current = casting
        saved = saved.copy(current = casting, next = null,
            owners = ((saved.owners - casting.target.videoID).entries.toList().takeLast(100).associate { it.toPair() }) + (casting.target.videoID to ProfileStore.currentKeySuffix))
        preparedAhead = false
        triedNext = false
        hasPlayed = false
        lastAction = null
        upcoming = null
        nextJob?.cancel()
        if (casting.isCloud || casting.target.episode == null) return
        nextJob = Platform.scope.launch(Platform.main) {
            val next = PlaybackPlan.nextEpisode(casting.target, settings, library)
            if (current?.id != casting.id) return@launch
            upcoming = next
            if (next == null) connection?.send(CastMessage("nonext", id = casting.id, what = "last"))
            else playback.prefetch(PlaybackTarget(casting.target.item, next), settings, library, immediately = true, prepare = false)
            changed()
        }
    }

    /** Finds, checks and sends the next episode's link, well before it's needed. */
    private fun prepareNext(asked: Boolean = false) {
        val casting = current ?: return
        if (nextJob?.isActive == true && !asked) return
        nextJob?.cancel()
        triedNext = true
        nextJob = Platform.scope.launch(Platform.main) {
            fun none(what: String, why: String? = null) { connection?.send(CastMessage("nonext", id = casting.id, what = what, why = why)) }
            try {
                val episode = upcoming ?: PlaybackPlan.nextEpisode(casting.target, settings, library)
                if (current?.id != casting.id) return@launch
                upcoming = episode
                if (episode == null || casting.isCloud) { none("last"); return@launch }
                val target = PlaybackTarget(casting.target.item, episode)
                val ready = playback.readyNext(target, casting.session(null), settings, library) { url, source -> CastLink.forTV(url, source, settings) }
                if (current?.id != casting.id) return@launch
                if (ready == null) { if (asked) none("notready", "The next episode has no release that's ready to play. Pick one on your phone."); return@launch }
                val next = Casting(UUID.randomUUID().toString(), target, ready.source, ready.url, alternates = ready.alternates)
                saved = saved.copy(next = next, owners = saved.owners + (target.videoID to ProfileStore.currentKeySuffix))
                connection?.send(CastMessage("next", id = casting.id, play = play(next, 0.0)))
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                AppLog.record("Next for the TV", e)
                if (asked) none("notready", PlaybackErrors.describe(e))
            }
        }
    }

    // What the TV says

    private fun handle(message: CastMessage) {
        when (message.t) {
            "state" -> message.state?.let(::update)
            "seen" -> collect(message.seen ?: emptyList())
            "need" -> when (message.what) {
                "next" -> if (message.id == current?.id) prepareNext(asked = true)
                "link" -> renew(message.id ?: return)
            }
            "bye" -> if (message.what == "forget") {
                tv?.let { pairings.remove(it.id) }
                connection?.close()
                linkJob?.cancel()
                fail(CastException.refused("unknown").message ?: "")
            }
        }
    }

    private fun update(new: CastState) {
        val asked = unanswered
        if (asked != null) { if (new.id == asked.id) unanswered = null else return }
        // The TV moved on to the episode this phone had sent ahead.
        val next = saved.next
        if (new.mine && next != null && new.id == next.id && current?.id != next.id) {
            current?.let { ended -> markWatched(ended) }
            begin(next)
        }
        val casting = current
        if (casting == null || !new.mine || new.id != casting.id) {
            // Another phone took over, or the TV was closed and opened: nothing of ours is on.
            if (sending == null) finishCurrent()
            state = new
            stateAt = System.nanoTime()
            if (isStale && sending == null) leave() else changed()
            return
        }
        state = new
        stateAt = System.nanoTime()
        used()
        if (new.status == "playing" && !hasPlayed) {
            hasPlayed = true
            playback.playerStarted(casting.session(null))
        }
        record(casting, new)
        when (new.status) {
            "failed" -> if (!hasPlayed) {
                val at = new.at.takeIf { it > 5 }
                val reason = new.error ?: "The TV couldn't play that release."
                val session = casting.session(at)
                forgetCurrent()
                if (casting.isCloud) playback.errorMessage = reason
                else if (!playback.playerFailed(session, reason, at, offline = false, settings)) playback.passOver(session.copy(alternates = emptyList()), reason, settings)
            }
            "ended", "stopped" -> finishCurrent()
            "playing" -> {
                if (!triedNext && new.at > NEXT_AFTER) prepareNext()
                val upcoming = upcoming
                // As in the player here: with nothing ready, the next episode is fetched ahead from halfway.
                if (!preparedAhead && upcoming != null && !new.nextReady && new.duration > 0 && new.at / new.duration >= 0.5) {
                    preparedAhead = true
                    playback.prepareAhead(PlaybackTarget(casting.target.item, upcoming), settings, library)
                    prepareNext()
                }
            }
        }
        changed()
    }

    private fun record(casting: Casting, state: CastState) {
        if (casting.isCloud || state.duration <= 0) return
        if (state.at > 0) library.record(casting.target, state.at, state.duration, live = true)
        val action = when (state.status) {
            "playing" -> Trakt.ScrobbleAction.START
            "paused" -> Trakt.ScrobbleAction.PAUSE
            else -> null
        }
        if (action != null && action != lastAction) { lastAction = action; tellTrakt(action, casting, state.at, state.duration) }
        if (now().epochSecond - lastCommit.epochSecond >= COMMIT_EVERY) { lastCommit = now(); library.commitLive() }
    }

    private fun tellTrakt(action: Trakt.ScrobbleAction, casting: Casting, at: Double, duration: Double) {
        if (casting.isCloud || duration <= 0) return
        if (!settings.animeToTrakt && library.isAnimeTitle(casting.target.item)) return
        scrobble(action, casting.target, at, duration)
    }

    private fun markWatched(casting: Casting) {
        val duration = state.duration
        if (casting.isCloud || duration <= 0) return
        library.record(casting.target, duration, duration, live = true)
        if (lastAction != null) tellTrakt(Trakt.ScrobbleAction.STOP, casting, duration, duration)
        lastAction = null
        library.commitLive()
    }

    /** What the phone sent is over, on the TV or for this phone. */
    private fun finishCurrent() {
        val casting = current ?: return
        if (lastAction != null) tellTrakt(Trakt.ScrobbleAction.STOP, casting, state.at, state.duration)
        forgetCurrent()
        library.commitLive()
    }

    private fun forgetCurrent() {
        lastAction = null
        nextJob?.cancel()
        current = null
        upcoming = null
        unanswered = null
        saved = saved.copy(current = null, next = null)
    }

    /**
     * Where videos got to while this phone was away. A position newer than the phone's own counts;
     * one that belongs to another profile stays on the TV until that profile is back.
     */
    private fun collect(seen: List<CastSeen>) {
        val mine = seen.filter { (saved.owners[it.id] ?: ProfileStore.currentKeySuffix) == ProfileStore.currentKeySuffix }
        for (item in mine) {
            if (item.id.startsWith("cloud:")) continue
            // The phone knows the title in full; the TV had only what it needed to show.
            val target = current?.target?.takeIf { it.videoID == item.id } ?: saved.next?.target?.takeIf { it.videoID == item.id }
                ?: library.progress(item.target)?.target ?: item.target
            val known = library.progress(target)
            if (known != null && known.upNext != true && known.updatedAt.toEpochMilli() / 1000.0 >= item.seenAt) continue
            library.record(target, item.at, item.duration, live = true)
            val playingNow = state.isActive && current?.target?.videoID == item.id
            if (!playingNow && item.duration > 0 && item.at / item.duration >= Library.FINISHED_FRACTION && (settings.animeToTrakt || !library.isAnimeTitle(target.item)))
                scrobble(Trakt.ScrobbleAction.STOP, target, item.at, item.duration)
        }
        if (mine.isNotEmpty()) {
            library.commitLive()
            connection?.send(CastMessage("got", got = mine.map { it.id }))
        }
    }

    /** The TV's link stopped working: the same release again, checked again. */
    private fun renew(id: String) {
        val casting = listOfNotNull(current, saved.next).firstOrNull { it.id == id }
        if (casting == null) { connection?.send(CastMessage("nolink", id = id)); return }
        Platform.scope.launch(Platform.main) {
            try {
                val url = CastLink.forTV(playback.reconnect(casting.session(null), settings), casting.source, settings)
                if (current?.id == id) { current = casting.copy(url = url); saved = saved.copy(current = current) }
                connection?.send(CastMessage("link", id = id, url = url))
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                AppLog.record("Link for the TV", e)
                connection?.send(CastMessage("nolink", id = id, why = PlaybackErrors.describe(e)))
            }
        }
    }

    // The remote

    private fun command(what: String, value: Double? = null, track: String? = null) {
        val id = current?.id ?: return
        connection?.send(CastMessage("do", id = id, what = what, value = value, track = track))
    }

    /** Shows the change at once; the TV's next word settles it. */
    private fun show(change: CastState) { state = change; stateAt = System.nanoTime(); changed() }

    fun togglePlay() {
        val playing = state.status == "playing" || state.status == "buffering"
        command(if (playing) "pause" else "play")
        show(state.copy(status = if (playing) "paused" else "playing", at = position()))
    }

    fun seek(to: Double) {
        val at = if (state.duration > 0) to.coerceIn(0.0, state.duration) else maxOf(0.0, to)
        command("seek", at)
        show(state.copy(at = at))
    }

    fun skip(by: Double) = seek(position() + by)

    fun stop() {
        command("stop")
        finishCurrent()
        show(CastState())
    }

    fun changeRate(rate: Float) {
        command("rate", rate.toDouble())
        remember { it.copy(rate = rate) }
        show(state.copy(rate = rate.toDouble(), at = position()))
    }

    fun selectAudio(track: CastTrack) {
        command("audio", track = track.id)
        track.language?.let { language -> remember { it.copy(audioLanguage = Languages.codes(language).firstOrNull() ?: language) } }
        show(state.copy(audioOn = track.id, at = position()))
    }

    fun selectSubtitles(track: CastTrack?) {
        command("subtitles", track = track?.id)
        remember { it.copy(subtitleLanguage = track?.let { on -> on.language?.let { language -> Languages.codes(language).firstOrNull() ?: language } } ?: if (track == null) "" else it.subtitleLanguage) }
        show(state.copy(subtitleOn = track?.id, at = position()))
    }

    /** The next episode now: the TV has it already, or this phone finds it as Up Next would. */
    fun playNext() {
        val casting = current ?: return
        if (state.nextReady) { command("next"); return }
        val next = upcoming ?: return
        markWatched(casting)
        playback.playNext(PlaybackTarget(casting.target.item, next), casting.session(null), settings, library)
    }

    /** What you pick here is remembered for the title, as it is in the player. */
    private fun remember(change: (ViewingChoice) -> ViewingChoice) {
        val casting = current?.takeIf { !it.isCloud } ?: return
        val title = casting.target.item.id
        ViewingPreferences.store(change(ViewingPreferences.choice(title) ?: ViewingChoice()).copy(updatedAt = now()), title)
    }

    companion object {
        private const val CONNECT_MS = 5_000
        private const val MAX_TRIES = 20
        /** Seconds into an episode before the next one's link is fetched. */
        private const val NEXT_AFTER = 60.0
        private const val COMMIT_EVERY = 60L
        private const val STALE_AFTER = 3600L
    }
}
