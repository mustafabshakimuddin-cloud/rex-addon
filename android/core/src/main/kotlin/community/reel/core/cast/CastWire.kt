package community.reel.core.cast

import java.io.DataInputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.security.KeyPair

/** Messages with their length in front, over one connection. */
class CastFrames(input: InputStream, private val output: OutputStream) {
    private val input = DataInputStream(input.buffered())

    fun write(bytes: ByteArray) {
        // One write: a length sent on its own waits for the TV's acknowledgement on some networks.
        output.write(ByteBuffer.allocate(4 + bytes.size).putInt(bytes.size).put(bytes).array())
        output.flush()
    }

    fun read(limit: Int): ByteArray {
        val size = try { input.readInt() } catch (e: EOFException) { throw CastException.closed() }
        if (size !in 1..limit) throw CastException.protocol()
        return try { ByteArray(size).also(input::readFully) } catch (e: EOFException) { throw CastException.closed() }
    }

    companion object {
        /** Before the other side has shown who it is, only small messages are read. */
        const val HELLO_LIMIT = 4 * 1024
        const val LIMIT = 1024 * 1024
    }
}

/** An encrypted connection: every message sealed under a key only this connection has. */
class CastChannel internal constructor(
    private val frames: CastFrames, private val sendKey: ByteArray, private val receiveKey: ByteArray,
    /** Ties pairing to this one connection. */
    internal val transcript: ByteArray, internal val shared: ByteArray,
) {
    private var sent = 0L
    private var received = 0L
    /** Small until the other side has proved itself. */
    @Volatile internal var limit = CastFrames.HELLO_LIMIT

    @Synchronized fun send(message: CastMessage) = frames.write(CastCrypto.seal(sendKey, sent++, message.encoded()))

    fun receive(): CastMessage = CastMessage.decode(CastCrypto.open(receiveKey, received++, frames.read(limit)))

    internal fun trust() { limit = CastFrames.LIMIT }
}

/** The random parts of a conversation, handed in so the tests can record one and replay it. */
interface CastDice {
    fun keyPair(): KeyPair = CastCrypto.newKeyPair()
    fun nonce(): ByteArray = CastCrypto.random(32)

    companion object { val real = object : CastDice {} }
}

/**
 * How a phone and a TV meet. Each connection agrees on fresh keys. A phone that was paired mixes in
 * the key it got then, which nobody listening or in between has. A new phone and the TV prove to
 * each other that both know the code on the TV's screen, one digit at a time and each committing
 * before the other shows its hand, so someone in between gets one guess in a million, once.
 */
object CastHandshake {
    private const val DIGITS = 6

    private fun transcript(hello: ByteArray, answer: ByteArray): ByteArray {
        fun sized(bytes: ByteArray) = ByteBuffer.allocate(4).putInt(bytes.size).array() + bytes
        return CastCrypto.sha256("reel-cast-1".toByteArray(), sized(hello), sized(answer))
    }

    private fun channel(frames: CastFrames, shared: ByteArray, pairKey: ByteArray?, transcript: ByteArray, isPhone: Boolean): CastChannel {
        val keys = CastCrypto.hkdf(shared + (pairKey ?: ByteArray(0)), transcript, "reel-cast keys".toByteArray(), 64)
        val phone = keys.copyOfRange(0, 32)
        val tv = keys.copyOfRange(32, 64)
        return if (isPhone) CastChannel(frames, phone, tv, transcript, shared) else CastChannel(frames, tv, phone, transcript, shared)
    }

    // The phone's side

    class Greeting(val channel: CastChannel, val tvID: String, val tvName: String)

    /** Says hello and agrees on keys. With [pairKey], the connection is only usable if the TV has it too. */
    fun greet(frames: CastFrames, phoneID: String, phoneName: String, pairKey: ByteArray?, dice: CastDice = CastDice.real): Greeting {
        val mine = dice.keyPair()
        val hello = CastHello(want = if (pairKey == null) "pair" else "connect", id = phoneID, name = phoneName.takeIf { pairKey == null },
            key = CastCrypto.bytes(mine.public).base64(), nonce = dice.nonce().base64()).encoded()
        frames.write(hello)
        val raw = frames.read(CastFrames.HELLO_LIMIT)
        val answer = CastHello.decode(raw)
        if (answer.ok != true) throw CastException.refused(answer.why)
        if (answer.reel != CastHello.VERSION) throw CastException.refused("version")
        val shared = CastCrypto.shared(mine.private, (answer.key ?: throw CastException.protocol()).unbase64())
        return Greeting(channel(frames, shared, pairKey, transcript(hello, raw), isPhone = true),
            answer.id ?: throw CastException.protocol(), answer.name ?: "TV")
    }

    /** Proves the typed code to the TV and checks the TV knows it too. The key both keep comes back. */
    fun provePhone(channel: CastChannel, code: String, dice: CastDice = CastDice.real): ByteArray {
        val digits = code.filter(Char::isDigit)
        if (digits.length != DIGITS) throw wrongCode()
        for (round in 0 until DIGITS) {
            val mine = dice.nonce()
            channel.send(CastMessage("digit", round = round, commit = commitment(mine, 'p', channel, round, digits[round]).base64()))
            val theirs = expect(channel, "digit", round).commit ?: throw CastException.protocol()
            channel.send(CastMessage("open", round = round, nonce = mine.base64()))
            val opened = expect(channel, "open", round).nonce ?: throw CastException.protocol()
            if (!CastCrypto.same(commitment(opened.unbase64(), 't', channel, round, digits[round]), theirs.unbase64())) throw wrongCode()
        }
        return pairKey(channel, digits)
    }

    // The TV's side

    /** Proves the code on screen to the phone, digit by digit, and checks the phone's. */
    fun proveTV(channel: CastChannel, code: String, dice: CastDice = CastDice.real): ByteArray {
        for (round in 0 until DIGITS) {
            val theirs = expect(channel, "digit", round).commit ?: throw CastException.protocol()
            val mine = dice.nonce()
            channel.send(CastMessage("digit", round = round, commit = commitment(mine, 't', channel, round, code[round]).base64()))
            val opened = expect(channel, "open", round).nonce ?: throw CastException.protocol()
            if (!CastCrypto.same(commitment(opened.unbase64(), 'p', channel, round, code[round]), theirs.unbase64())) {
                channel.send(CastMessage("no"))
                throw wrongCode()
            }
            channel.send(CastMessage("open", round = round, nonce = mine.base64()))
        }
        return pairKey(channel, code)
    }

    /** The TV's answer to a phone's hello, and the connection that follows. */
    fun answer(frames: CastFrames, rawHello: ByteArray, hello: CastHello, tvID: String, tvName: String, pairKey: ByteArray?,
               dice: CastDice = CastDice.real): CastChannel {
        val theirs = (hello.key ?: throw CastException.protocol()).unbase64()
        val mine = dice.keyPair()
        val shared = CastCrypto.shared(mine.private, theirs)
        val raw = CastHello(ok = true, id = tvID, name = tvName, key = CastCrypto.bytes(mine.public).base64(), nonce = dice.nonce().base64()).encoded()
        frames.write(raw)
        return channel(frames, shared, pairKey, transcript(rawHello, raw), isPhone = false)
    }

    fun refuse(frames: CastFrames, why: String) = runCatching { frames.write(CastHello(ok = false, why = why).encoded()) }

    // Shared

    private fun wrongCode() = CastException(CastException.Why.WRONG_CODE, "That isn't the code on the TV. Start again for a new one.")

    private fun expect(channel: CastChannel, type: String, round: Int): CastMessage {
        val message = channel.receive()
        if (message.t == "no") throw wrongCode()
        if (message.t == "cancel") throw CastException(CastException.Why.REFUSED, "Pairing was cancelled on the TV.")
        if (message.t != type || message.round != round) throw CastException.protocol()
        return message
    }

    private fun commitment(nonce: ByteArray, side: Char, channel: CastChannel, round: Int, digit: Char): ByteArray {
        if (nonce.size != 32) throw CastException.protocol()
        return CastCrypto.hmac(nonce, byteArrayOf(side.code.toByte()), channel.transcript, byteArrayOf(round.toByte(), digit.code.toByte()))
    }

    private fun pairKey(channel: CastChannel, code: String) =
        CastCrypto.hkdf(channel.shared, channel.transcript, "reel-cast pair$code".toByteArray(), 32)
}
