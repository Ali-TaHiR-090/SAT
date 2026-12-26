package app.sat.android.security

import android.content.Context
import java.io.File

class IdentityManager(context: Context, private val cipher: KeystoreCipher = KeystoreCipher()) {
    private val file = File(context.filesDir, "sat_identity_v1.bin")
    val seed32: ByteArray
    val publicKey32: ByteArray

    init {
        val loaded = if (file.exists()) {
            try {
                val plain = cipher.decrypt(file.readBytes())
                if (plain.size == 64) plain else null
            } catch (_: Exception) {
                null
            }
        } else null

        if (loaded != null) {
            seed32 = loaded.copyOfRange(0, 32)
            publicKey32 = loaded.copyOfRange(32, 64)
        } else {
            val (seed, pub) = CryptoBox.generateEd25519()
            seed32 = seed
            publicKey32 = pub
            val packed = cipher.encrypt(CryptoBox.concat(seed, pub))
            val tmp = File(file.parentFile, file.name + ".tmp")
            tmp.writeBytes(packed)
            if (!tmp.renameTo(file)) {
                file.writeBytes(packed)
                tmp.delete()
            }
        }
    }

    fun sign(data: ByteArray): ByteArray = CryptoBox.ed25519Sign(seed32, data)
}
