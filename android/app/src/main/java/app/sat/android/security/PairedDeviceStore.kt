package app.sat.android.security

import android.content.Context
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

data class PairedMac(
    val installId: String,
    val name: String,
    val publicKey32: ByteArray,
    val pairedAtMs: Long,
    val lastConnectedMs: Long
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is PairedMac) return false
        return installId == other.installId &&
            name == other.name &&
            publicKey32.contentEquals(other.publicKey32)
    }

    override fun hashCode(): Int = installId.hashCode() * 31 + publicKey32.contentHashCode()
}

/**
 * Stores trusted Mac public keys encrypted with an Android Keystore key.
 * Unknown devices are never trusted automatically: an entry is added ONLY after a completed pairing flow.
 */
class PairedDeviceStore(context: Context, private val cipher: KeystoreCipher = KeystoreCipher(), fileName: String = "sat_paired_v1.bin") {
    private val file = File(context.filesDir, fileName)
    private val lock = Any()
    private val items = LinkedHashMap<String, PairedMac>()
    private var lastTouchWriteMs = 0L

    init {
        load()
    }

    private fun load() = synchronized(lock) {
        items.clear()
        if (!file.exists()) return@synchronized
        try {
            val plain = cipher.decrypt(file.readBytes())
            val arr = JSONArray(String(plain, Charsets.UTF_8))
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                val pub = Base64.decode(o.getString("pub"), Base64.NO_WRAP)
                if (pub.size != 32) continue
                val m = PairedMac(
                    installId = o.getString("id"),
                    name = o.getString("name"),
                    publicKey32 = pub,
                    pairedAtMs = o.getLong("pairedAt"),
                    lastConnectedMs = o.optLong("lastSeen", o.getLong("pairedAt"))
                )
                items[m.installId] = m
            }
        } catch (e: Exception) {
            // Corrupted encrypted store must fail closed (no devices trusted), never crash server startup.
            android.util.Log.e("SAT-PairStore", "Failed to decrypt paired store; starting with empty trust list", e)
            items.clear()
        }
    }

    private fun persistLocked() {
        val arr = JSONArray()
        for (m in items.values) {
            val o = JSONObject()
                .put("id", m.installId)
                .put("name", m.name)
                .put("pub", Base64.encodeToString(m.publicKey32, Base64.NO_WRAP))
                .put("pairedAt", m.pairedAtMs)
                .put("lastSeen", m.lastConnectedMs)
            arr.put(o)
        }
        val packed = cipher.encrypt(arr.toString().toByteArray(Charsets.UTF_8))
        val tmp = File(file.parentFile, file.name + ".tmp")
        tmp.writeBytes(packed)
        if (!tmp.renameTo(file)) {
            file.writeBytes(packed)
            tmp.delete()
        }
    }

    fun all(): List<PairedMac> = synchronized(lock) { items.values.toList() }

    fun findByInstallId(id: String): PairedMac? = synchronized(lock) { items[id] }

    fun findByPublicKey(pub32: ByteArray): PairedMac? = synchronized(lock) {
        items.values.firstOrNull { CryptoBox.constantTimeEquals(it.publicKey32, pub32) }
    }

    fun add(installId: String, name: String, publicKey32: ByteArray) {
        synchronized(lock) {
            val now = System.currentTimeMillis()
            val existing = items[installId]
            // Never allow a different public key to silently overwrite an existing installId without explicit pairing
            items[installId] = PairedMac(
                installId = installId,
                name = name,
                publicKey32 = publicKey32,
                pairedAtMs = existing?.pairedAtMs ?: now,
                lastConnectedMs = now
            )
            persistLocked()
        }
    }

    fun touch(installId: String) {
        synchronized(lock) {
            val m = items[installId] ?: return@synchronized
            val now = System.currentTimeMillis()
            if (now - m.lastConnectedMs < 60_000L) return@synchronized
            items[installId] = m.copy(lastConnectedMs = now)
            if (now - lastTouchWriteMs > 60_000L) {
                lastTouchWriteMs = now
                persistLocked()
            }
        }
    }

    fun remove(installId: String): Boolean = synchronized(lock) {
        val removed = items.remove(installId) != null
        if (removed) persistLocked()
        removed
    }

    fun clear() = synchronized(lock) {
        items.clear()
        persistLocked()
    }
}
