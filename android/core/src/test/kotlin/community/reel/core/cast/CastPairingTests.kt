package community.reel.core.cast

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.PipedInputStream
import java.io.PipedOutputStream
import java.util.concurrent.Callable
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors

/** The cryptography against published answers, and what a stranger or someone in between gets. */
class CastPairingTests {
    private fun hex(text: String) = text.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    /** A phone and a TV, joined by pipes. */
    private class Pair {
        val toTV = PipedInputStream(1 shl 16)
        val toPhone = PipedInputStream(1 shl 16)
        val phoneOut = PipedOutputStream(toTV)
        val phone = CastFrames(toPhone, phoneOut)
        val tv = CastFrames(toTV, PipedOutputStream(toPhone))
    }

    private fun <A, B> both(phone: () -> A, tv: () -> B): kotlin.Pair<Result<A>, Result<B>> {
        val pool = Executors.newFixedThreadPool(2)
        try {
            val a = pool.submit(Callable { runCatching(phone) })
            val b = pool.submit(Callable { runCatching(tv) })
            return a.get(10, java.util.concurrent.TimeUnit.SECONDS) to b.get(10, java.util.concurrent.TimeUnit.SECONDS)
        } catch (e: ExecutionException) {
            throw e.cause ?: e
        } finally {
            pool.shutdownNow()
        }
    }

    private fun pair(shown: String, typed: String): kotlin.Pair<Result<ByteArray>, Result<ByteArray>> {
        val line = Pair()
        return both({
            val greeting = CastHandshake.greet(line.phone, "phone-0001", "Phone", null)
            try { CastHandshake.provePhone(greeting.channel, typed) } finally { line.phoneOut.close() }
        }, {
            val raw = line.tv.read(CastFrames.HELLO_LIMIT)
            val channel = CastHandshake.answer(line.tv, raw, CastHello.decode(raw), "tv-000001", "TV", null)
            CastHandshake.proveTV(channel, shown)
        })
    }

    @Test fun hkdfMatchesThePublishedAnswer() {
        // RFC 5869, test case 1.
        assertArrayEquals(hex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"),
            CastCrypto.hkdf(hex("0b".repeat(22)), hex("000102030405060708090a0b0c"), hex("f0f1f2f3f4f5f6f7f8f9"), 42))
    }

    @Test fun keyAgreementMatchesThePublishedAnswer() {
        // NIST CAVP, ECC CDH P-256, count 0.
        val theirs = hex("04700c48f77f56584c5cc632ca65640db91b6bacce3a4df6b42ce7cc838833d287db71e509e3fd9b060ddb20ba5c51dcc5948d46fbf640dfe0441782cab85fa4ac")
        val mine = hex("04ead218590119e8876b29146ff89ca61770c4edbbf97d38ce385ed281d8a6b23028af61281fd35e2fa7002523acc85a429cb06ee6648325389f59edfce1405141")
        val pair = CastCrypto.keyPair(hex("7d7dc5f71eb29ddaf80d6214632eeae03d9058af1fb6d22ed80badb62bc1a534"), mine)
        assertArrayEquals(hex("46fc62106420ff012e54a434fbdd2d25ccc5852060561e68040dd7778997bd7b"), CastCrypto.shared(pair.private, theirs))
    }

    @Test fun aPointOffTheCurveIsRefused() {
        val key = CastCrypto.bytes(CastCrypto.newKeyPair().public)
        key[64] = (key[64] + 1).toByte()
        assertThrows(CastException::class.java) { CastCrypto.publicKey(key) }
        assertThrows(CastException::class.java) { CastCrypto.publicKey(ByteArray(65)) }
        assertThrows(CastException::class.java) { CastCrypto.publicKey(ByteArray(0)) }
    }

    @Test fun theRightCodeGivesBothTheSameKey() {
        val (phone, tv) = pair("402913", "402 913")
        assertArrayEquals(phone.getOrThrow(), tv.getOrThrow())
        assertEquals(32, phone.getOrThrow().size)
        val (again, _) = pair("402913", "402913")
        assertFalse("each pairing makes its own key", again.getOrThrow().contentEquals(phone.getOrThrow()))
    }

    @Test fun aWrongDigitAnywhereStopsBoth() {
        for (at in 0..5) {
            val typed = "402913".toCharArray().also { it[at] = if (it[at] == '7') '8' else '7' }.concatToString()
            val (phone, tv) = pair("402913", typed)
            assertEquals(CastException.Why.WRONG_CODE, (phone.exceptionOrNull() as CastException).why)
            assertEquals(CastException.Why.WRONG_CODE, (tv.exceptionOrNull() as CastException).why)
        }
        assertTrue(pair("402913", "4029").first.isFailure)
    }

    /** Someone who relays between phone and TV with their own keys: both sides see different conversations. */
    @Test fun someoneInBetweenCannotPassTheCodeOn() {
        val left = Pair()   // phone to the relay
        val right = Pair()  // the relay to the TV
        val pool = Executors.newFixedThreadPool(2)
        try {
            val phone = pool.submit(Callable { runCatching {
                val greeting = CastHandshake.greet(left.phone, "phone-0001", "Phone", null)
                CastHandshake.provePhone(greeting.channel, "402913")
            } })
            val tv = pool.submit(Callable { runCatching {
                val raw = right.tv.read(CastFrames.HELLO_LIMIT)
                val channel = CastHandshake.answer(right.tv, raw, CastHello.decode(raw), "tv-000001", "TV", null)
                CastHandshake.proveTV(channel, "402913")
            } })
            val raw = left.tv.read(CastFrames.HELLO_LIMIT)
            val toPhone = CastHandshake.answer(left.tv, raw, CastHello.decode(raw), "tv-000001", "TV", null)
            val toTV = CastHandshake.greet(right.phone, "phone-0001", "Phone", null).channel
            // Pass each step across as it comes: the phone's first commitment means nothing to the TV.
            toTV.send(toPhone.receive())
            toPhone.send(toTV.receive())
            toTV.send(toPhone.receive())
            toPhone.send(toTV.receive())
            assertEquals(CastException.Why.WRONG_CODE, (tv.get().exceptionOrNull() as CastException).why)
            assertEquals(CastException.Why.WRONG_CODE, (phone.get().exceptionOrNull() as CastException).why)
        } finally {
            pool.shutdownNow()
        }
    }

    @Test fun onlyThePairedKeyOpensAConnection() {
        fun connect(phoneKey: ByteArray, tvKey: ByteArray): Result<CastMessage> {
            val line = Pair()
            return both({
                CastHandshake.greet(line.phone, "phone-0001", "", phoneKey).channel.receive()
            }, {
                val raw = line.tv.read(CastFrames.HELLO_LIMIT)
                val hello = CastHello.decode(raw)
                assertEquals("connect", hello.want)
                CastHandshake.answer(line.tv, raw, hello, "tv-000001", "TV", tvKey).send(CastMessage("ready"))
            }).first
        }
        val key = CastCrypto.random(32)
        assertEquals("ready", connect(key, key).getOrThrow().t)
        assertTrue(connect(key, CastCrypto.random(32)).isFailure)
    }

    @Test fun nothingReadableCrossesTheNetworkAndNoMessageWorksTwice() {
        val shared = CastCrypto.random(32)
        val wire = java.io.ByteArrayOutputStream()
        val sender = CastChannel(CastFrames(ByteArray(0).inputStream(), wire), shared, shared, ByteArray(32), ByteArray(32))
        sender.send(CastMessage("link", url = "https://cdn.example/secret-film.mkv"))
        val once = wire.toByteArray()
        assertFalse(String(once, Charsets.ISO_8859_1).contains("secret-film"))
        val receiver = CastChannel(CastFrames((once + once).inputStream(), java.io.ByteArrayOutputStream()), shared, shared, ByteArray(32), ByteArray(32))
        assertEquals("https://cdn.example/secret-film.mkv", receiver.receive().url)
        assertThrows(CastException::class.java) { receiver.receive() }
        val changed = once.copyOf().also { it[10] = (it[10] + 1).toByte() }
        assertThrows(CastException::class.java) {
            CastChannel(CastFrames(changed.inputStream(), java.io.ByteArrayOutputStream()), shared, shared, ByteArray(32), ByteArray(32)).receive()
        }
    }

    @Test fun oversizedAndGarbledMessagesAreRefused() {
        assertThrows(CastException::class.java) { CastFrames(byteArrayOf(0x7f, 0, 0, 0).inputStream(), java.io.ByteArrayOutputStream()).read(CastFrames.HELLO_LIMIT) }
        assertThrows(CastException::class.java) { CastFrames(byteArrayOf(0, 0, 0, 0).inputStream(), java.io.ByteArrayOutputStream()).read(CastFrames.HELLO_LIMIT) }
        assertThrows(CastException::class.java) { CastHello.decode("GET / HTTP/1.1".toByteArray()) }
    }

    @Test fun codesAreSixDigitsAndNotTheSame() {
        val codes = List(50) { CastCrypto.code() }
        assertTrue(codes.all { it.length == 6 && it.all(Char::isDigit) })
        assertNotEquals(1, codes.toSet().size)
    }
}
