package app.sat.android.server

import android.content.Context
import android.os.Build
import android.util.Log
import app.sat.android.protocol.ByteReader
import app.sat.android.protocol.ByteWriter
import app.sat.android.protocol.ConflictPolicy
import app.sat.android.protocol.EntryInfo
import app.sat.android.protocol.Frame
import app.sat.android.protocol.OpenFlag
import app.sat.android.protocol.Op
import app.sat.android.protocol.Protocol
import app.sat.android.protocol.SatException
import app.sat.android.protocol.Status
import app.sat.android.security.CryptoBox
import app.sat.android.security.IdentityManager
import app.sat.android.security.PairedDeviceStore
import app.sat.android.security.TlsCertManager
import app.sat.android.storage.SafStorage
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.EOFException
import java.io.InputStream
import java.net.BindException
import java.net.InetSocketAddress
import java.net.SocketException
import java.net.SocketTimeoutException
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

data class ServerConfig(
    val port: Int = SatServer.DEFAULT_PORT,
    val deviceDisplayName: String,
    val allowPairing: Boolean = true
)

data class ServerSnapshot(
    val running: Boolean,
    val port: Int,
    val connectedMacNames: List<String>,
    val openSocketCount: Int
)

class SatServer(
    private val appContext: Context,
    private val storageProvider: () -> app.sat.android.storage.StorageBackend,
    private val identity: IdentityManager,
    private val tls: TlsCertManager,
    private val paired: PairedDeviceStore,
    private val pairingCoordinator: PairingCoordinator,
    private val configProvider: () -> ServerConfig,
    private val phoneInstallIdProvider: () -> String,
    private val onStatusChanged: () -> Unit = {}
) {
    private val storage: app.sat.android.storage.StorageBackend get() = storageProvider()

    companion object {
        private const val TAG = "SAT-Server"
        const val DEFAULT_PORT = 47654
        const val SERVER_MAX_CHUNK: Int = 4 * 1024 * 1024 // 4 MiB
        private const val MAX_IN_FLIGHT_PER_SOCKET = 24
        private const val MAX_GLOBAL_IN_FLIGHT = 80
        private val PREFS = "sat_identity_prefs"
        private val KEY_INSTALL_UUID = "install_uuid"
    }

    @Volatile
    private var running = false

    @Volatile
    private var boundPort: Int = 0

    private var serverSocket: SSLServerSocket? = null
    private var acceptJob: Job? = null
    private var watchdogJob: Job? = null
    private var serverScope: CoroutineScope? = null
    private var ioDispatcher: java.util.concurrent.ExecutorService? = null
    private val globalSemaphore = Semaphore(MAX_GLOBAL_IN_FLIGHT)
    private val connections = ConcurrentHashMap<String, ClientConnection>()

    class ClientConnection(
        val id: String,
        val socket: SSLSocket,
        val parentJob: Job
    ) {
        val input: InputStream = BufferedInputStream(socket.inputStream, 256 * 1024)
        val output = BufferedOutputStream(socket.outputStream, 256 * 1024)
        val writeLock = Any()
        val closedFlag = AtomicBoolean(false)
        val scopeJob = SupervisorJob(parentJob)
        val scope = CoroutineScope(scopeJob)
        val localSemaphore = Semaphore(MAX_IN_FLIGHT_PER_SOCKET)

        @Volatile var lastActivityMs: Long = System.currentTimeMillis()
        @Volatile var authenticatedMacInstallId: String? = null
        @Volatile var authenticatedMacPub32: ByteArray? = null

        // Per-socket handshake / pairing state
        var pendingClientNonce: ByteArray? = null
        var pendingServerNonce: ByteArray? = null
        var pendingMacIdPub: ByteArray? = null
        var pendingMacInstallId: String? = null
        var pendingAuthPubVerified: Boolean = false
        @Volatile var pairingInProgress: Boolean = false

        data class PendingPair(
            val macInstallId: String,
            val macName: String,
            val macIdPub: ByteArray,
            val macNonce: ByteArray,
            val phoneNonce: ByteArray,
            val z: ByteArray,
            val sas: String
        )
        var pendingPair: PendingPair? = null

        val isClosed: Boolean get() = closedFlag.get()

        fun close() {
            if (closedFlag.compareAndSet(false, true)) {
                scopeJob.cancel()
                runCatching { socket.close() }
            }
        }

        fun writeResponse(bytes: ByteArray) {
            if (isClosed) return
            synchronized(writeLock) {
                if (isClosed) return
                output.write(bytes)
                output.flush()
            }
        }
    }

    val isRunning: Boolean get() = running
    val localPort: Int get() = boundPort

    fun connectedMacNames(): List<String> {
        val ids = connections.values
            .filter { !it.isClosed && it.authenticatedMacInstallId != null }
            .mapNotNull { it.authenticatedMacInstallId }
            .toSet()
        return ids.mapNotNull { paired.findByInstallId(it)?.name }
    }

    fun start() {
        if (running) return
        storage.startJanitor()
        storage.cleanupStaleSidecars()

        val cfg = configProvider()
        val serverSocketFactory = tls.createServerSocketFactory()
        val sslServerSocket = serverSocketFactory.createServerSocket() as SSLServerSocket
        sslServerSocket.enabledProtocols = arrayOf("TLSv1.3")
        sslServerSocket.reuseAddress = true
        sslServerSocket.soTimeout = 10_000

        try {
            sslServerSocket.bind(InetSocketAddress("0.0.0.0", cfg.port))
        } catch (e: BindException) {
            Log.w(TAG, "Port ${cfg.port} busy (${e.message}); binding an ephemeral port advertised via mDNS")
            sslServerSocket.bind(InetSocketAddress("0.0.0.0", 0))
        }

        boundPort = sslServerSocket.localPort
        serverSocket = sslServerSocket
        val executor = Executors.newFixedThreadPool(40) { r ->
            Thread(r, "SAT-Worker").apply { isDaemon = true }
        }
        ioDispatcher = executor
        val dispatcher = executor.asCoroutineDispatcher()
        val rootJob = SupervisorJob()
        val rootScope = CoroutineScope(dispatcher + rootJob)
        serverScope = rootScope
        running = true

        acceptJob = rootScope.launch {
            Log.i(TAG, "SAT TLS 1.3 server listening on port $boundPort")
            onStatusChanged()
            while (isActive && running) {
                val rawSocket = try {
                    sslServerSocket.accept()
                } catch (e: SocketTimeoutException) {
                    continue
                } catch (e: Exception) {
                    if (running) Log.w(TAG, "Accept failed: ${e.message}")
                    break
                }
                try {
                    val sslSocket = rawSocket as SSLSocket
                    sslSocket.enabledProtocols = arrayOf("TLSv1.3")
                    sslSocket.tcpNoDelay = true
                    sslSocket.keepAlive = true
                    sslSocket.soTimeout = 15_000
                    runCatching { sslSocket.receiveBufferSize = 4 * 1024 * 1024 }
                    runCatching { sslSocket.sendBufferSize = 4 * 1024 * 1024 }

                    val conn = ClientConnection(UUID.randomUUID().toString(), sslSocket, rootJob)
                    connections[conn.id] = conn
                    launch {
                        try {
                            sslSocket.startHandshake()
                            sslSocket.soTimeout = 0
                            conn.lastActivityMs = System.currentTimeMillis()
                            runConnection(conn)
                        } catch (e: Exception) {
                            Log.d(TAG, "Connection ended during handshake/setup: ${e.message}")
                        } finally {
                            cleanupConnection(conn)
                        }
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "Failed to initialize accepted socket", e)
                    runCatching { rawSocket.close() }
                }
            }
        }

        watchdogJob = rootScope.launch {
            while (isActive && running) {
                delay(5_000L)
                val now = System.currentTimeMillis()
                for (conn in connections.values) {
                    val idle = now - conn.lastActivityMs
                    val unauthTimeout = if (conn.pairingInProgress) 180_000L else 35_000L
                    if (conn.authenticatedMacInstallId == null && idle > unauthTimeout) {
                        Log.d(TAG, "Closing unauthenticated idle socket ${conn.id.take(6)}")
                        conn.close()
                        cleanupConnection(conn)
                    } else if (conn.authenticatedMacInstallId != null && idle > 65_000L) {
                        Log.d(TAG, "Closing silent authenticated socket ${conn.id.take(6)} (missed heartbeats)")
                        conn.close()
                        cleanupConnection(conn)
                    }
                }
                onStatusChanged()
            }
        }
    }

    fun stop() {
        if (!running) return
        running = false
        runCatching { serverSocket?.close() }
        serverSocket = null
        for (conn in connections.values) {
            conn.close()
        }
        connections.clear()
        pairingCoordinator.cancelAll()
        serverScope?.cancel()
        serverScope = null
        ioDispatcher?.shutdownNow()
        ioDispatcher = null
        storage.closeAllHandles()
        onStatusChanged()
    }

    fun disconnectMac(installId: String) {
        for (conn in connections.values) {
            if (conn.authenticatedMacInstallId == installId) {
                conn.close()
                cleanupConnection(conn)
            }
        }
        onStatusChanged()
    }

    private fun cleanupConnection(conn: ClientConnection) {
        val wasPresent = connections.remove(conn.id) != null
        conn.close()
        storage.markSessionDisconnected(conn.id)
        // Immediately release non-committed handles only when session is fully closed; janitor handles grace.
        conn.pairingInProgress = false
        if (wasPresent) {
            Log.i(TAG, "Socket closed ${conn.id.take(6)} (wasAuthed=${conn.authenticatedMacInstallId != null})")
            onStatusChanged()
        }
    }

    private fun runConnection(conn: ClientConnection) {
        while (running && !conn.isClosed) {
            val frame = try {
                Frame.readFrom(conn.input)
            } catch (e: EOFException) {
                break
            } catch (e: Exception) {
                if (running && !conn.isClosed) Log.d(TAG, "Socket read ended (${conn.id.take(6)}): ${e.message}")
                break
            }
            conn.lastActivityMs = System.currentTimeMillis()

            if (frame.isResponse) continue // Clients never send response frames; ignore defensively.

            if (frame.opcode == Op.PING) {
                // Heartbeats bypass the worker semaphore so they never queue behind bulk transfers.
                try {
                    handlePing(conn, frame)
                } catch (e: Exception) {
                    break
                }
                continue
            }

            if (frame.opcode == Op.PAIR_DECISION) {
                // Human-in-the-loop approval can wait up to 120s; never consume I/O semaphore slots while waiting.
                conn.scope.launch { handleFrameSafely(conn, frame) }
                continue
            }

            conn.scope.launch {
                conn.localSemaphore.withPermit {
                    globalSemaphore.withPermit {
                        if (!conn.isClosed) handleFrameSafely(conn, frame)
                    }
                }
            }
        }
    }

    private fun writeOk(frame: Frame, extra: ByteWriter.() -> Unit = {}): ByteArray =
        Frame.response(frame, extra)

    private fun handlePing(conn: ClientConnection, frame: Frame) {
        val mac = currentAuthorizedMac(conn)
        if (mac == null) {
            conn.writeResponse(Frame.errorResponse(frame, Status.AUTH, "Authentication required"))
            return
        }
        val r = ByteReader(frame.payload)
        val nonce = r.u64()
        val stats = storage.statfs()
        conn.writeResponse(writeOk(frame) {
            u64(nonce)
            u64(System.currentTimeMillis().toLong())
            u64(stats[0])
            u64(stats[1])
        })
    }

    /** Checks socket auth state AND that the Mac is still present in the trust store (revocation takes effect immediately). */
    private fun currentAuthorizedMac(conn: ClientConnection): app.sat.android.security.PairedMac? {
        val id = conn.authenticatedMacInstallId ?: return null
        val pub = conn.authenticatedMacPub32 ?: return null
        val m = paired.findByInstallId(id) ?: return null
        if (!CryptoBox.constantTimeEquals(m.publicKey32, pub)) return null
        return m
    }

    private suspend fun handleFrameSafely(conn: ClientConnection, frame: Frame) {
        try {
            dispatch(conn, frame)
        } catch (ce: kotlinx.coroutines.CancellationException) {
            throw ce
        } catch (se: SatException) {
            if (!conn.isClosed) {
                runCatching { conn.writeResponse(Frame.errorResponse(frame, se.code, se.message ?: "Operation failed")) }
            }
            if (se.code == Status.AUTH) {
                conn.close()
                cleanupConnection(conn)
            }
        } catch (t: Throwable) {
            Log.e(TAG, "Error handling opcode 0x${frame.opcode.toString(16)}", t)
            if (!conn.isClosed) {
                val msg = if (currentAuthorizedMac(conn) != null) (t.message ?: "Internal error") else "Operation failed"
                runCatching { conn.writeResponse(Frame.errorResponse(frame, Status.IO, msg.take(300))) }
            }
        }
    }

    private suspend fun dispatch(conn: ClientConnection, frame: Frame) {
        when (frame.opcode) {
            Op.PAIR_START -> { handlePairStart(conn, frame); return }
            Op.PAIR_DECISION -> { handlePairDecision(conn, frame); return }
            Op.AUTH_BEGIN -> { handleAuthBegin(conn, frame); return }
            Op.AUTH_FINISH -> { handleAuthFinish(conn, frame); return }
        }

        val mac = currentAuthorizedMac(conn)
        if (mac == null) {
            conn.writeResponse(Frame.errorResponse(frame, Status.AUTH, "Authentication required"))
            conn.close()
            return
        }

        val sessionId = conn.id
        when (frame.opcode) {
            Op.UNPAIR -> {
                val removed = paired.remove(mac.installId)
                conn.writeResponse(writeOk(frame))
                if (removed) disconnectMac(mac.installId)
            }

            Op.HELLO -> {
                val r = ByteReader(frame.payload)
                r.string() // clientName (informational)
                r.string() // clientVersion
                val requestedChunk = r.u32().toInt()
                val negotiated = if (requestedChunk <= 0) 1 * 1024 * 1024 else requestedChunk.coerceIn(64 * 1024, SERVER_MAX_CHUNK)
                val cfg = configProvider()
                conn.writeResponse(writeOk(frame) {
                    u32(negotiated.toLong())
                    u32(16)
                    string(cfg.deviceDisplayName)
                    string(Build.MODEL)
                    string(Build.VERSION.RELEASE)
                    u32(Build.VERSION.SDK_INT.toLong())
                })
            }

            Op.STATFS -> {
                val s = storage.statfs()
                conn.writeResponse(writeOk(frame) {
                    u64(s[0]); u64(s[1]); u32(s[2]); u32(255)
                })
            }

            Op.STAT -> {
                val r = ByteReader(frame.payload)
                val info = storage.stat(r.string())
                conn.writeResponse(writeOk(frame) { info.writeTo(this) })
            }

            Op.READDIR -> {
                val r = ByteReader(frame.payload)
                val path = r.string()
                val offset = r.u32().toInt()
                val maxCount = r.u32().toInt()
                val (page, hasMore, nextOffset) = storage.readdir(path, offset, maxCount)
                conn.writeResponse(writeOk(frame) {
                    u32(page.size.toLong())
                    for (e in page) e.writeTo(this)
                    bool(hasMore)
                    u32(nextOffset.toLong())
                })
            }

            Op.OPEN -> {
                val r = ByteReader(frame.payload)
                val path = r.string()
                val openMode = r.u32().toInt()
                val conflictPolicy = r.u32().toInt()
                val (handleId, infoAndPath) = storage.open(path, openMode, conflictPolicy, sessionId)
                val (info, actualPath) = infoAndPath
                conn.writeResponse(writeOk(frame) {
                    u64(handleId)
                    info.writeTo(this)
                    string(actualPath)
                })
            }

            Op.READ -> {
                val r = ByteReader(frame.payload)
                val handleId = r.u64()
                val offset = r.u64()
                val length = r.u32().toInt()
                if (length < 0 || length > SERVER_MAX_CHUNK) {
                    throw SatException(Status.INVAL, "Read chunk length out of bounds: $length")
                }
                val data = storage.read(handleId, offset, length)
                val out = ByteWriter(16 + data.size)
                    .u32(Status.OK.toLong()).string("")
                    .u32(data.size.toLong())
                    .raw(data)
                    .toByteArray()
                conn.writeResponse(Frame(frame.opcode or Protocol.RESPONSE_FLAG, frame.requestId, out).encode())
            }

            Op.WRITE -> {
                val r = ByteReader(frame.payload)
                val handleId = r.u64()
                val offset = r.u64()
                val length = r.u32().toInt()
                if (length < 0 || length > SERVER_MAX_CHUNK || r.remaining != length) {
                    throw SatException(Status.INVAL, "WRITE payload length mismatch")
                }
                val data = r.raw(length)
                val written = storage.write(handleId, offset, data)
                conn.writeResponse(writeOk(frame) { u64(written) })
            }

            Op.FLUSH -> {
                val r = ByteReader(frame.payload)
                val handleId = r.u64()
                r.bool() // fsync flag — we always fsync on FLUSH for write handles
                val info = storage.flush(handleId)
                conn.writeResponse(writeOk(frame) { info.writeTo(this) })
            }

            Op.RELEASE -> {
                val r = ByteReader(frame.payload)
                val handleId = r.u64()
                val commit = r.bool()
                val (info, finalPath) = storage.release(handleId, commit)
                conn.writeResponse(writeOk(frame) { info.writeTo(this); string(finalPath) })
            }

            Op.CREATE -> {
                val r = ByteReader(frame.payload)
                val path = r.string()
                val isDir = r.bool()
                val openMode = r.u32().toInt()
                val conflictPolicy = r.u32().toInt()
                if (isDir) {
                    val (info, actualPath) = storage.mkdir(path, conflictPolicy)
                    conn.writeResponse(writeOk(frame) { u64(0); info.writeTo(this); string(actualPath) })
                } else {
                    val (handleId, infoAndPath) = storage.open(path, openMode or OpenFlag.CREATE or OpenFlag.WRITE, conflictPolicy, sessionId)
                    val (info, actualPath) = infoAndPath
                    conn.writeResponse(writeOk(frame) { u64(handleId); info.writeTo(this); string(actualPath) })
                }
            }

            Op.UNLINK -> {
                val path = ByteReader(frame.payload).string()
                storage.unlink(path)
                conn.writeResponse(writeOk(frame))
            }

            Op.MKDIR -> {
                val r = ByteReader(frame.payload)
                val path = r.string()
                val policy = r.u32().toInt()
                val (info, actualPath) = storage.mkdir(path, policy)
                conn.writeResponse(writeOk(frame) { info.writeTo(this); string(actualPath) })
            }

            Op.RMDIR -> {
                val path = ByteReader(frame.payload).string()
                storage.rmdir(path)
                conn.writeResponse(writeOk(frame))
            }

            Op.RENAME -> {
                val r = ByteReader(frame.payload)
                val oldPath = r.string()
                val newPath = r.string()
                val flags = r.u32().toInt()
                val (info, actualPath) = storage.rename(oldPath, newPath, flags)
                conn.writeResponse(writeOk(frame) { info.writeTo(this); string(actualPath) })
            }

            Op.SETATTR -> {
                val r = ByteReader(frame.payload)
                val path = r.string()
                val mask = r.u32().toInt()
                val size = r.u64()
                val mtimeMs = r.i64()
                val mode = r.i32()
                val handleId = r.u64()
                val info = storage.setattr(path, mask, size, mtimeMs, mode, handleId)
                conn.writeResponse(writeOk(frame) { info.writeTo(this) })
            }

            Op.HASH -> {
                val path = ByteReader(frame.payload).string()
                val (size, sha) = storage.sha256(path)
                conn.writeResponse(writeOk(frame) { u64(size); bytes(sha) })
            }

            Op.ACCESS -> {
                val r = ByteReader(frame.payload)
                val path = r.string()
                val mode = r.u32().toInt()
                storage.access(path, mode)
                conn.writeResponse(writeOk(frame))
            }

            Op.XFER_START -> {
                val r = ByteReader(frame.payload)
                val destPath = r.string()
                val totalSize = r.u64()
                val expectedBytes = r.bytes(64)
                val expectedHex = when (expectedBytes.size) {
                    0 -> ""
                    32 -> CryptoBox.bytesToHex(expectedBytes)
                    else -> throw SatException(Status.INVAL, "expectedSha256 must be 0 or 32 bytes")
                }
                val policy = r.u32().toInt()
                val res = storage.xferStart(destPath, totalSize, expectedHex, policy)
                conn.writeResponse(writeOk(frame) {
                    u64(res.first)
                    string(res.second)
                    string(res.third)
                    bool(res.fourth)
                })
            }

            Op.XFER_WRITE -> {
                val r = ByteReader(frame.payload)
                val token = r.string()
                val offset = r.u64()
                val length = r.u32().toInt()
                if (length < 0 || length > SERVER_MAX_CHUNK || r.remaining != length) {
                    throw SatException(Status.INVAL, "XFER_WRITE length mismatch")
                }
                val data = r.raw(length)
                val newOffset = storage.xferWrite(token, offset, data)
                conn.writeResponse(writeOk(frame) { u64(newOffset) })
            }

            Op.XFER_COMMIT -> {
                val token = ByteReader(frame.payload).string()
                val (info, finalPath) = storage.xferCommit(token)
                conn.writeResponse(writeOk(frame) { info.writeTo(this); string(finalPath) })
            }

            Op.XFER_ABORT -> {
                val token = ByteReader(frame.payload).string()
                storage.xferAbort(token)
                conn.writeResponse(writeOk(frame))
            }

            Op.XFER_QUERY -> {
                val r = ByteReader(frame.payload)
                val destPath = r.string()
                val totalSize = r.u64()
                val expectedBytes = r.bytes(64)
                val expectedHex = if (expectedBytes.size == 32) CryptoBox.bytesToHex(expectedBytes) else ""
                val res = storage.xferQuery(destPath, totalSize, expectedHex)
                conn.writeResponse(writeOk(frame) {
                    u64(res.first); string(res.second); bool(res.third)
                })
            }

            else -> {
                throw SatException(Status.INVAL, "Unknown opcode 0x${frame.opcode.toString(16)}")
            }
        }
    }

    // -------------------------------------------------------------------------
    // Pairing and Authentication handlers
    // -------------------------------------------------------------------------

    private fun handlePairStart(conn: ClientConnection, frame: Frame) {
        val cfg = configProvider()
        if (!cfg.allowPairing) {
            conn.writeResponse(Frame.errorResponse(frame, Status.PAIRING_DISABLED, "Pairing is disabled on the phone. Enable 'Allow pairing requests' in SAT on Android."))
            return
        }
        val r = ByteReader(frame.payload)
        val macInstallId = r.string()
        val macName = r.string()
        val macIdPub = r.bytes(64)
        val macEphPub = r.bytes(64)
        val macNonce = r.bytes(64)
        if (macInstallId.isBlank() || macInstallId.length > 128 || macName.length > 128 ||
            macIdPub.size != 32 || macEphPub.size != 32 || macNonce.size != 32) {
            conn.writeResponse(Frame.errorResponse(frame, Status.INVAL, "Invalid pairing request fields"))
            return
        }

        val (phoneEphPriv, phoneEphPub) = CryptoBox.generateX25519()
        val phoneNonce = CryptoBox.randomBytes(32)
        val z = try {
            CryptoBox.x25519SharedSecret(phoneEphPriv, macEphPub)
        } catch (e: Exception) {
            conn.writeResponse(Frame.errorResponse(frame, Status.INVAL, "Invalid X25519 public key"))
            return
        }
        val phoneIdPub = identity.publicKey32
        val sas = CryptoBox.computeSas(z, macNonce, phoneNonce, macEphPub, phoneEphPub, macIdPub, phoneIdPub)

        conn.pairingInProgress = true
        conn.lastActivityMs = System.currentTimeMillis()
        conn.pendingPair = ClientConnection.PendingPair(
            macInstallId = macInstallId, macName = macName, macIdPub = macIdPub,
            macNonce = macNonce, phoneNonce = phoneNonce, z = z, sas = sas
        )
        Log.i(TAG, "Pairing started from '$macName' (SAS $sas); waiting for user approvals")

        conn.writeResponse(writeOk(frame) {
            string(phoneInstallIdProvider())
            bytes(phoneIdPub)
            bytes(phoneEphPub)
            bytes(phoneNonce)
            string(sas)
        })
    }

    private suspend fun handlePairDecision(conn: ClientConnection, frame: Frame) {
        val pending = conn.pendingPair
        if (pending == null) {
            conn.writeResponse(Frame.errorResponse(frame, Status.INVAL, "No pending pairing on this connection"))
            return
        }
        val r = ByteReader(frame.payload)
        val macAccepted = r.bool()
        val proof = r.bytes(64)

        val expectedProof = CryptoBox.pairProof(pending.z, pending.macIdPub, identity.publicKey32, pending.phoneNonce)
        if (!macAccepted || !CryptoBox.constantTimeEquals(expectedProof, proof)) {
            conn.pendingPair = null
            conn.writeResponse(Frame.errorResponse(frame, Status.ACCES, "Verification code mismatch or pairing cancelled on Mac"))
            return
        }

        if (!configProvider().allowPairing) {
            conn.pendingPair = null
            conn.writeResponse(Frame.errorResponse(frame, Status.PAIRING_DISABLED, "Pairing was disabled on the phone"))
            return
        }

        // Explicit user consent on the Android device — never automatic trust of network devices.
        val approved = pairingCoordinator.requestUserApproval(
            macName = pending.macName,
            macInstallId = pending.macInstallId,
            sas = pending.sas,
            timeoutMs = 120_000L
        )
        if (!approved) {
            conn.pendingPair = null
            conn.writeResponse(Frame.errorResponse(frame, Status.ACCES, "Pairing declined on Android device (or timed out waiting for approval)"))
            onStatusChanged()
            return
        }

        paired.add(pending.macInstallId, pending.macName, pending.macIdPub)
        val phoneNonceCopy = pending.phoneNonce
        val macNonceCopy = pending.macNonce
        val macIdPubCopy = pending.macIdPub
        conn.pendingPair = null

        val sig = identity.sign(CryptoBox.pairCompleteTranscript(macNonceCopy, phoneNonceCopy, macIdPubCopy, identity.publicKey32))
        conn.writeResponse(writeOk(frame) {
            bytes(sig)
            string(tls.certSha256Hex)
            string(phoneInstallIdProvider())
        })
        Log.i(TAG, "Mac '${pending.macName}' successfully paired and saved")
        onStatusChanged()
    }

    private fun handleAuthBegin(conn: ClientConnection, frame: Frame) {
        val r = ByteReader(frame.payload)
        val macInstallId = r.string()
        val macIdPub = r.bytes(64)
        val clientNonce = r.bytes(64)
        if (macIdPub.size != 32 || clientNonce.size != 32) {
            conn.writeResponse(Frame.errorResponse(frame, Status.AUTH, "Invalid auth fields"))
            conn.close()
            return
        }
        val mac = paired.findByPublicKey(macIdPub)
        if (mac == null || mac.installId != macInstallId) {
            conn.writeResponse(Frame.errorResponse(frame, Status.AUTH, "This Mac is not paired with this phone (or was revoked)"))
            conn.close()
            return
        }

        val serverNonce = CryptoBox.randomBytes(32)
        val phoneIdPub = identity.publicKey32
        val sig = identity.sign(CryptoBox.authTranscript(clientNonce, serverNonce, macIdPub, phoneIdPub))

        conn.pendingClientNonce = clientNonce
        conn.pendingServerNonce = serverNonce
        conn.pendingMacIdPub = macIdPub
        conn.pendingMacInstallId = macInstallId
        conn.pendingAuthPubVerified = true

        conn.writeResponse(writeOk(frame) {
            bytes(serverNonce)
            bytes(phoneIdPub)
            bytes(sig)
        })
    }

    private fun handleAuthFinish(conn: ClientConnection, frame: Frame) {
        val clientNonce = conn.pendingClientNonce
        val serverNonce = conn.pendingServerNonce
        val macIdPub = conn.pendingMacIdPub
        val macInstallId = conn.pendingMacInstallId
        if (clientNonce == null || serverNonce == null || macIdPub == null || macInstallId == null || !conn.pendingAuthPubVerified) {
            conn.writeResponse(Frame.errorResponse(frame, Status.AUTH, "AUTH_BEGIN must be completed first"))
            conn.close()
            return
        }
        val macSig = ByteReader(frame.payload).bytes(64)
        val ok = CryptoBox.ed25519Verify(
            macIdPub,
            CryptoBox.authTranscript(clientNonce, serverNonce, macIdPub, identity.publicKey32),
            macSig
        )
        if (!ok || paired.findByInstallId(macInstallId)?.let { CryptoBox.constantTimeEquals(it.publicKey32, macIdPub) } != true) {
            conn.pendingClientNonce = null
            conn.writeResponse(Frame.errorResponse(frame, Status.AUTH, "Mac signature verification failed"))
            conn.close()
            return
        }

        conn.authenticatedMacInstallId = macInstallId
        conn.authenticatedMacPub32 = macIdPub
        conn.pendingClientNonce = null
        conn.pendingServerNonce = null
        conn.pendingMacIdPub = null
        paired.touch(macInstallId)

        conn.writeResponse(writeOk(frame))
        onStatusChanged()
    }
}
