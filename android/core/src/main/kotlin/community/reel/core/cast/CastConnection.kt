package community.reel.core.cast

import community.reel.core.Platform
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.net.Socket

/**
 * One paired connection, once both sides have shown they hold the key. Messages arrive on the main
 * thread in order; sending never waits.
 */
class CastConnection(private val socket: Socket, private val channel: CastChannel, val peerID: String) {
    private val outgoing = Channel<CastMessage>(256, BufferOverflow.DROP_OLDEST)
    private var jobs = emptyList<Job>()
    @Volatile var isOpen = true; private set

    fun send(message: CastMessage) { if (isOpen) outgoing.trySend(message) }

    fun start(first: List<CastMessage> = emptyList(), onMessage: suspend (CastMessage) -> Unit, onClosed: suspend () -> Unit) {
        socket.soTimeout = SILENCE_MS
        val writer = Platform.scope.launch(Dispatchers.IO) {
            try {
                for (message in outgoing) channel.send(message)
            } catch (e: java.io.IOException) {
                close()
            }
        }
        val reader = Platform.scope.launch(Dispatchers.IO) {
            try {
                for (message in first) withContext(Platform.main) { onMessage(message) }
                while (isOpen) {
                    val message = channel.receive()
                    withContext(Platform.main) { onMessage(message) }
                }
            } catch (_: java.io.IOException) {
                // Silent too long, gone, or out of step: either way this connection is over.
            } finally {
                close()
                withContext(kotlinx.coroutines.NonCancellable + Platform.main) { onClosed() }
            }
        }
        jobs = listOf(writer, reader)
    }

    /**
     * Sends what is waiting, then closes. The other side hangs up first: closing with something of
     * theirs still unread would throw away what was just sent.
     */
    fun finish(last: CastMessage) {
        outgoing.trySend(last)
        outgoing.close()
        Platform.scope.launch(Dispatchers.IO) {
            kotlinx.coroutines.withTimeoutOrNull(1500) { jobs.firstOrNull()?.join() }
            runCatching { socket.shutdownOutput() }
            kotlinx.coroutines.withTimeoutOrNull(1500) { jobs.lastOrNull()?.join() }
            close()
        }
    }

    fun close() {
        isOpen = false
        outgoing.close()
        runCatching { socket.close() }
    }

    companion object {
        const val HELLO_MS = 10_000
        const val PAIRING_MS = 120_000
        /** The phone says something every few seconds, so a longer silence means it's gone. */
        const val SILENCE_MS = 20_000
        const val PING_MS = 5_000L
    }
}
