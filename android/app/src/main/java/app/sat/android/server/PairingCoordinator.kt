package app.sat.android.server

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationCompat
import app.sat.android.R
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

data class PendingPairRequest(
    val requestId: String,
    val macName: String,
    val macInstallId: String,
    val sas: String,
    val createdAtMs: Long
)

/**
 * Bridges server pairing requests to explicit Android user approval.
 * Pairing NEVER completes without both: (1) matching X25519/HMAC proof on Mac and (2) explicit user consent here.
 */
class PairingCoordinator(private val appContext: Context) {

    private val _pending = MutableStateFlow<PendingPairRequest?>(null)
    val pending: StateFlow<PendingPairRequest?> = _pending.asStateFlow()

    private val deferreds = ConcurrentHashMap<String, CompletableDeferred<Boolean>>()

    init {
        ensureChannels()
    }

    fun ensureChannels() {
        val nm = appContext.getSystemService(NotificationManager::class.java)
        val pairChannel = NotificationChannel(
            CHANNEL_PAIRING,
            "Device pairing requests",
            NotificationManager.IMPORTANCE_HIGH
        ).apply {
            description = "Shows a prompt when a Mac requests to pair with this phone"
        }
        val serverChannel = NotificationChannel(
            CHANNEL_SERVER,
            "SAT server status",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "Persistent notification while SAT is serving files over Wi-Fi"
        }
        nm.createNotificationChannel(pairChannel)
        nm.createNotificationChannel(serverChannel)
    }

    suspend fun requestUserApproval(macName: String, macInstallId: String, sas: String, timeoutMs: Long): Boolean {
        // If another pairing is actively awaiting user input, do not overwrite it silently.
        val existing = _pending.value
        if (existing != null && deferreds[existing.requestId]?.isCompleted == false) {
            return false
        }

        val requestId = UUID.randomUUID().toString()
        val deferred = CompletableDeferred<Boolean>()
        deferreds[requestId] = deferred
        val req = PendingPairRequest(requestId, macName, macInstallId, sas, System.currentTimeMillis())
        _pending.value = req
        postPairingNotification(req)

        return try {
            val result = kotlinx.coroutines.withTimeoutOrNull(timeoutMs) { deferred.await() } ?: false
            result
        } finally {
            // Always clear UI card and notification on approve, deny, timeout, or coroutine cancellation
            clearRequest(requestId, cancelPending = true)
            deferreds.remove(requestId)
        }
    }

    fun respond(requestId: String, approved: Boolean) {
        deferreds[requestId]?.complete(approved)
        clearRequest(requestId, cancelPending = true)
    }

    fun cancelAll() {
        for ((id, def) in deferreds) {
            def.complete(false)
        }
        deferreds.clear()
        _pending.value = null
        cancelPairingNotification()
    }

    private fun clearRequest(requestId: String, cancelPending: Boolean) {
        if (_pending.value?.requestId == requestId) {
            _pending.value = null
        }
        if (cancelPending) cancelPairingNotification()
    }

    private fun postPairingNotification(req: PendingPairRequest) {
        try {
            val launchIntent = appContext.packageManager.getLaunchIntentForPackage(appContext.packageName)
                ?: Intent()
            launchIntent.flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            val pi = PendingIntent.getActivity(
                appContext, 1, launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            val builder = NotificationCompat.Builder(appContext, CHANNEL_PAIRING)
                .setSmallIcon(app.sat.android.R.drawable.ic_stat_sat)
                .setContentTitle("Pair \"${req.macName}\" with SAT?")
                .setContentText("Verification code: ${req.sas} — Tap to review and allow or deny")
                .setStyle(NotificationCompat.BigTextStyle().bigText("Verification code: ${req.sas}\nConfirm this code matches the code shown on ${req.macName}, then open SAT to tap Allow or Deny."))
                .setContentIntent(pi)
                .setAutoCancel(true)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
            appContext.getSystemService(NotificationManager::class.java).notify(NOTIF_ID_PAIRING, builder.build())
        } catch (_: SecurityException) {
            // Notification permission not granted — in-app card still appears when SAT is open.
        }
    }

    private fun cancelPairingNotification() {
        try {
            appContext.getSystemService(NotificationManager::class.java).cancel(NOTIF_ID_PAIRING)
        } catch (_: Throwable) { }
    }

    companion object {
        const val CHANNEL_PAIRING = "sat_pairing_requests"
        const val CHANNEL_SERVER = "sat_server_status"
        const val NOTIF_ID_PAIRING = 4202
    }
}
