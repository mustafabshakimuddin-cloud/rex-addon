package community.reel.core.cast

import community.reel.core.AppConfig
import community.reel.core.AppLog
import community.reel.core.Observed
import community.reel.core.Platform
import community.reel.core.now
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.time.Instant
import java.util.concurrent.atomic.AtomicInteger

/**
 * The TV's side of casting: takes connections from paired phones while Reel is open, hands what
 * they send to the player, and tells them how it goes. It holds one video's link (and the next
 * one's) in memory while that plays, and nothing that could make another.
 */
class CastReceiver(private val tvName: () -> String, private val dice: CastDice = CastDice.real) : Observed() {
    data class Pairing(val phone: String, val code: String)

    private val pairings = CastPairings(CastPairings.PHONES)
    private val held = CastHeld()

    /** Shown over everything while a new phone pairs. */
    var pairing: Pairing? = null; private set(value) { field = value; changed() }
    private var pairingChannel: CastChannel? = null
    private var pairingSocket: Socket? = null

    /** Which TV this is, for phones that look for it on the network. */
    val id: String get() = pairings.myID

    /** The phones that may play here, for Settings. */
    val phones: List<CastPeer> get() = pairings.peers

    /** Whether phones can play here at all. */
    var isOn: Boolean = Platform.defaults.bool(ON) ?: true
        set(value) {
            if (field == value) return
            field = value
            Platform.defaults.putBool(ON, value)
            if (!value) closeAll()
            changed()
        }

    /** Android 17's question about the local network was put once; Settings asks again. */
    var askedForNetwork: Boolean
        get() = Platform.defaults.bool(ASKED) ?: false
        set(value) = Platform.defaults.putBool(ASKED, value)

    /** What a phone sent and the TV plays now; its link goes with it when it stops. */
    var playing: CastPlay? = null; private set
    var next: CastPlay? = null; private set
    /** The phone said this is the last episode, or a film: nothing follows. */
    var isLast = false; private set
    private var owner: String? = null
    /** The video that came from [next]: its link waited here, so it may have expired before it was opened. */
    var sentAhead: String? = null; private set

    /** Opens the player with this. */
    var onPlay: ((CastPlay) -> Unit)? = null
    /** Closes the player. */
    var onStop: (() -> Unit)? = null
    /** Pause, seek and the rest, for the player on screen. */
    var onCommand: ((CastMessage) -> Unit)? = null

    /** The port phones connect to, while listening. */
    var port: Int? = null; private set(value) { field = value; changed() }

    private var server: ServerSocket? = null
    private val open = mutableMapOf<String, CastConnection>()
    private val strangers = AtomicInteger()
    private var state = CastState()
    private var lastHeldAt = 0.0
    private var failures = emptyList<Instant>()
    private data class Need(val id: String, val what: String, val answer: CompletableDeferred<CastMessage>)
    private var need: Need? = null
        set(value) { field = value; changed() }
    /** The player waits for something only the phone can send. */
    val waitsForPhone: Boolean get() = need != null

    val connectedPhone: String? get() = owner?.takeIf { it in open }?.let { pairings.peer(it)?.name }

    // Listening

    fun start() {
        if (server != null || !isOn) return
        val socket = ServerSocket()
        server = socket
        Platform.scope.launch(Dispatchers.IO) {
            try {
                socket.reuseAddress = true
                // The same port each time when it's free, so a phone finds the TV without asking the network.
                runCatching { socket.bind(InetSocketAddress(PORT)) }.onFailure { socket.bind(InetSocketAddress(0)) }
                withContext(Platform.main) { if (server === socket) port = socket.localPort }
                while (!socket.isClosed) {
                    val phone = socket.accept()
                    if (strangers.incrementAndGet() > MAX_STRANGERS) {
                        strangers.decrementAndGet()
                        runCatching { phone.close() }
                        continue
                    }
                    launch {
                        var counted = true
                        fun settled() { if (counted) { counted = false; strangers.decrementAndGet() } }
                        try {
                            greet(phone, ::settled)
                        } catch (e: IOException) {
                            runCatching { phone.close() }
                        } catch (e: java.security.GeneralSecurityException) {
                            runCatching { phone.close() }
                        } finally {
                            settled()
                        }
                    }
                }
            } catch (e: IOException) {
                if (!socket.isClosed) AppLog.record("Phone to TV", e)
            } finally {
                runCatching { socket.close() }
                withContext(kotlinx.coroutines.NonCancellable + Platform.main) { if (server === socket) { server = null; port = null } }
            }
        }
    }

    fun stop() {
        val socket = server
        server = null
        port = null
        runCatching { socket?.close() }
        closeAll()
    }

    private fun closeAll() {
        cancelPairing()
        open.values.toList().forEach { it.finish(CastMessage("bye")) }
        open.clear()
    }

    private suspend fun greet(socket: Socket, settled: () -> Unit) {
        socket.tcpNoDelay = true
        socket.soTimeout = CastConnection.HELLO_MS
        val frames = CastFrames(socket.getInputStream(), socket.getOutputStream())
        val raw = frames.read(CastFrames.HELLO_LIMIT)
        val hello = CastHello.decode(raw)
        val id = hello.id?.takeIf { it.length in 8..64 } ?: throw CastException.protocol()
        fun refuse(why: String) { CastHandshake.refuse(frames, why); throw CastException.refused(why) }
        if (hello.reel != CastHello.VERSION) refuse("version")
        if (!isOn) refuse("off")
        val channel: CastChannel
        if (hello.want == "connect") {
            val key = withContext(Platform.main) { pairings.key(id) } ?: return refuse("unknown")
            channel = CastHandshake.answer(frames, raw, hello, pairings.myID, tvName(), key, dice)
        } else {
            val code = CastCrypto.code()
            val name = CastPairings.clean(hello.name, "Phone")
            val refusal = withContext(Platform.main) { claimPairing(Pairing(name, code), socket) }
            if (refusal != null) refuse(refusal)
            try {
                socket.soTimeout = CastConnection.PAIRING_MS
                channel = CastHandshake.answer(frames, raw, hello, pairings.myID, tvName(), null, dice)
                pairingChannel = channel
                val key = CastHandshake.proveTV(channel, code, dice)
                withContext(Platform.main) {
                    // Cancelled on the TV in the last moment: that wins.
                    if (pairingSocket !== socket) throw CastException.closed()
                    pairings.add(CastPeer(id, name), key)
                    failures = emptyList()
                }
                channel.send(CastMessage("paired"))
            } catch (e: Exception) {
                withContext(Platform.main) { failures = recentFailures() + now() }
                throw e
            } finally {
                withContext(kotlinx.coroutines.NonCancellable + Platform.main) { endPairing(socket) }
            }
        }
        channel.send(CastMessage("ready", name = tvName(), version = AppConfig.version))
        // The first message that opens proves this phone holds the key; until then it gets nothing.
        val first = channel.receive()
        channel.trust()
        settled()
        val connection = CastConnection(socket, channel, id)
        withContext(Platform.main) {
            if (pairings.peer(id) == null || !isOn) { connection.close(); return@withContext }
            open.put(id, connection)?.close()
            connection.send(CastMessage("state", state = stateFor(id)))
            held.of(id).takeIf { it.isNotEmpty() }?.let { connection.send(CastMessage("seen", seen = it)) }
            if (id == owner) need?.let { connection.send(CastMessage("need", id = it.id, what = it.what)) }
            changed()
            connection.start(listOf(first), { handle(it, connection) }) {
                if (open[id] === connection) open.remove(id)
                changed()
            }
        }
    }

    // Pairing

    private fun recentFailures() = failures.filter { it.isAfter(now().minusSeconds(PAUSE_SECONDS)) }

    private fun claimPairing(request: Pairing, socket: Socket): String? {
        if (pairing != null) return "busy"
        if (recentFailures().size >= MAX_FAILURES) return "later"
        pairingSocket = socket
        pairing = request
        return null
    }

    private fun endPairing(socket: Socket) {
        if (pairingSocket !== socket) return
        pairingSocket = null
        pairingChannel = null
        pairing = null
    }

    /** Cancel on the TV's code screen. */
    fun cancelPairing() {
        val socket = pairingSocket ?: return
        val channel = pairingChannel
        endPairing(socket)
        Platform.scope.launch(Dispatchers.IO) {
            runCatching { channel?.send(CastMessage("cancel")) }
            runCatching { socket.close() }
        }
    }

    fun remove(phone: CastPeer) {
        pairings.remove(phone.id)
        held.forget(phone.id)
        open.remove(phone.id)?.finish(CastMessage("bye", what = "forget"))
        changed()
    }

    // What phones ask for

    private fun handle(message: CastMessage, from: CastConnection) {
        val id = from.peerID
        when (message.t) {
            "ping" -> from.send(CastMessage("pong"))
            "bye" -> {
                if (message.what == "forget") { pairings.remove(id); held.forget(id) }
                if (open[id] === from) open.remove(id)
                from.close()
                changed()
            }
            "got" -> held.collected(id, (message.got ?: emptyList()).filter { it != playing?.target?.videoID || !state.isActive })
            "play" -> {
                val play = message.play?.takeIf { plays(it.url) } ?: return
                // Sent again after a dropped connection, and it's already on.
                if (play.id == playing?.id && id == owner) { from.send(CastMessage("state", state = stateFor(id))); return }
                answerNeed(null)
                owner = id
                next = null
                isLast = play.target.episode == null
                playing = play
                report(CastState("loading", id = play.id, videoID = play.target.videoID, title = play.target.displayTitle, at = play.at))
                onPlay?.invoke(play)
                changed()
            }
            // The rest is only for the phone whose video is on.
            else -> if (id == owner) handleOwner(message)
        }
    }

    private fun handleOwner(message: CastMessage) {
        val current = playing?.id
        when (message.t) {
            "next" -> if (message.id == current) message.play?.takeIf { plays(it.url) }?.let {
                next = it
                report(state)
                changed()
                if (need?.what == "next") answerNeed(message)
            }
            "nonext" -> if (message.id == current) {
                if (message.what == "last") isLast = true
                if (need?.what == "next") answerNeed(message)
            }
            "link", "nolink" -> if (message.id == need?.id && need?.what == "link") answerNeed(message)
            "do" -> if (message.id == current) {
                if (message.what == "stop") onStop?.invoke() else onCommand?.invoke(message)
            }
        }
    }

    private fun plays(url: String) = url.startsWith("https://") || url.startsWith("http://")

    // What the player asks for and tells

    private fun answerNeed(message: CastMessage?) {
        val waiting = need ?: return
        need = null
        waiting.answer.complete(message ?: CastMessage("gone"))
    }

    private suspend fun ask(id: String, what: String): CastMessage {
        answerNeed(null)
        val request = Need(id, what, CompletableDeferred())
        need = request
        owner?.let { open[it] }?.send(CastMessage("need", id = id, what = what))
        try {
            return request.answer.await()
        } finally {
            if (need === request) need = null
        }
    }

    /** A working link for the video that's on, from the phone. Waits for the phone to come back if it's away. */
    suspend fun freshLink(): String {
        val id = playing?.id ?: throw CastException.closed()
        val answer = ask(id, "link")
        return answer.url?.takeIf(::plays) ?: throw CastException(CastException.Why.REFUSED, answer.why?.take(200) ?: "Your phone couldn't get this release again. Pick another on the phone.")
    }

    /**
     * Has the phone send the episode after this one, if it isn't here yet. Waits for the phone to
     * come back if it's away. False when nothing follows; an error says why it can't play.
     */
    suspend fun waitForNext(): Boolean {
        if (next != null) return true
        val id = playing?.id ?: return false
        val answer = ask(id, "next")
        if (answer.t == "next") return true
        if (answer.what == "last" || answer.t == "gone") return false
        throw CastException(CastException.Why.REFUSED, answer.why?.take(200) ?: "The next episode isn't ready to play. Pick a release on your phone.")
    }

    /** Plays the next episode the phone sent. */
    fun playNext(): Boolean {
        val play = next ?: return false
        next = null
        isLast = false
        playing = play
        sentAhead = play.id
        report(CastState("loading", id = play.id, videoID = play.target.videoID, title = play.target.displayTitle, at = play.at))
        onPlay?.invoke(play)
        changed()
        return true
    }

    /** How the video is going, from the player: a few times a minute, and on every change. */
    fun report(update: CastState) {
        val play = playing ?: return
        if (update.id != play.id) return
        state = update.copy(nextReady = next != null)
        val phone = owner
        val moved = kotlin.math.abs(update.at - lastHeldAt) >= HOLD_EVERY || update.status != "playing"
        if (phone != null && moved && update.duration > 0 && update.at > 0) {
            lastHeldAt = update.at
            held.note(phone, CastSeen(play.target, update.at, update.duration, now().toEpochMilli() / 1000.0))
        }
        for ((id, connection) in open) connection.send(CastMessage("state", state = stateFor(id)))
    }

    /** The player closed: the link goes, the phone gets the last position. */
    fun ended(id: String) {
        if (playing?.id != id) return
        report(state.copy(status = "stopped"))
        val phone = owner
        if (phone != null) open[phone]?.let { connection ->
            held.of(phone).takeIf { it.isNotEmpty() }?.let { connection.send(CastMessage("seen", seen = it)) }
        }
        answerNeed(null)
        playing = null
        next = null
        state = CastState()
        changed()
    }

    private fun stateFor(phone: String): CastState =
        if (phone == owner || !state.isActive) state.copy(mine = phone == owner)
        else CastState(status = state.status, mine = false, title = state.title)

    companion object {
        private const val ON = "cast.on"
        private const val ASKED = "cast.askedForNetwork"
        const val PORT = 47815
        const val SERVICE = "_reel._tcp"
        private const val MAX_STRANGERS = 8
        private const val MAX_FAILURES = 5
        private const val PAUSE_SECONDS = 600L
        /** Seconds of video between notes of the position. */
        private const val HOLD_EVERY = 10.0
    }
}
