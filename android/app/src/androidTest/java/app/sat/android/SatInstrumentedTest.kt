package app.sat.android

import android.content.Intent
import android.net.Uri
import android.os.Build
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import app.sat.android.protocol.ConflictPolicy
import app.sat.android.protocol.OpenFlag
import app.sat.android.protocol.RenameFlag
import app.sat.android.protocol.SatException
import app.sat.android.protocol.SetAttrMask
import app.sat.android.protocol.Status
import app.sat.android.security.CryptoBox
import app.sat.android.security.KeystoreCipher
import app.sat.android.security.PairedDeviceStore
import app.sat.android.security.TlsCertManager
import app.sat.android.storage.SafStorage
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.io.DataInputStream
import java.io.DataOutputStream
import javax.net.ssl.SSLSocket

@RunWith(AndroidJUnit4::class)
class SatInstrumentedTest {

    @Test
    fun androidKeystoreEncryptsAndDecrypts() {
        val cipher = KeystoreCipher("sat_instrumented_test_key")
        val plaintext = "sensitive-ed25519-seed-material-test".toByteArray()
        val enc = cipher.encrypt(plaintext)
        assertFalse(enc.toString(Charsets.ISO_8859_1).contains("sensitive"))
        val dec = cipher.decrypt(enc)
        assertArrayEquals(plaintext, dec)
    }

    @Test
    fun tlsCertificateWorksWithAndroidTls13Socket() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        context.filesDir.listFiles()?.filter { it.name.startsWith("test_tls_instr") }?.forEach { it.delete() }
        val cipher = KeystoreCipher("sat_instrumented_tls_test_key")
        val manager = TlsCertManager(context, cipher, filePrefix = "test_tls_instr")
        try {
            assertEquals(64, manager.certSha256Hex.length)
            assertTrue(manager.certificate.encoded.size > 100)

            val factory = manager.createServerSocketFactory()
            val server = factory.createServerSocket(0, 4, java.net.InetAddress.getByName("127.0.0.1")) as javax.net.ssl.SSLServerSocket
            server.enabledProtocols = arrayOf("TLSv1.3")

            val t = Thread {
                val s = server.accept() as SSLSocket
                s.enabledProtocols = arrayOf("TLSv1.3")
                val inp = DataInputStream(s.inputStream)
                val out = DataOutputStream(s.outputStream)
                val cmd = inp.readUTF()
                out.writeUTF("OK:" + cmd)
                out.flush()
                s.close()
            }
            t.start()

            val tmf = javax.net.ssl.TrustManagerFactory.getInstance(javax.net.ssl.TrustManagerFactory.getDefaultAlgorithm())
            val ks = java.security.KeyStore.getInstance("PKCS12")
            ks.load(null, null)
            ks.setCertificateEntry("self", manager.certificate)
            tmf.init(ks)
            val clientCtx = javax.net.ssl.SSLContext.getInstance("TLS")
            clientCtx.init(null, tmf.trustManagers, null)
            val client = clientCtx.socketFactory.createSocket("127.0.0.1", server.localPort) as SSLSocket
            client.enabledProtocols = arrayOf("TLSv1.3")
            client.startHandshake()
            assertEquals("TLSv1.3", client.session.protocol)
            DataOutputStream(client.outputStream).apply { writeUTF("galaxy"); flush() }
            assertEquals("OK:galaxy", DataInputStream(client.inputStream).readUTF())
            client.close()
            t.join(5000)
            server.close()
        } finally {
            context.filesDir.listFiles()?.filter { it.name.startsWith("test_tls_instr") }?.forEach { it.delete() }
        }
    }

    @Test
    fun pairedStorePersistsAndRevokesOnDevice() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        context.filesDir.listFiles()?.filter { it.name.startsWith("test_paired_store") }?.forEach { it.delete() }
        val store = PairedDeviceStore(context, KeystoreCipher("sat_instrumented_paired_key"), fileName = "test_paired_store.bin")
        val testId = "instrumented-test-" + System.currentTimeMillis()
        val (seed, pub) = CryptoBox.generateEd25519()
        try {
            store.add(testId, "Test Mac Instrumented", pub)
            val found = store.findByPublicKey(pub)
            assertNotNull(found)
            assertEquals("Test Mac Instrumented", found?.name)
            val store2 = PairedDeviceStore(context, KeystoreCipher("sat_instrumented_paired_key"), fileName = "test_paired_store.bin")
            assertNotNull(store2.findByInstallId(testId))
        } finally {
            store.remove(testId)
            File(context.filesDir, "test_paired_store.bin").delete()
        }
        assertNull(store.findByInstallId(testId))
    }

    @Test
    fun safStorageEndToEndInDedicatedSatTestFolder() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val app = context.applicationContext as SatApplication
        val storage = app.activeStorage()
        if (!storage.hasStorageAccess()) {
            // Test marked skipped-by-assumption when storage permission hasn't been granted interactively yet
            org.junit.Assume.assumeTrue("Storage access not yet granted on device", false)
            return
        }

        val dirName = "SAT_Test"
        val dirPath = "/$dirName"
        // Clean any leftover test directory from prior run safely (only SAT_Test)
        runCatching { storage.rmdir(dirPath) }
        val (_, dirCreated) = storage.mkdir(dirPath, ConflictPolicy.FAIL)
        assertEquals(dirPath, dirCreated)

        try {
            // 1. Create and write a file via staging handle, commit on release
            val filePath = "$dirPath/hello.bin"
            val (h1, open1) = storage.open(filePath, OpenFlag.WRITE or OpenFlag.CREATE or OpenFlag.TRUNCATE, ConflictPolicy.FAIL, "test-session")
            val payload = ByteArray(256 * 1024) { (it % 251).toByte() }
            val written = storage.write(h1, 0, payload)
            assertEquals(payload.size.toLong(), written)
            storage.flush(h1)
            val (committedInfo, _) = storage.release(h1, commit = true)
            assertEquals(payload.size.toLong(), committedInfo.size)
            assertEquals(payload.size.toLong(), storage.stat(filePath).size)

            // 2. Random access write at offset (non-truncating update via staging must preserve other bytes)
            val (h2, _) = storage.open(filePath, OpenFlag.WRITE, ConflictPolicy.FAIL, "test-session")
            val patch = byteArrayOf(9, 8, 7, 6)
            storage.write(h2, 1000, patch)
            storage.release(h2, commit = true)
            val rOpen = storage.open(filePath, 0, ConflictPolicy.FAIL, "test-session")
            val rh = rOpen.first
            val rinfo = rOpen.second.first
            assertEquals(payload.size.toLong(), rinfo.size)
            val first10 = storage.read(rh, 0, 10)
            assertArrayEquals(payload.copyOfRange(0, 10), first10)
            val aroundPatch = storage.read(rh, 998, 8)
            assertArrayEquals(byteArrayOf(payload[998], payload[999], 9, 8, 7, 6, payload[1004], payload[1005]), aroundPatch)
            val eofRead = storage.read(rh, payload.size.toLong() - 4, 100)
            assertEquals(4, eofRead.size)
            storage.release(rh, commit = false)

            // 3. Truncate via SETATTR
            val updated = storage.setattr(filePath, SetAttrMask.SIZE, 1024, 0, 0, 0)
            assertEquals(1024L, updated.size)

            // 4. SHA-256 verification
            val (sizeHashed, digest) = storage.sha256(filePath)
            assertEquals(1024L, sizeHashed)
            assertEquals(32, digest.size)

            // 5. Rename & move across directories
            val subDir = "$dirPath/sub"
            storage.mkdir(subDir, ConflictPolicy.FAIL)
            val (movedInfo, movedPath) = storage.rename(filePath, "$subDir/renamed.bin", RenameFlag.OVERWRITE)
            assertEquals("$subDir/renamed.bin", movedPath)
            assertEquals(1024L, movedInfo.size)
            assertThrows(SatException::class.java) { storage.stat(filePath) }

            // 6. Uncommitted write abort must NOT corrupt or delete existing destination
            val (hAbort, _) = storage.open("$subDir/renamed.bin", OpenFlag.WRITE or OpenFlag.TRUNCATE, ConflictPolicy.FAIL, "test-session")
            storage.write(hAbort, 0, ByteArray(500) { 0x42 })
            storage.release(hAbort, commit = false)
            assertEquals(1024L, storage.stat("$subDir/renamed.bin").size)

            // 7. RMDIR non-empty returns NOTEMPTY, then cleanup removes files and directories
            assertThrows(SatException::class.java) { storage.rmdir(subDir) }
            val (page, hasMore, _) = storage.readdir(subDir, 0, 100)
            assertEquals(1, page.size)
            assertFalse(hasMore)

            storage.unlink("$subDir/renamed.bin")
            storage.rmdir(subDir)
        } finally {
            // Best-effort remove any remaining children inside SAT_Test only
            runCatching {
                val (children, _, _) = storage.readdir(dirPath, 0, 1000)
                for (c in children) {
                    if (c.isDir) storage.rmdir("$dirPath/${c.name}") else storage.unlink("$dirPath/${c.name}")
                }
                storage.rmdir(dirPath)
            }
        }
        // Confirm cleanup succeeded
        assertThrows(SatException::class.java) { storage.stat(dirPath) }
    }

    @Test
    fun resumableUploadCommitsWithSha256() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val app = context.applicationContext as SatApplication
        val storage = app.activeStorage()
        if (!storage.hasStorageAccess()) {
            org.junit.Assume.assumeTrue("Storage access not yet granted on device", false)
            return
        }
        val dirPath = "/SAT_Test_Xfer"
        runCatching { storage.rmdir(dirPath) }
        storage.mkdir(dirPath, ConflictPolicy.FAIL)
        val dest = "$dirPath/verified_upload.bin"
        try {
            val payload = ByteArray(3 * 1024 * 1024 + 12345) { (it * 31 % 256).toByte() }
            val expectedSha = CryptoBox.bytesToHex(CryptoBox.sha256(payload))

            val start1 = storage.xferStart(dest, payload.size.toLong(), expectedSha, ConflictPolicy.REPLACE)
            assertFalse(start1.fourth)
            assertEquals(0L, start1.first)
            val token = start1.second

            // Write first 1 MiB, simulate interruption (abort handle close by committing nothing)
            val partA = payload.copyOfRange(0, 1024 * 1024)
            storage.xferWrite(token, 0, partA)

            // Query resume offset
            val query = storage.xferQuery(dest, payload.size.toLong(), expectedSha)
            assertTrue(query.third)
            assertEquals(1024 * 1024.toLong(), query.first)

            // Resume from offset
            val start2 = storage.xferStart(dest, payload.size.toLong(), expectedSha, ConflictPolicy.REPLACE)
            assertEquals(1024 * 1024.toLong(), start2.first)
            val remainder = payload.copyOfRange(1024 * 1024, payload.size)
            val newOffset = storage.xferWrite(start2.second, 1024 * 1024L, remainder)
            assertEquals(payload.size.toLong(), newOffset)

            val (committed, finalPath) = storage.xferCommit(start2.second)
            assertEquals(dest, finalPath)
            assertEquals(payload.size.toLong(), committed.size)
            val (_, diskSha) = storage.sha256(dest)
            assertArrayEquals(CryptoBox.sha256(payload), diskSha)

            // Corrupt-hash upload must NEVER touch destination
            val badSha = CryptoBox.bytesToHex(ByteArray(32) { 0x11 })
            val badStart = storage.xferStart("$dirPath/bad.bin", 100, badSha, ConflictPolicy.REPLACE)
            storage.xferWrite(badStart.second, 0, ByteArray(100) { 1 })
            try {
                storage.xferCommit(badStart.second)
                fail("Commit with wrong SHA-256 must fail")
            } catch (e: SatException) {
                assertEquals(Status.IO, e.code)
            } finally {
                storage.xferAbort(badStart.second)
            }
        } finally {
            runCatching {
                val (children, _, _) = storage.readdir(dirPath, 0, 100)
                for (c in children) storage.unlink("$dirPath/${c.name}")
                storage.rmdir(dirPath)
            }
        }
    }
}
