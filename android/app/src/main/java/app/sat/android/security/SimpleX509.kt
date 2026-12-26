package app.sat.android.security

import java.io.ByteArrayInputStream
import java.math.BigInteger
import java.security.KeyPair
import java.security.Signature
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * Minimal, dependency-free X.509 v3 certificate DER encoder for a self-signed ECDSA P-256 server leaf.
 *
 * We intentionally avoid BouncyCastle on Android: Android's runtime boot classpath contains its own older
 * org.bouncycastle.* classes which shadow application libraries and cause NoSuchMethodError at runtime.
 * JCA performs the actual ECDSA signing; JCA's X.509 CertificateFactory parses and canonicalizes the result.
 */
object SimpleX509 {

    private val OID_ECDSA_SHA256 = byteArrayOf(0x2A, 0x86.toByte(), 0x48, 0xCE.toByte(), 0x3D, 0x04, 0x03, 0x02)
    private val OID_COMMON_NAME = byteArrayOf(0x55, 0x04, 0x03) // 2.5.4.3

    private fun tlv(tag: Int, content: ByteArray): ByteArray {
        val out = ArrayList<Byte>(content.size + 6)
        out.add(tag.toByte())
        val len = content.size
        when {
            len < 0x80 -> out.add(len.toByte())
            len <= 0xFF -> {
                out.add(0x81.toByte())
                out.add(len.toByte())
            }
            len <= 0xFFFF -> {
                out.add(0x82.toByte())
                out.add(((len ushr 8) and 0xFF).toByte())
                out.add((len and 0xFF).toByte())
            }
            else -> {
                out.add(0x83.toByte())
                out.add(((len ushr 16) and 0xFF).toByte())
                out.add(((len ushr 8) and 0xFF).toByte())
                out.add((len and 0xFF).toByte())
            }
        }
        return CryptoBox.concat(out.toByteArray().let { b -> ByteArray(b.size) { i -> b[i] } }, content)
    }

    private fun sequence(vararg elements: ByteArray): ByteArray = tlv(0x30, CryptoBox.concat(*elements))
    private fun oid(oidBytes: ByteArray): ByteArray = tlv(0x06, oidBytes)
    private fun integer(value: BigInteger): ByteArray = tlv(0x02, value.toByteArray())

    private fun algorithmIdentifierEcdsaSha256(): ByteArray =
        sequence(oid(OID_ECDSA_SHA256))

    private fun commonName(name: String): ByteArray =
        sequence(tlv(0x31, sequence(oid(OID_COMMON_NAME), tlv(0x0C, name.toByteArray(Charsets.UTF_8)))))

    private fun utcTime(ms: Long): ByteArray {
        val sdf = SimpleDateFormat("yyMMddHHmmss'Z'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }
        return tlv(0x17, sdf.format(Date(ms)).toByteArray(Charsets.US_ASCII))
    }

    fun generateSelfSigned(
        keyPair: KeyPair,
        commonName: String,
        notBeforeMs: Long,
        notAfterMs: Long,
        serial: BigInteger = BigInteger(120, java.security.SecureRandom()).abs().add(BigInteger.ONE)
    ): X509Certificate {
        val version = tlv(0xA0, integer(BigInteger.valueOf(2))) // v3
        val serialDer = integer(serial)
        val sigAlg = algorithmIdentifierEcdsaSha256()
        val subject = commonName(commonName)
        val validity = sequence(utcTime(notBeforeMs), utcTime(notAfterMs))
        val spki = keyPair.public.encoded // Already DER SubjectPublicKeyInfo

        val tbs = sequence(version, serialDer, sigAlg, subject, validity, subject, spki)
        val signer = Signature.getInstance("SHA256withECDSA")
        signer.initSign(keyPair.private)
        signer.update(tbs)
        val sigDer = signer.sign()

        val bitString = tlv(0x03, CryptoBox.concat(byteArrayOf(0x00), sigDer))
        val certDer = sequence(tbs, sigAlg, bitString)

        val factory = CertificateFactory.getInstance("X.509")
        val parsed = factory.generateCertificate(ByteArrayInputStream(certDer)) as X509Certificate
        parsed.verify(keyPair.public)
        parsed.checkValidity()
        return parsed
    }
}
