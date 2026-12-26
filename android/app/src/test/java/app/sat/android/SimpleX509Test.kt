package app.sat.android

import app.sat.android.security.SimpleX509
import org.junit.Assert.*
import org.junit.Test
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetAddress
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.spec.ECGenParameterSpec
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket

class SimpleX509Test {

    @Test
    fun selfSignedEcdsaCertPerformsRealTls13Handshake() {
        val gen = KeyPairGenerator.getInstance("EC")
        gen.initialize(ECGenParameterSpec("secp256r1"))
        val kp = gen.generateKeyPair()
        val now = System.currentTimeMillis()
        val cert = SimpleX509.generateSelfSigned(kp, "SAT-TestServer", now - 60_000, now + 86_400_000)

        assertEquals("EC", cert.publicKey.algorithm)
        cert.verify(cert.publicKey)
        cert.checkValidity()

        val pass = "test-pass".toCharArray()
        val ks = KeyStore.getInstance("PKCS12")
        ks.load(null, null)
        ks.setKeyEntry("server", kp.private, pass, arrayOf(cert))
        val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm())
        kmf.init(ks, pass)
        val serverCtx = SSLContext.getInstance("TLS")
        serverCtx.init(kmf.keyManagers, null, null)

        val trustKs = KeyStore.getInstance("PKCS12")
        trustKs.load(null, null)
        trustKs.setCertificateEntry("server", cert)
        val tmf = javax.net.ssl.TrustManagerFactory.getInstance(javax.net.ssl.TrustManagerFactory.getDefaultAlgorithm())
        tmf.init(trustKs)
        val clientCtx = SSLContext.getInstance("TLS")
        clientCtx.init(null, tmf.trustManagers, null)

        val serverSocket = serverCtx.serverSocketFactory.createServerSocket(0, 4, InetAddress.getByName("127.0.0.1")) as javax.net.ssl.SSLServerSocket
        serverSocket.enabledProtocols = arrayOf("TLSv1.3")

        val serverThread = Thread {
            val s = serverSocket.accept() as SSLSocket
            s.enabledProtocols = arrayOf("TLSv1.3")
            val inp = DataInputStream(s.inputStream)
            val out = DataOutputStream(s.outputStream)
            val cmd = inp.readUTF()
            out.writeUTF("ACK:" + cmd)
            out.flush()
            s.close()
        }
        serverThread.start()

        val client = clientCtx.socketFactory.createSocket("127.0.0.1", serverSocket.localPort) as SSLSocket
        client.enabledProtocols = arrayOf("TLSv1.3")
        client.startHandshake()
        assertEquals("TLSv1.3", client.session.protocol)
        // Verify server cert presented over TLS matches our generated certificate
        val peerCert = client.session.peerCertificates.first()
        assertArrayEquals(cert.encoded, peerCert.encoded)

        val out = DataOutputStream(client.outputStream)
        val inp = DataInputStream(client.inputStream)
        out.writeUTF("hello-tls13")
        out.flush()
        assertEquals("ACK:hello-tls13", inp.readUTF())

        client.close()
        serverThread.join(5000)
        serverSocket.close()
    }
}
