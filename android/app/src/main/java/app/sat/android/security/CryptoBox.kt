package app.sat.android.security

import java.nio.ByteBuffer
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.PublicKey
import java.security.SecureRandom
import java.security.Signature
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.X509EncodedKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Pure JCA cryptographic helpers. No Android framework types required, so unit tests run on the JVM
 * and the exact same algorithms are exercised on Android (Conscrypt provider).
 */
object CryptoBox {
    private val random = SecureRandom()

    private val ED_PRIV_PREFIX = hexToBytes("302e020100300506032b657004220420")
    private val ED_PUB_PREFIX = hexToBytes("302a300506032b6570032100")
    private val X_PRIV_PREFIX = hexToBytes("302e020100300506032b656e04220420")
    private val X_PUB_PREFIX = hexToBytes("302a300506032b656e032100")

    val AUTH_PREFIX: ByteArray = "SAT-AUTH-V1".toByteArray(Charsets.US_ASCII)
    val PAIR_COMPLETE_PREFIX: ByteArray = "SAT-PAIR-COMPLETE-V1".toByteArray(Charsets.US_ASCII)
    val PAIR_SAS_PREFIX: ByteArray = "SAT-PAIR-SAS-V1".toByteArray(Charsets.US_ASCII)
    val PAIR_PROOF_PREFIX: ByteArray = "SAT-PAIR-PROOF-V1".toByteArray(Charsets.US_ASCII)

    fun randomBytes(n: Int): ByteArray = ByteArray(n).also { random.nextBytes(it) }

    fun bytesToHex(b: ByteArray): String {
        val sb = StringBuilder(b.size * 2)
        for (v in b) {
            val i = v.toInt() and 0xFF
            sb.append(Character.forDigit(i ushr 4, 16))
            sb.append(Character.forDigit(i and 0xF, 16))
        }
        return sb.toString()
    }

    fun hexToBytes(hex: String): ByteArray {
        val clean = hex.trim()
        require(clean.length % 2 == 0) { "Hex string must have even length" }
        val out = ByteArray(clean.length / 2)
        for (i in out.indices) {
            val hi = Character.digit(clean[i * 2], 16)
            val lo = Character.digit(clean[i * 2 + 1], 16)
            require(hi >= 0 && lo >= 0) { "Invalid hex character" }
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }

    fun concat(vararg parts: ByteArray): ByteArray {
        var total = 0
        for (p in parts) total += p.size
        val out = ByteArray(total)
        var pos = 0
        for (p in parts) {
            System.arraycopy(p, 0, out, pos, p.size)
            pos += p.size
        }
        return out
    }

    fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)

    fun sha256Hex(data: ByteArray): String = bytesToHex(sha256(data))

    fun hmacSha256(key: ByteArray, message: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(message)
    }

    private fun withPrefix(prefix: ByteArray, raw: ByteArray): ByteArray {
        require(raw.size == 32) { "Expected 32-byte raw key, got ${raw.size}" }
        return concat(prefix, raw)
    }

    private fun fromEncoded(encoded: ByteArray, expectedPrefix: ByteArray): ByteArray {
        require(encoded.size == expectedPrefix.size + 32) { "Unexpected encoded key size ${encoded.size}" }
        val prefix = encoded.copyOfRange(0, expectedPrefix.size)
        require(MessageDigest.isEqual(prefix, expectedPrefix)) { "Unexpected JCA key encoding prefix" }
        return encoded.copyOfRange(expectedPrefix.size, encoded.size)
    }

    fun generateEd25519(): Pair<ByteArray, ByteArray> {
        val kp = KeyPairGenerator.getInstance("Ed25519").generateKeyPair()
        return Pair(
            fromEncoded(kp.private.encoded, ED_PRIV_PREFIX),
            fromEncoded(kp.public.encoded, ED_PUB_PREFIX)
        )
    }

    fun ed25519PrivateKey(seed32: ByteArray): PrivateKey =
        KeyFactory.getInstance("Ed25519").generatePrivate(PKCS8EncodedKeySpec(withPrefix(ED_PRIV_PREFIX, seed32)))

    fun ed25519PublicKey(pub32: ByteArray): PublicKey =
        KeyFactory.getInstance("Ed25519").generatePublic(X509EncodedKeySpec(withPrefix(ED_PUB_PREFIX, pub32)))

    fun ed25519Sign(seed32: ByteArray, data: ByteArray): ByteArray {
        val s = Signature.getInstance("Ed25519")
        s.initSign(ed25519PrivateKey(seed32))
        s.update(data)
        return s.sign()
    }

    fun ed25519Verify(pub32: ByteArray, data: ByteArray, signature: ByteArray): Boolean {
        if (pub32.size != 32 || signature.size != 64) return false
        return try {
            val s = Signature.getInstance("Ed25519")
            s.initVerify(ed25519PublicKey(pub32))
            s.update(data)
            s.verify(signature)
        } catch (_: Exception) {
            false
        }
    }

    fun generateX25519(): Pair<ByteArray, ByteArray> {
        val kp: KeyPair = KeyPairGenerator.getInstance("X25519").generateKeyPair()
        return Pair(
            fromEncoded(kp.private.encoded, X_PRIV_PREFIX),
            fromEncoded(kp.public.encoded, X_PUB_PREFIX)
        )
    }

    fun x25519PublicFromPrivate(priv32: ByteArray): ByteArray {
        val priv = KeyFactory.getInstance("X25519").generatePrivate(PKCS8EncodedKeySpec(withPrefix(X_PRIV_PREFIX, priv32)))
        val basePubBytes = ByteArray(32).also { it[0] = 9 }
        val basePub = KeyFactory.getInstance("X25519").generatePublic(X509EncodedKeySpec(withPrefix(X_PUB_PREFIX, basePubBytes)))
        val ka = KeyAgreement.getInstance("X25519")
        ka.init(priv)
        ka.doPhase(basePub, true)
        return ka.generateSecret()
    }

    fun x25519SharedSecret(priv32: ByteArray, peerPub32: ByteArray): ByteArray {
        require(peerPub32.size == 32) { "Peer X25519 public key must be 32 bytes" }
        val priv = KeyFactory.getInstance("X25519").generatePrivate(PKCS8EncodedKeySpec(withPrefix(X_PRIV_PREFIX, priv32)))
        val pub = KeyFactory.getInstance("X25519").generatePublic(X509EncodedKeySpec(withPrefix(X_PUB_PREFIX, peerPub32)))
        val ka = KeyAgreement.getInstance("X25519")
        ka.init(priv)
        ka.doPhase(pub, true)
        val z = ka.generateSecret()
        require(z.size == 32) { "Invalid X25519 shared secret size" }
        return z
    }

    fun computeSas(
        z: ByteArray,
        macNonce: ByteArray,
        phoneNonce: ByteArray,
        macEphPub: ByteArray,
        phoneEphPub: ByteArray,
        macIdPub: ByteArray,
        phoneIdPub: ByteArray
    ): String {
        val transcript = concat(PAIR_SAS_PREFIX, z, macNonce, phoneNonce, macEphPub, phoneEphPub, macIdPub, phoneIdPub)
        val digest = sha256(transcript)
        val u32 = ByteBuffer.wrap(digest, 0, 4).int.toLong() and 0xFFFFFFFFL
        val code = u32 % 1_000_000L
        return code.toString().padStart(6, '0')
    }

    fun pairProof(z: ByteArray, macIdPub: ByteArray, phoneIdPub: ByteArray, phoneNonce: ByteArray): ByteArray =
        hmacSha256(z, concat(PAIR_PROOF_PREFIX, macIdPub, phoneIdPub, phoneNonce))

    fun authTranscript(clientNonce: ByteArray, serverNonce: ByteArray, macIdPub: ByteArray, phoneIdPub: ByteArray): ByteArray =
        concat(AUTH_PREFIX, clientNonce, serverNonce, macIdPub, phoneIdPub)

    fun pairCompleteTranscript(macNonce: ByteArray, phoneNonce: ByteArray, macIdPub: ByteArray, phoneIdPub: ByteArray): ByteArray =
        concat(PAIR_COMPLETE_PREFIX, macNonce, phoneNonce, macIdPub, phoneIdPub)

    /** Constant-time comparison. */
    fun constantTimeEquals(a: ByteArray, b: ByteArray): Boolean = MessageDigest.isEqual(a, b)

    /** AES-256-GCM helpers for encrypting private key material at rest. */
    fun aesGcmEncrypt(key32: ByteArray, plaintext: ByteArray): ByteArray {
        val iv = randomBytes(12)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key32, "AES"), GCMParameterSpec(128, iv))
        val ct = cipher.doFinal(plaintext)
        return concat(iv, ct)
    }

    fun aesGcmDecrypt(key32: ByteArray, packed: ByteArray): ByteArray {
        require(packed.size >= 12 + 16) { "Ciphertext too short" }
        val iv = packed.copyOfRange(0, 12)
        val ct = packed.copyOfRange(12, packed.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key32, "AES"), GCMParameterSpec(128, iv))
        return cipher.doFinal(ct)
    }
}
