package community.reel.core.cast

import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.interfaces.ECPublicKey
import java.security.spec.ECFieldFp
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPrivateKeySpec
import java.security.spec.ECPublicKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * The cryptography under casting, all of it from the platform: P-256 key agreement, HKDF and HMAC
 * with SHA-256, AES-256-GCM. The iPhone app does the same with CryptoKit; `CastVectorTests` there
 * replays a conversation recorded here.
 */
object CastCrypto {
    private val random = SecureRandom()

    private val curve: ECParameterSpec by lazy {
        AlgorithmParameters.getInstance("EC").apply { init(ECGenParameterSpec("secp256r1")) }.getParameterSpec(ECParameterSpec::class.java)
    }

    fun random(count: Int): ByteArray = ByteArray(count).also(random::nextBytes)

    /** A one-time code of six digits, every one as likely as another. */
    fun code(): String = (1..6).joinToString("") { random.nextInt(10).toString() }

    fun newKeyPair(): KeyPair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1"), random) }.generateKeyPair()

    /** A key pair from its private number: only the recorded conversation in the tests uses this. */
    fun keyPair(secret: ByteArray, publicKey: ByteArray): KeyPair =
        KeyPair(publicKey(publicKey), KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(BigInteger(1, secret), curve)))

    /** 65 bytes: 4, x, y, as CryptoKit's `x963Representation`. */
    fun bytes(key: java.security.PublicKey): ByteArray {
        val point = (key as ECPublicKey).w
        return byteArrayOf(4) + fixed(point.affineX) + fixed(point.affineY)
    }

    /** The other side's key. A point that isn't on the curve is refused. */
    fun publicKey(bytes: ByteArray): ECPublicKey {
        if (bytes.size != 65 || bytes[0] != 4.toByte()) throw CastException.protocol()
        val x = BigInteger(1, bytes.copyOfRange(1, 33))
        val y = BigInteger(1, bytes.copyOfRange(33, 65))
        val p = (curve.curve.field as ECFieldFp).p
        val onCurve = x < p && y < p && (y * y - (x * x * x + curve.curve.a * x + curve.curve.b)).mod(p).signum() == 0
        if (!onCurve) throw CastException.protocol()
        return KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(ECPoint(x, y), curve)) as ECPublicKey
    }

    fun shared(mine: PrivateKey, theirs: ByteArray): ByteArray =
        KeyAgreement.getInstance("ECDH").run { init(mine); doPhase(publicKey(theirs), true); generateSecret() }

    fun sha256(vararg parts: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").run { parts.forEach(::update); digest() }

    fun hmac(key: ByteArray, vararg parts: ByteArray): ByteArray = Mac.getInstance("HmacSHA256").run {
        init(SecretKeySpec(key, "HmacSHA256")); parts.forEach(::update); doFinal()
    }

    /** HKDF with SHA-256 (RFC 5869). */
    fun hkdf(secret: ByteArray, salt: ByteArray, info: ByteArray, count: Int): ByteArray {
        val key = hmac(salt, secret)
        var block = ByteArray(0)
        var out = ByteArray(0)
        var index = 1
        while (out.size < count) {
            block = hmac(key, block, info, byteArrayOf(index.toByte()))
            out += block
            index += 1
        }
        return out.copyOf(count)
    }

    fun same(a: ByteArray, b: ByteArray): Boolean = MessageDigest.isEqual(a, b)

    fun seal(key: ByteArray, counter: Long, plain: ByteArray): ByteArray = cipher(Cipher.ENCRYPT_MODE, key, counter).doFinal(plain)

    fun open(key: ByteArray, counter: Long, sealed: ByteArray): ByteArray = try {
        cipher(Cipher.DECRYPT_MODE, key, counter).doFinal(sealed)
    } catch (e: java.security.GeneralSecurityException) {
        throw CastException.protocol()
    }

    /** Each direction has its own key and counts its messages, so no nonce is ever used twice. */
    private fun cipher(mode: Int, key: ByteArray, counter: Long): Cipher {
        val nonce = java.nio.ByteBuffer.allocate(12).putInt(0).putLong(counter).array()
        return Cipher.getInstance("AES/GCM/NoPadding").apply { init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce)) }
    }

    private fun fixed(value: BigInteger): ByteArray {
        val raw = value.toByteArray()
        val out = ByteArray(32)
        val from = maxOf(0, raw.size - 32)
        raw.copyInto(out, 32 - (raw.size - from), from)
        return out
    }
}

fun ByteArray.base64(): String = java.util.Base64.getEncoder().encodeToString(this)
fun String.unbase64(): ByteArray = try {
    java.util.Base64.getDecoder().decode(this)
} catch (e: IllegalArgumentException) {
    throw CastException.protocol()
}
