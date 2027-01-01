package community.reel.core.cast

import community.reel.core.Platform
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.math.BigInteger
import java.net.InetSocketAddress
import java.net.Socket
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.Principal
import java.security.PrivateKey
import java.security.Signature
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.interfaces.RSAPublicKey
import java.security.spec.PKCS8EncodedKeySpec
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509TrustManager

/**
 * Turns an Android TV on and opens Reel there, through the remote service that Android TVs and
 * Google TVs have built in (the one Google's own remote app uses). Google doesn't document it for
 * other apps, so some TVs refuse it. It needs a pairing of its own, with a code the TV shows.
 *
 * The messages follow what the open source androidtvremote2 (Apache-2.0,
 * github.com/tronikos/androidtvremote2) and its sources worked out; the code here is Reel's.
 */
class TVRemote(private val pairingPort: Int = 6467, private val remotePort: Int = 6466) {
    /** Who this phone is to a TV's remote service: a key and a certificate it signed itself. */
    class Identity(val key: PrivateKey, val certificate: X509Certificate) {
        companion object {
            private const val KEY = "cast.remote.key"
            private const val CERTIFICATE = "cast.remote.certificate"

            fun load(): Identity {
                val key = Platform.secrets.read(KEY)
                val certificate = Platform.secrets.read(CERTIFICATE)
                if (key != null && certificate != null) runCatching {
                    return Identity(KeyFactory.getInstance("RSA").generatePrivate(PKCS8EncodedKeySpec(key.unbase64())), parse(certificate.unbase64()))
                }
                return make().also {
                    Platform.secrets.write(it.key.encoded.base64(), KEY)
                    Platform.secrets.write(it.certificate.encoded.base64(), CERTIFICATE)
                }
            }

            fun make(): Identity {
                val pair = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
                val name = "reel-" + CastCrypto.random(6).joinToString("") { "%02x".format(it) }
                return Identity(pair.private, parse(SelfSigned.certificate(name, pair.public.encoded, Instant.now()) { body ->
                    Signature.getInstance("SHA256withRSA").run { initSign(pair.private); update(body); sign() }
                }))
            }

            private fun parse(der: ByteArray) = CertificateFactory.getInstance("X.509").generateCertificate(der.inputStream()) as X509Certificate
        }
    }

    /** Set up between [begin] and [finish]: the TV is showing its code. */
    class Pairing internal constructor(internal val line: Line, internal val identity: Identity) {
        fun cancel() = line.close()
    }

    /** Asks the TV to show its code: six characters, 0 to 9 and A to F. */
    suspend fun begin(host: String, phoneName: String): Pairing = withContext(Dispatchers.IO) {
        val identity = Identity.load()
        val line = connect(host, pairingPort, identity, pinned = null, PAIRING_MS)
        try {
            line.write(outer { message(10) { text(1, "atvremote"); text(2, phoneName) } })
            line.expect(11)
            val encoding: Proto.() -> Unit = { number(1, 3); number(2, 6) }  // hexadecimal, six of them
            line.write(outer { message(20) { message(1, encoding); number(3, 1) } })
            line.expect(20)
            line.write(outer { message(30) { message(1, encoding); number(2, 1) } })
            line.expect(31)
            Pairing(line, identity)
        } catch (e: Throwable) {
            line.close()
            throw e
        }
    }

    /** Finishes with the code typed. What comes back identifies the TV from then on. */
    suspend fun finish(pairing: Pairing, code: String): String = withContext(Dispatchers.IO) {
        try {
            val secret = secret(pairing.identity.certificate, pairing.line.server, code) ?: throw wrongCode()
            pairing.line.write(outer { message(40) { bytes(1, secret) } })
            pairing.line.expect(41)
            fingerprint(pairing.line.server)
        } finally {
            pairing.line.close()
        }
    }

    /** Turns the TV on if it's off, then opens Reel. Throws when the TV can't be reached or refuses. */
    suspend fun open(host: String, pinned: String, link: String = LINK) = withContext(Dispatchers.IO) {
        val line = connect(host, remotePort, Identity.load(), pinned, REMOTE_MS)
        try {
            var features = PING or KEY or POWER or VOLUME or APP_LINK
            var isOn: Boolean? = null
            // The TV asks who this is and says whether it's on before it takes anything.
            while (isOn == null) {
                val message = line.read()
                message.message(1)?.let { configure ->
                    features = features and (configure.number(1) ?: features.toLong()).toInt()
                    if (features and APP_LINK == 0) throw CastException(CastException.Why.REFUSED, "This TV doesn't let a phone open apps.")
                    line.write(proto { message(1) {
                        number(1, features.toLong())
                        message(2) { number(3, 1); text(4, "1"); text(5, "atvremote"); text(6, "1.0.0") }
                    } })
                }
                if (message.message(2) != null) line.write(proto { message(2) { number(1, features.toLong()) } })
                answerPing(message, line)
                message.message(40)?.let { isOn = (it.number(1) ?: 0L) != 0L }
            }
            if (isOn == false) {
                line.write(proto { message(10) { number(1, KEYCODE_POWER); number(2, SHORT) } })
                waitUntilOn(line, WAKE_MS)
                delay(AFTER_WAKING_MS)
            } else delay(SETTLE_MS)
            line.write(proto { message(90) { text(1, link) } })
            // Closing at once can lose the request: stay for a moment, answering what the TV asks.
            waitUntilOn(line, SETTLE_MS * 3, untilOn = false)
            Unit
        } finally {
            line.close()
        }
    }

    private fun waitUntilOn(line: Line, forMs: Long, untilOn: Boolean = true): Boolean {
        val until = System.nanoTime() + forMs * 1_000_000
        while (true) {
            val left = (until - System.nanoTime()) / 1_000_000
            if (left <= 0) return false
            line.timeout(left.toInt().coerceAtLeast(1))
            val message = try { line.read() } catch (e: java.net.SocketTimeoutException) { return false } finally { line.timeout(REMOTE_MS) }
            answerPing(message, line)
            if (untilOn && message.message(40)?.number(1).let { it != null && it != 0L }) return true
        }
    }

    private fun answerPing(message: Proto.Fields, line: Line) {
        message.message(8)?.let { ping -> line.write(proto { message(9) { number(1, ping.number(1) ?: 0) } }) }
    }

    // The connection

    /** Messages with their length in front, as a varint, over TLS. */
    internal class Line(private val socket: SSLSocket, val server: X509Certificate) {
        private val input: InputStream = socket.inputStream.buffered()
        private val output: OutputStream = socket.outputStream

        fun write(message: ByteArray) {
            output.write(Proto().apply { varint(message.size.toLong()) }.done() + message)
            output.flush()
        }

        fun read(): Proto.Fields {
            val size = Proto.varint(input) ?: throw CastException.closed()
            if (size !in 0..LIMIT) throw CastException.protocol()
            return Proto.Fields.of(ByteArray(size.toInt()).also { DataInputStream(input).readFully(it) })
        }

        /** The next step of pairing, or an error when the TV says no. */
        fun expect(field: Int) {
            val message = read()
            val status = message.number(2)
            if (status == 402L) throw wrongCode()
            if (status != 200L || message.message(field) == null) throw CastException(CastException.Why.REFUSED, "The TV refused to pair for turning it on.")
        }

        fun timeout(ms: Int) { socket.soTimeout = ms }
        fun close() { runCatching { socket.close() } }
    }

    private fun connect(host: String, port: Int, identity: Identity, pinned: String?, timeout: Int): Line {
        val context = SSLContext.getInstance("TLS").apply { init(arrayOf(Always(identity)), arrayOf(SelfSignedServer(pinned)), null) }
        val plain = Socket()
        try {
            plain.connect(InetSocketAddress(host, port), CONNECT_MS)
            plain.soTimeout = timeout
            val socket = context.socketFactory.createSocket(plain, host, port, true) as SSLSocket
            socket.startHandshake()
            return Line(socket, socket.session.peerCertificates.first() as X509Certificate)
        } catch (e: Throwable) {
            runCatching { plain.close() }
            throw e
        }
    }

    /**
     * Shows this phone's certificate whatever the TV asks for. Java would hold it back when the TV
     * names authorities it isn't signed by, and the TV then hangs up.
     */
    private class Always(private val identity: Identity) : X509ExtendedKeyManager() {
        override fun chooseClientAlias(types: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?) = ALIAS
        override fun chooseEngineClientAlias(types: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?) = ALIAS
        override fun getClientAliases(type: String?, issuers: Array<out Principal>?) = arrayOf(ALIAS)
        override fun getCertificateChain(alias: String?) = arrayOf(identity.certificate)
        override fun getPrivateKey(alias: String?) = identity.key
        override fun chooseServerAlias(type: String?, issuers: Array<out Principal>?, socket: Socket?): String? = null
        override fun getServerAliases(type: String?, issuers: Array<out Principal>?): Array<String>? = null
        private companion object { const val ALIAS = "reel" }
    }

    /**
     * A TV signs its own certificate, so no authority can vouch for it. While pairing, the code
     * covers it (both certificates go into the secret); after that only the same one is accepted.
     */
    private class SelfSignedServer(private val pinned: String?) : X509TrustManager {
        override fun checkClientTrusted(chain: Array<out X509Certificate>, type: String) = throw java.security.cert.CertificateException()
        override fun checkServerTrusted(chain: Array<out X509Certificate>, type: String) {
            if (chain.isEmpty() || (pinned != null && fingerprint(chain[0]) != pinned)) throw java.security.cert.CertificateException("This isn't the TV that was set up.")
        }
        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
    }

    companion object {
        const val SERVICE = "_androidtvremote2._tcp"
        const val LINK = "reel://cast"
        private const val PING = 1
        private const val KEY = 2
        private const val POWER = 32
        private const val VOLUME = 64
        private const val APP_LINK = 512
        private const val KEYCODE_POWER = 26L
        private const val SHORT = 3L
        private const val CONNECT_MS = 4_000
        private const val PAIRING_MS = 120_000
        private const val REMOTE_MS = 8_000
        private const val WAKE_MS = 8_000L
        private const val AFTER_WAKING_MS = 1_500L
        private const val SETTLE_MS = 500L
        private const val LIMIT = 256L * 1024

        private fun wrongCode() = CastException(CastException.Why.WRONG_CODE, "That isn't the code on the TV. Start again for a new one.")

        fun fingerprint(certificate: X509Certificate): String = CastCrypto.sha256(certificate.encoded).base64()

        /** The proof both sides can make from the code and the two certificates; null when the code can't be right. */
        internal fun secret(client: X509Certificate, server: X509Certificate, code: String): ByteArray? {
            val digits = code.filter { !it.isWhitespace() }.uppercase()
            if (digits.length != 6 || digits.any { it !in "0123456789ABCDEF" }) return null
            val bytes = digits.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
            fun number(value: BigInteger) = value.toByteArray().let { if (it.size > 1 && it[0] == 0.toByte()) it.copyOfRange(1, it.size) else it }
            val mine = client.publicKey as RSAPublicKey
            val theirs = server.publicKey as? RSAPublicKey ?: return null
            val hash = CastCrypto.sha256(number(mine.modulus), number(mine.publicExponent), number(theirs.modulus), number(theirs.publicExponent), bytes.copyOfRange(1, 3))
            return hash.takeIf { it[0] == bytes[0] }
        }

        internal fun proto(build: Proto.() -> Unit): ByteArray = Proto().apply(build).done()

        /** A pairing message: version 2, status OK, and one step. */
        internal fun outer(build: Proto.() -> Unit): ByteArray = proto { number(1, 2); number(2, 200); build() }
    }
}

/** The few parts of Protocol Buffers these messages use. */
internal class Proto {
    private val out = ByteArrayOutputStream()

    fun varint(value: Long) {
        var rest = value
        while (rest and 0x7f.inv() != 0L) { out.write((rest.toInt() and 0x7f) or 0x80); rest = rest ushr 7 }
        out.write(rest.toInt())
    }

    fun number(field: Int, value: Long) { varint((field shl 3).toLong()); varint(value) }
    fun bytes(field: Int, value: ByteArray) { varint((field shl 3 or 2).toLong()); varint(value.size.toLong()); out.write(value) }
    fun text(field: Int, value: String) = bytes(field, value.toByteArray(Charsets.UTF_8))
    fun message(field: Int, build: Proto.() -> Unit) = bytes(field, Proto().apply(build).done())
    fun done(): ByteArray = out.toByteArray()

    /** A message read back: the last value of each field. */
    class Fields private constructor(private val numbers: Map<Int, Long>, private val parts: Map<Int, ByteArray>) {
        fun number(field: Int): Long? = numbers[field]
        fun bytes(field: Int): ByteArray? = parts[field]
        fun text(field: Int): String? = parts[field]?.toString(Charsets.UTF_8)
        fun message(field: Int): Fields? = parts[field]?.let(::of)

        companion object {
            fun of(data: ByteArray): Fields {
                val input = data.inputStream()
                val numbers = mutableMapOf<Int, Long>()
                val parts = mutableMapOf<Int, ByteArray>()
                while (true) {
                    val tag = varint(input) ?: break
                    val field = (tag ushr 3).toInt()
                    when ((tag and 7).toInt()) {
                        0 -> numbers[field] = varint(input) ?: throw CastException.protocol()
                        1 -> skip(input, 8)
                        2 -> {
                            val size = varint(input) ?: throw CastException.protocol()
                            if (size !in 0..input.available().toLong()) throw CastException.protocol()
                            parts[field] = ByteArray(size.toInt()).also { DataInputStream(input).readFully(it) }
                        }
                        5 -> skip(input, 4)
                        else -> throw CastException.protocol()
                    }
                }
                return Fields(numbers, parts)
            }

            private fun skip(input: InputStream, count: Long) { if (input.skip(count) != count) throw CastException.protocol() }
        }
    }

    companion object {
        /** Null at the end of the stream. */
        fun varint(input: InputStream): Long? {
            var value = 0L
            for (index in 0 until 10) {
                val byte = input.read()
                if (byte < 0) { if (index == 0) return null else throw CastException.closed() }
                value = value or ((byte and 0x7f).toLong() shl (7 * index))
                if (byte and 0x80 == 0) return value
            }
            throw CastException.protocol()
        }
    }
}

/** A certificate signed with its own key, written out byte by byte: neither Android nor the iPhone has a call for one. */
object SelfSigned {
    fun certificate(name: String, publicKey: ByteArray, from: Instant, sign: (ByteArray) -> ByteArray): ByteArray {
        val algorithm = sequence(oid(0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b) + byteArrayOf(5, 0))  // sha256WithRSAEncryption
        val subject = sequence(tagged(0x31, sequence(oid(0x55, 0x04, 0x03) + tagged(0x0c, name.toByteArray(Charsets.UTF_8)))))
        // A day early, for a TV whose clock is behind.
        val validity = sequence(time(from.minusSeconds(86_400)) + time(from.plusSeconds(20L * 365 * 86_400)))
        val serial = tagged(0x02, byteArrayOf(1) + CastCrypto.random(8))
        // The TV keeps it as an authority of its own, so it says it is one.
        val authority = sequence(oid(0x55, 0x1d, 0x13) + tagged(0x04, sequence(byteArrayOf(1, 1, -1) + tagged(0x02, byteArrayOf(0)))))
        val names = sequence(oid(0x55, 0x1d, 0x11) + tagged(0x04, sequence(tagged(0x82, name.toByteArray(Charsets.US_ASCII)))))
        val body = sequence(tagged(0xa0, tagged(0x02, byteArrayOf(2))) + serial + algorithm + subject + validity + subject + publicKey +
            tagged(0xa3, sequence(authority + names)))
        return sequence(body + algorithm + tagged(0x03, byteArrayOf(0) + sign(body)))
    }

    /** With two digits for the year, as certificates write dates before 2050. */
    private fun time(at: Instant): ByteArray = tagged(0x17, DateTimeFormatter.ofPattern("yyMMddHHmmss'Z'").withZone(ZoneOffset.UTC).format(at).toByteArray())
    private fun oid(vararg bytes: Int) = tagged(0x06, bytes.map { it.toByte() }.toByteArray())
    private fun sequence(content: ByteArray) = tagged(0x30, content)

    private fun tagged(tag: Int, content: ByteArray): ByteArray {
        val size = content.size
        val length = when {
            size < 0x80 -> byteArrayOf(size.toByte())
            size < 0x100 -> byteArrayOf(0x81.toByte(), size.toByte())
            else -> byteArrayOf(0x82.toByte(), (size shr 8).toByte(), size.toByte())
        }
        return byteArrayOf(tag.toByte()) + length + content
    }
}
