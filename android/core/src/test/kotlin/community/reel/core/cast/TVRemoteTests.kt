package community.reel.core.cast

import community.reel.core.freshPlatform
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.DataInputStream
import java.security.KeyStore
import java.security.cert.X509Certificate
import java.util.concurrent.CopyOnWriteArrayList
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509TrustManager

/** Turning a TV on, against a stand-in for the remote service an Android TV has built in. */
class TVRemoteTests {
    private val tv = TVRemote.Identity.make()
    private val servers = mutableListOf<SSLServerSocket>()
    private val heard = CopyOnWriteArrayList<String>()
    @Volatile private var shown: String? = null
    @Volatile private var isOn = false

    @Before fun setUp() { freshPlatform() }
    @After fun tearDown() { servers.forEach { it.close() } }

    private fun serve(talk: (SSLSocket, X509Certificate) -> Unit): Int {
        val keys = KeyStore.getInstance("PKCS12").apply { load(null); setKeyEntry("tv", tv.key, CharArray(0), arrayOf(tv.certificate)) }
        val managers = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(keys, CharArray(0)) }.keyManagers
        val anyone = object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>, type: String) {}
            override fun checkServerTrusted(chain: Array<out X509Certificate>, type: String) {}
            override fun getAcceptedIssuers() = emptyArray<X509Certificate>()
        }
        val server = SSLContext.getInstance("TLS").apply { init(managers, arrayOf(anyone), null) }.serverSocketFactory.createServerSocket(0) as SSLServerSocket
        server.needClientAuth = true
        servers += server
        Thread {
            while (!server.isClosed) runCatching {
                (server.accept() as SSLSocket).use { socket -> socket.startHandshake(); talk(socket, socket.session.peerCertificates.first() as X509Certificate) }
            }
        }.apply { isDaemon = true }.start()
        return server.localPort
    }

    private fun SSLSocket.say(message: ByteArray) { outputStream.write(Proto().apply { varint(message.size.toLong()) }.done() + message); outputStream.flush() }
    private fun SSLSocket.hear(): Proto.Fields {
        val size = Proto.varint(inputStream) ?: throw java.io.EOFException()
        return Proto.Fields.of(ByteArray(size.toInt()).also { DataInputStream(inputStream).readFully(it) })
    }

    /** The code a TV shows: a check byte, then two random ones. */
    private fun code(client: X509Certificate): String {
        for (check in 0..255) { val code = "%02XA7F0".format(check); if (TVRemote.secret(client, tv.certificate, code) != null) return code }
        error("no code")
    }

    private fun pairingPort() = serve { socket, client ->
        val request = socket.hear()
        assertEquals("atvremote", request.message(10)?.text(1))
        heard += "pair ${request.message(10)?.text(2)}"
        socket.say(TVRemote.outer { message(11) {} })
        assertEquals(6L, socket.hear().message(20)?.message(1)?.number(2))
        socket.say(TVRemote.outer { message(20) {} })
        assertEquals(1L, socket.hear().message(30)?.number(2))
        shown = code(client)
        socket.say(TVRemote.outer { message(31) {} })
        val proof = socket.hear().message(40)?.bytes(1)
        assertArrayEquals(TVRemote.secret(client, tv.certificate, shown!!), proof)
        socket.say(TVRemote.outer { message(41) { bytes(1, proof!!) } })
    }

    private fun remotePort(features: Long = 639) = serve { socket, _ ->
        socket.say(TVRemote.proto { message(1) { number(1, features); message(2) { text(1, "TV") } } })
        heard += "features ${socket.hear().message(1)?.number(1)}"
        socket.say(TVRemote.proto { message(2) {} })
        heard += "active ${socket.hear().message(2)?.number(1)}"
        socket.say(TVRemote.proto { message(8) { number(1, 7) } })
        heard += "pong ${socket.hear().message(9)?.number(1)}"
        // As a TV writes "off": a field left at its default isn't written at all.
        socket.say(TVRemote.proto { message(40) { if (isOn) number(1, 1) } })
        while (true) {
            val message = socket.hear()
            message.message(10)?.let { heard += "key ${it.number(1)}"; isOn = true; socket.say(TVRemote.proto { message(40) { number(1, 1) } }) }
            message.message(90)?.let { heard += "open ${it.text(1)}" }
        }
    }

    @Test fun itPairsThenTurnsTheTVOnAndOpensReel() = runBlocking {
        val remote = TVRemote(pairingPort(), remotePort())
        val pairing = remote.begin("127.0.0.1", "Test phone")
        // Typed in small letters, as a phone keyboard may.
        val pinned = remote.finish(pairing, shown!!.lowercase())
        assertEquals(TVRemote.fingerprint(tv.certificate), pinned)
        remote.open("127.0.0.1", pinned)
        assertEquals(listOf("pair Test phone", "features 611", "active 611", "pong 7", "key 26", "open reel://cast"), heard.toList())
        // Already on: the power key would turn it off.
        heard.clear()
        remote.open("127.0.0.1", pinned)
        assertTrue(heard.none { it.startsWith("key") } && heard.last() == "open reel://cast")
    }

    @Test fun aWrongCodeIsCaughtBeforeItIsSent() = runBlocking {
        val remote = TVRemote(pairingPort(), 0)
        val pairing = remote.begin("127.0.0.1", "Test phone")
        val wrong = if (shown!!.startsWith("00")) "01A7F0" else "00A7F0"
        assertEquals(CastException.Why.WRONG_CODE, (runCatching { remote.finish(pairing, wrong) }.exceptionOrNull() as CastException).why)
    }

    @Test fun anotherDeviceAtTheSameAddressIsRefused() = runBlocking {
        val remote = TVRemote(0, remotePort())
        assertNotNull(runCatching { remote.open("127.0.0.1", "someone else") }.exceptionOrNull())
        assertTrue(heard.isEmpty())
    }

    @Test fun aTVThatCannotOpenAppsSaysSo() = runBlocking {
        val remote = TVRemote(0, remotePort(features = 3))
        assertEquals(CastException.Why.REFUSED, (runCatching { remote.open("127.0.0.1", TVRemote.fingerprint(tv.certificate)) }.exceptionOrNull() as CastException).why)
    }

    @Test fun theIdentityIsKeptAndItsCertificateIsSound() {
        val first = TVRemote.Identity.load()
        assertEquals(first.certificate, TVRemote.Identity.load().certificate)
        first.certificate.verify(first.certificate.publicKey)
        first.certificate.checkValidity()
        assertEquals(3, first.certificate.version)
        // What TVs expect of an authority they keep.
        assertEquals(0, first.certificate.basicConstraints)
        assertEquals("CN=" + first.certificate.subjectAlternativeNames.single()[1], first.certificate.subjectX500Principal.name)
        assertNull(TVRemote.secret(first.certificate, tv.certificate, "12345"))
        assertNull(TVRemote.secret(first.certificate, tv.certificate, "GGGGGG"))
    }
}
