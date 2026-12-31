package community.reel.core.cast

import community.reel.core.JSONFile
import community.reel.core.Platform
import community.reel.core.ReelJson
import community.reel.core.SnapshotWriter
import community.reel.core.now
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.decodeFromJsonElement
import java.util.UUID

/** A phone this TV knows, or a TV this phone knows. The key they share is kept with the other secrets. */
@Serializable
data class CastPeer(
    val id: String,
    val name: String,
    /** A TV: where it answered last, for when the network doesn't announce it. */
    val host: String? = null,
    val port: Int = 0,
    /** A TV: the certificate of its own remote service, once this phone was paired with that to wake it. */
    val remote: String? = null,
)

/** Who this device is paired with. Not part of a backup: a pairing belongs to two devices. */
class CastPairings(private val list: String) {
    val myID: String
        get() = Platform.defaults.string(ID) ?: UUID.randomUUID().toString().also { Platform.defaults.putString(ID, it) }

    var peers: List<CastPeer> = Platform.defaults.string(list)?.let { runCatching { ReelJson.decodeFromString<List<CastPeer>>(it) }.getOrNull() } ?: emptyList()
        private set(value) { field = value; Platform.defaults.putString(list, ReelJson.encodeToString(value)) }

    fun peer(id: String?): CastPeer? = peers.firstOrNull { it.id == id }

    fun key(id: String): ByteArray? = peer(id)?.let { Platform.secrets.read(keyName(id)) }?.let { runCatching { it.unbase64() }.getOrNull() }?.takeIf { it.size == 32 }

    fun add(peer: CastPeer, key: ByteArray) {
        Platform.secrets.write(key.base64(), keyName(peer.id))
        peers = peers.filter { it.id != peer.id } + peer
    }

    fun update(id: String, change: (CastPeer) -> CastPeer) { peers = peers.map { if (it.id == id) change(it) else it } }

    fun remove(id: String) {
        Platform.secrets.write("", keyName(id))
        peers = peers.filter { it.id != id }
    }

    private fun keyName(id: String) = "$list.key.$id"

    companion object {
        private const val ID = "cast.id"
        const val TVS = "cast.tvs"
        const val PHONES = "cast.phones"
        const val NAME_LENGTH = 40

        /** A name from another device, fit to show: one line, not too long. */
        fun clean(name: String?, fallback: String): String =
            name.orEmpty().filter { !it.isISOControl() && it.category != CharCategory.FORMAT }.trim().take(NAME_LENGTH).ifEmpty { fallback }
    }
}

/**
 * Where videos got to on this TV, kept for the phone that sent them until it has collected them.
 * Titles and times only: never a link.
 */
class CastHeld(private val file: java.io.File = JSONFile.file("cast-held.json")) {
    private val writer = SnapshotWriter(file)
    private var held: Map<String, List<CastSeen>> =
        JSONFile.read(file) { ReelJson.decodeFromJsonElement<Map<String, List<CastSeen>>>(it) } ?: emptyMap()

    @Synchronized fun of(phone: String): List<CastSeen> = held[phone] ?: emptyList()

    @Synchronized fun note(phone: String, seen: CastSeen) = store(phone, (of(phone).filter { it.id != seen.id } + seen).takeLast(KEEP))

    @Synchronized fun collected(phone: String, videoIDs: Collection<String>) = store(phone, of(phone).filter { it.id !in videoIDs })

    @Synchronized fun forget(phone: String) = store(phone, emptyList())

    fun waitUntilWritten() = writer.waitUntilWritten()

    private fun store(phone: String, list: List<CastSeen>) {
        val oldest = now().epochSecond - MAX_AGE
        val kept = list.filter { it.seenAt > oldest }
        held = if (kept.isEmpty()) held - phone else held + (phone to kept)
        val snapshot = held
        writer.schedule(1.0) { ReelJson.encodeToString(snapshot) }
    }

    private companion object {
        const val KEEP = 50
        const val MAX_AGE = 30L * 24 * 3600
    }
}
