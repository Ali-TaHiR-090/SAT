package app.sat.android

import app.sat.android.security.CryptoBox
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File

class CryptoVectorTest {

    private fun loadVectors(): JSONObject {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        repeat(8) {
            val candidate = File(dir, "shared/protocol/test-vectors.json")
            if (candidate.exists()) return JSONObject(candidate.readText())
            dir = dir.parentFile ?: dir
        }
        throw AssertionError("Could not locate shared/protocol/test-vectors.json from ${System.getProperty("user.dir")}")
    }

    @Test
    fun sasAndProofMatchSharedVectors() {
        val tv = loadVectors()
        val sasObj = tv.getJSONObject("sas")
        val sas = CryptoBox.computeSas(
            z = CryptoBox.hexToBytes(sasObj.getString("z_hex")),
            macNonce = CryptoBox.hexToBytes(sasObj.getString("macNonce_hex")),
            phoneNonce = CryptoBox.hexToBytes(sasObj.getString("phoneNonce_hex")),
            macEphPub = CryptoBox.hexToBytes(sasObj.getString("macEphPub_hex")),
            phoneEphPub = CryptoBox.hexToBytes(sasObj.getString("phoneEphPub_hex")),
            macIdPub = CryptoBox.hexToBytes(sasObj.getString("macIdPub_hex")),
            phoneIdPub = CryptoBox.hexToBytes(sasObj.getString("phoneIdPub_hex"))
        )
        assertEquals(sasObj.getString("sas"), sas)
        assertTrue(Regex("\\d{6}").matches(sas))

        val proofObj = tv.getJSONObject("pairProof")
        val proof = CryptoBox.pairProof(
            CryptoBox.hexToBytes(proofObj.getString("z_hex")),
            CryptoBox.hexToBytes(proofObj.getString("macIdPub_hex")),
            CryptoBox.hexToBytes(proofObj.getString("phoneIdPub_hex")),
            CryptoBox.hexToBytes(proofObj.getString("phoneNonce_hex"))
        )
        assertEquals(proofObj.getString("hmac_sha256_hex"), CryptoBox.bytesToHex(proof))
    }

    @Test
    fun transcriptsMatchSharedHex() {
        val tv = loadVectors()
        val sas = tv.getJSONObject("sas")
        val macId = CryptoBox.hexToBytes(sas.getString("macIdPub_hex"))
        val phoneId = CryptoBox.hexToBytes(sas.getString("phoneIdPub_hex"))

        val auth = CryptoBox.authTranscript(
            ByteArray(32) { (11 + it).toByte() },
            ByteArray(32) { (41 + it).toByte() },
            macId, phoneId
        )
        assertEquals(tv.getString("authTranscript_hex"), CryptoBox.bytesToHex(auth))

        val pc = CryptoBox.pairCompleteTranscript(
            ByteArray(32) { (101 + it).toByte() },
            ByteArray(32) { (201 + it).toByte() },
            macId, phoneId
        )
        assertEquals(tv.getString("pairCompleteTranscript_hex"), CryptoBox.bytesToHex(pc))
    }

    @Test
    fun ed25519Rfc8032VectorAndTamperDetection() {
        val tv = loadVectors().getJSONObject("ed25519_rfc8032_vector1")
        val seed = CryptoBox.hexToBytes(tv.getString("seed_hex"))
        val pub = CryptoBox.hexToBytes(tv.getString("public_hex"))
        val msg = CryptoBox.hexToBytes(tv.getString("message_hex"))
        val expectedSig = CryptoBox.hexToBytes(tv.getString("signature_hex"))

        val sig = CryptoBox.ed25519Sign(seed, msg)
        assertEquals(64, sig.size)
        assertArrayEquals(expectedSig, sig) // Java JCA signs deterministically per RFC 8032
        assertTrue(CryptoBox.ed25519Verify(pub, msg, expectedSig)) // Also cross-verifies CryptoKit's fixed vector when used
        assertFalse(CryptoBox.ed25519Verify(pub, byteArrayOf(1), sig))

        // Cross-verify a known CryptoKit-produced signature from macOS arm64 (proves Mac->Android auth interop)
        val ckHelloSig = CryptoBox.hexToBytes("28f74c637009f1fafff3475fe9eca7d35201173b2840545ae578058b2ec5372d4509235202e6356c46ce05eaac6736aabdc2e88fc555bb11afbce30b43272104")
        assertTrue("Java must verify CryptoKit signature for hello", CryptoBox.ed25519Verify(pub, "hello".toByteArray(), ckHelloSig))

        val (genSeed, genPub) = CryptoBox.generateEd25519()
        val s2 = CryptoBox.ed25519Sign(genSeed, byteArrayOf(10, 20, 30))
        assertTrue(CryptoBox.ed25519Verify(genPub, byteArrayOf(10, 20, 30), s2))
    }

    @Test
    fun x25519Rfc7748Vector() {
        val tv = loadVectors().getJSONObject("x25519_rfc7748_vector1")
        val priv = CryptoBox.hexToBytes(tv.getString("private_hex"))
        val pub = CryptoBox.hexToBytes(tv.getString("public_hex"))
        assertEquals(tv.getString("public_hex"), CryptoBox.bytesToHex(CryptoBox.x25519PublicFromPrivate(priv)))
        val z = CryptoBox.x25519SharedSecret(priv, pub)
        assertEquals(tv.getString("shared_hex"), CryptoBox.bytesToHex(z))
    }

    @Test
    fun aesGcmRoundTripAndTamperRejection() {
        val key = CryptoBox.randomBytes(32)
        val msg = "private key seed material".toByteArray()
        val enc = CryptoBox.aesGcmEncrypt(key, msg)
        assertArrayEquals(msg, CryptoBox.aesGcmDecrypt(key, enc))
        enc[enc.size - 1] = (enc[enc.size - 1].toInt() xor 1).toByte()
        try {
            CryptoBox.aesGcmDecrypt(key, enc)
            fail("Tampered ciphertext must fail GCM tag verification")
        } catch (_: Exception) { }
    }
}
