package app.sat.android.security

import android.content.Context
import java.io.File
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLServerSocketFactory

class TlsCertManager(private val context: Context, private val cipher: KeystoreCipher = KeystoreCipher(), filePrefix: String = "sat_tls") {
    private val keyFile = File(context.filesDir, "${filePrefix}_key_v1.bin")
    private val certFile = File(context.filesDir, "${filePrefix}_cert_v1.der")

    val certificate: X509Certificate
    private val privateKey: java.security.PrivateKey
    val certSha256Hex: String
        get() = CryptoBox.sha256Hex(certificate.encoded)

    init {
        var loaded: Pair<java.security.PrivateKey, X509Certificate>? = null
        if (keyFile.exists() && certFile.exists()) {
            try {
                val pkcs8 = cipher.decrypt(keyFile.readBytes())
                val pk = java.security.KeyFactory.getInstance("EC")
                    .generatePrivate(java.security.spec.PKCS8EncodedKeySpec(pkcs8))
                val cert = java.security.cert.CertificateFactory.getInstance("X.509")
                    .generateCertificate(certFile.inputStream()) as X509Certificate
                loaded = Pair(pk, cert)
            } catch (_: Exception) {
                loaded = null
            }
        }
        if (loaded == null) {
            val gen = KeyPairGenerator.getInstance("EC")
            gen.initialize(ECGenParameterSpec("secp256r1"))
            val kp: KeyPair = gen.generateKeyPair()
            val now = System.currentTimeMillis()
            val cert = SimpleX509.generateSelfSigned(
                kp,
                "SAT-${CryptoBox.bytesToHex(CryptoBox.randomBytes(6))}",
                now - 86_400_000L,
                now + 10L * 365 * 86_400_000L
            )
            val tmp = File(keyFile.parentFile, keyFile.name + ".tmp")
            tmp.writeBytes(cipher.encrypt(kp.private.encoded))
            if (!tmp.renameTo(keyFile)) {
                keyFile.writeBytes(cipher.encrypt(kp.private.encoded))
                tmp.delete()
            }
            certFile.writeBytes(cert.encoded)
            privateKey = kp.private
            certificate = cert
        } else {
            privateKey = loaded.first
            certificate = loaded.second
        }
    }

    fun createServerSocketFactory(): SSLServerSocketFactory {
        val password = "sat-local-p12".toCharArray()
        val ks = KeyStore.getInstance("PKCS12")
        ks.load(null, null)
        ks.setKeyEntry("sat", privateKey, password, arrayOf(certificate))
        val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm())
        kmf.init(ks, password)
        val ctx = SSLContext.getInstance("TLS")
        ctx.init(kmf.keyManagers, null, SecureRandom())
        return ctx.serverSocketFactory
    }
}
