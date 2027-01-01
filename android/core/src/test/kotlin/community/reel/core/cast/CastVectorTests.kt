package community.reel.core.cast

import community.reel.core.Episode
import community.reel.core.MediaItem
import community.reel.core.MediaKind
import community.reel.core.PlaybackTarget
import community.reel.core.ReelJson
import community.reel.core.freshPlatform
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.io.PipedInputStream
import java.io.PipedOutputStream
import java.security.KeyPair
import java.util.Base64
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * One whole conversation between a phone and a TV, byte for byte, with its random parts fixed. It is
 * kept in app/ReelTests/cast-vector.json, where the iPhone app's CastVectorTests plays the phone
 * against it. If this test fails, what goes over the network has changed: raise CastHello.VERSION or
 * undo it, and only then record the file again, by running this test with REEL_RECORD=1.
 */
class CastVectorTests {
    @Serializable
    data class Keys(val secret: String, val public: String)

    @Serializable
    data class Talk(val pairKey: String? = null, val phone: Keys, val tv: Keys, val phoneNonces: List<String>, val tvNonces: List<String>,
                    val toTV: String, val toPhone: String)

    @Serializable
    data class Vector(val code: String, val pairKey: String, val pairing: Talk, val playing: Talk, /** As the iPhone writes it. */ val play: String)

    private val file = File("../../app/ReelTests/cast-vector.json")
    private val readable = Json { prettyPrint = true; encodeDefaults = true; explicitNulls = false }

    @Before fun setUp() { freshPlatform() }

    private fun nonces(name: String) = List(8) { CastCrypto.sha256("$name $it".toByteArray()).base64() }

    private class Fixed(private val keys: Keys, nonces: List<String>) : CastDice {
        private val left = ArrayDeque(nonces)
        override fun keyPair(): KeyPair = CastCrypto.keyPair(keys.secret.unbase64(), keys.public.unbase64())
        override fun nonce() = left.removeFirst().unbase64()
    }

    private class Tee(private val to: OutputStream) : OutputStream() {
        val copy = ByteArrayOutputStream()
        override fun write(b: Int) { copy.write(b); to.write(b) }
        override fun write(b: ByteArray, off: Int, len: Int) { copy.write(b, off, len); to.write(b, off, len) }
        override fun flush() = to.flush()
    }

    private val target = PlaybackTarget(
        MediaItem("tt0903747", MediaKind.SERIES, "Breaking Bad", poster = "https://images.example/p/tt0903747.jpg", year = "2008", genres = listOf("Crime")),
        Episode("tt0903747:1:2", 1, 2, "Cat’s in the Bag… / \"Один\""))
    private val play = CastPlay("play-1", target, "https://cdn.example/dl/abc/File%20Name.mkv?token=signed", quality = "2160p", release = "Show.S01E02.2160p", size = "12.5 GB",
        fileBytes = 13421772800.0, at = 61.5, audio = listOf("eng", "en"), subtitles = emptyList(), rate = 1.0)
    private val state = CastState("playing", id = "play-1", videoID = "tt0903747:1:2", title = "Breaking Bad", at = 75.25, duration = 2880.0,
        audio = listOf(CastTrack("1", "English · 5.1", "en")), audioOn = "1", nextReady = true)
    private val seen = CastSeen(target, 2871.0, 2880.0, 1798800000.5)

    private fun record(pairKey: String?, phone: Keys, tv: Keys, code: String): Pair<Talk, ByteArray?> {
        val name = if (pairKey == null) "pairing" else "playing"
        val phoneNonces = nonces("phone $name")
        val tvNonces = nonces("tv $name")
        val toTVIn = PipedInputStream(1 shl 16)
        val toPhoneIn = PipedInputStream(1 shl 16)
        val toTV = Tee(PipedOutputStream(toTVIn))
        val toPhone = Tee(PipedOutputStream(toPhoneIn))
        val pool = Executors.newFixedThreadPool(2)
        val phoneSide = pool.submit(Callable {
            val dice = Fixed(phone, phoneNonces)
            val frames = CastFrames(toPhoneIn as InputStream, toTV)
            val channel = CastHandshake.greet(frames, "phone-0001", "Test iPhone", pairKey?.unbase64(), dice).channel
            val made = if (pairKey == null) CastHandshake.provePhone(channel, code, dice).also { assertEquals("paired", channel.receive().t) } else null
            assertEquals("ready", channel.receive().t)
            channel.trust()
            channel.send(CastMessage("hi", version = "1.0"))
            if (pairKey != null) { assertEquals(state, channel.receive().state); assertEquals(listOf(seen), channel.receive().seen); channel.send(CastMessage("got", got = listOf(seen.id))) }
            made
        })
        val tvSide = pool.submit(Callable {
            val dice = Fixed(tv, tvNonces)
            val frames = CastFrames(toTVIn as InputStream, toPhone)
            val raw = frames.read(CastFrames.HELLO_LIMIT)
            val channel = CastHandshake.answer(frames, raw, CastHello.decode(raw), "tv-000001", "Living Room TV", pairKey?.unbase64(), dice)
            val made = if (pairKey == null) CastHandshake.proveTV(channel, code, dice).also { channel.send(CastMessage("paired")) } else null
            channel.trust()
            channel.send(CastMessage("ready", name = "Living Room TV", version = "1.0"))
            assertEquals("hi", channel.receive().t)
            if (pairKey != null) { channel.send(CastMessage("state", state = state)); channel.send(CastMessage("seen", seen = listOf(seen))); assertEquals(listOf(seen.id), channel.receive().got) }
            made
        })
        val made = phoneSide.get(10, TimeUnit.SECONDS)
        assertEquals(made?.base64(), tvSide.get(10, TimeUnit.SECONDS)?.base64())
        pool.shutdownNow()
        return Talk(pairKey, phone, tv, phoneNonces, tvNonces, toTV.copy.toByteArray().base64(), toPhone.copy.toByteArray().base64()) to made
    }

    private fun newKeys(): Keys {
        val pair = CastCrypto.newKeyPair()
        val secret = (pair.private as java.security.interfaces.ECPrivateKey).s.toByteArray().let { if (it.size > 32) it.copyOfRange(it.size - 32, it.size) else ByteArray(32 - it.size) + it }
        return Keys(secret.base64(), CastCrypto.bytes(pair.public).base64())
    }

    @Test fun theConversationIsTheOneRecorded() {
        if (System.getenv("REEL_RECORD") != null) {
            val code = "402913"
            val (pairing, key) = record(null, newKeys(), newKeys(), code)
            val (playing, _) = record(key!!.base64(), newKeys(), newKeys(), code)
            file.writeText(readable.encodeToString(Vector(code, key.base64(), pairing, playing, swiftPlay)) + "\n")
        }
        val kept = ReelJson.decodeFromString<Vector>(file.readText())
        val (pairing, key) = record(null, kept.pairing.phone, kept.pairing.tv, kept.code)
        assertEquals(kept.pairKey, key?.base64())
        assertEquals(kept.pairing, pairing)
        assertEquals(kept.playing, record(kept.pairKey, kept.playing.phone, kept.playing.tv, kept.code).first)
    }

    /** Swift writes 1.0 as 1, and the TV has to read that. */
    @Test fun whatTheIPhoneAsksForIsReadInFull() {
        val kept = ReelJson.decodeFromString<Vector>(file.readText())
        assertEquals(play, CastMessage.decode(kept.play.toByteArray()).play)
        assertTrue(String(CastMessage("play", play = play).encoded()).contains("\"https://cdn.example/dl/abc/File%20Name.mkv?token=signed\""))
    }

    private val swiftPlay = """{"play":{"anime":false,"at":61.5,"audio":["eng","en"],"autoNext":true,"fileBytes":13421772800,"id":"play-1","quality":"2160p","rate":1,""" +
        """"release":"Show.S01E02.2160p","size":"12.5 GB","subtitles":[],"target":{"episode":{"id":"tt0903747:1:2","number":2,"season":1,"title":"Cat’s in the Bag… / \"Один\""},""" +
        """"item":{"genres":["Crime"],"id":"tt0903747","kind":"series","name":"Breaking Bad","poster":"https://images.example/p/tt0903747.jpg","year":"2008"}},""" +
        """"url":"https://cdn.example/dl/abc/File%20Name.mkv?token=signed"},"t":"play"}"""
}
