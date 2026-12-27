package app.sat.android.service

import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import app.sat.android.MainActivity
import app.sat.android.R
import app.sat.android.SatApplication
import app.sat.android.discovery.NsdAdvertiser
import app.sat.android.server.PairingCoordinator
import app.sat.android.server.SatServer

/**
 * Foreground service of type `specialUse` (declared in manifest with subtype property).
 * Using `specialUse` avoids Android 15+'s 6-hour-per-day `dataSync` timeout for long-running local servers.
 */
class SatForegroundService : Service() {

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var statusPollerThread: Thread? = null
    @Volatile private var destroyed = false
    @Volatile private var isForegroundActive = false
    @Volatile private var notificationPosted = false
    @Volatile private var lastTransferBytesMs: Long = 0L
    @Volatile private var lastActiveTransfers: List<app.sat.android.storage.SafStorage.ActiveTransfer> = emptyList()
    @Volatile private var lastTransferRateBps: Double = 0.0
    @Volatile private var lastStatusNotifMs: Long = 0L
    @Volatile private var lastStatusText: String = ""

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val app = SatApplication.instance
        app.pairingCoordinator.ensureChannels()
        // Clear any orphaned pairing notification left behind by a killed previous process if nothing is pending.
        if (app.pairingCoordinator.pending.value == null) {
            runCatching {
                getSystemService(android.app.NotificationManager::class.java).cancel(4202)
            }
        }
        // Always satisfy Android's startForegroundService() contract at startup, then apply mode on first tick.
        try {
            startForegroundCompat(buildStatusNotification("SAT starting…"))
            isForegroundActive = true
            notificationPosted = true
        } catch (e: Exception) {
            Log.w(TAG, "Initial startForeground failed: ${e.message}")
        }

        acquireLocks()

        val server = SatServer(
            appContext = this,
            storageProvider = { app.activeStorage() },
            identity = app.identity,
            tls = app.tlsCertManager,
            paired = app.pairedStore,
            pairingCoordinator = app.pairingCoordinator,
            configProvider = { app.serverConfig() },
            phoneInstallIdProvider = { app.phoneInstallId },
            onStatusChanged = { updateUiAndNotification(app) }
        )
        app.server = server
        server.start()

        val advertiser = NsdAdvertiser(this)
        app.nsdAdvertiser = advertiser
        advertiser.start(server.localPort, app.deviceDisplayName(), app.phoneInstallId, app.tlsCertManager.certSha256Hex)

        app.updateServerState {
            it.copy(
                running = true,
                port = server.localPort,
                mDnsRegistered = advertiser.isRegistered,
                wifiIp = app.readWifiInfo().first
            )
        }
        updateUiAndNotification(app)
        startStatusPoller(app)
    }

    private fun acquireLocks() {
        try {
            val pm = getSystemService(PowerManager::class.java)
            val wl = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "SAT:ServerWake")
            wl.setReferenceCounted(false)
            wl.acquire()
            wakeLock = wl
        } catch (e: Exception) {
            Log.w(TAG, "Could not acquire WakeLock", e)
        }
        try {
            val wm = applicationContext.getSystemService(WifiManager::class.java)
            val mode = if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else {
                @Suppress("DEPRECATION") WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            val wl = wm.createWifiLock(mode, "SAT:WifiLock")
            wl.setReferenceCounted(false)
            wl.acquire()
            wifiLock = wl
        } catch (e: Exception) {
            Log.w(TAG, "Could not acquire WifiLock", e)
        }
    }

    private fun releaseLocks() {
        runCatching { if (wakeLock?.isHeld == true) wakeLock?.release() }
        wakeLock = null
        runCatching { if (wifiLock?.isHeld == true) wifiLock?.release() }
        wifiLock = null
    }

    private fun startStatusPoller(app: SatApplication) {
        statusPollerThread = Thread {
            while (!destroyed) {
                try {
                    Thread.sleep(1_000L)
                    updateUiAndNotification(app)
                } catch (_: InterruptedException) {
                    break
                } catch (_: Throwable) { }
            }
        }.apply { isDaemon = true; name = "SAT-StatusPoller"; start() }
    }

    private fun currentMode(app: SatApplication): String {
        return app.prefs.getString(KEY_NOTIFICATION_MODE, NOTIF_MODE_AUTO) ?: NOTIF_MODE_AUTO
    }

    private fun updateUiAndNotification(app: SatApplication) {
        val server = app.server
        val running = server?.isRunning == true
        val (ip, speed, freqSsid) = app.readWifiInfo()
        val names = if (running) app.activeConnectedMacNames() else emptyList()
        val (activeTransfers, rateBps, _) = app.activeStorage().getTransferSnapshot()
        val now = System.currentTimeMillis()

        app.updateServerState {
            it.copy(
                running = running,
                port = if (running) app.serverBoundPort() else 0,
                mDnsRegistered = app.nsdAdvertiser?.isRegistered == true,
                connectedMacs = names,
                wifiIp = ip,
                wifiLinkSpeedMbps = speed,
                wifiFrequencyMhz = freqSsid.first,
                ssid = freqSsid.second
            )
        }

        // Consider a transfer "active" while bytes are moving (last 2s) plus a short holdover (3.5s total)
        // so multi-file copies do not flicker the notification between files.
        val dataFlowing = activeTransfers.any { now - it.lastUpdateMs < 2_000L }
        if (dataFlowing) {
            lastTransferBytesMs = now
            lastActiveTransfers = activeTransfers
            lastTransferRateBps = rateBps
        }
        val inHoldover = lastTransferBytesMs > 0L && now - lastTransferBytesMs < 3_000L
        val transferActive = running && (dataFlowing || inHoldover) && (activeTransfers.isNotEmpty() || lastActiveTransfers.isNotEmpty())
        val displayTransfers = if (activeTransfers.isNotEmpty()) activeTransfers else lastActiveTransfers
        val displayRate = if (dataFlowing) rateBps else maxOf(rateBps, lastTransferRateBps * 0.5)

        val mode = currentMode(app)
        val nm = getSystemService(android.app.NotificationManager::class.java)

        try {
            when (mode) {
                NOTIF_MODE_NEVER -> {
                    hideServerNotification(nm)
                }

                NOTIF_MODE_AUTO -> {
                    if (transferActive) {
                        val n = buildTransferNotification(displayTransfers, displayRate, names)
                        showForegroundOrFallback(n)
                    } else {
                        hideServerNotification(nm)
                    }
                }

                else -> { // NOTIF_MODE_ALWAYS
                    if (transferActive) {
                        val n = buildTransferNotification(displayTransfers, displayRate, names)
                        showForegroundOrFallback(n)
                    } else {
                        val summary = when {
                            !running -> "Server stopped"
                            names.isNotEmpty() -> "Connected: ${names.joinToString(", ")}"
                            ip.isNotEmpty() -> "Available on Wi-Fi ($ip) · Waiting for Mac"
                            else -> "Running · Connect to Wi-Fi"
                        }
                        val n = buildStatusNotification(summary)
                        if (!isForegroundActive) {
                            startForegroundCompat(n)
                            isForegroundActive = true
                            notificationPosted = true
                            lastStatusText = summary
                            lastStatusNotifMs = now
                        } else if (summary != lastStatusText || now - lastStatusNotifMs > 3_000L) {
                            nm.notify(NOTIF_ID_SERVER, n)
                            notificationPosted = true
                            lastStatusText = summary
                            lastStatusNotifMs = now
                        }
                    }
                }
            }
        } catch (e: SecurityException) {
            Log.w(TAG, "Notification permission denied: ${e.message}")
        } catch (e: Exception) {
            Log.w(TAG, "Notification update error: ${e.message}")
        }
    }

    private fun hideServerNotification(nm: android.app.NotificationManager) {
        if (isForegroundActive) {
            runCatching { stopForeground(Service.STOP_FOREGROUND_REMOVE) }
            isForegroundActive = false
        }
        if (notificationPosted) {
            runCatching { nm.cancel(NOTIF_ID_SERVER) }
            notificationPosted = false
            lastStatusText = ""
        }
    }

    private fun showForegroundOrFallback(n: Notification) {
        val nm = getSystemService(android.app.NotificationManager::class.java)
        try {
            startForegroundCompat(n)
            isForegroundActive = true
            notificationPosted = true
        } catch (e: Exception) {
            // If OS blocks re-entering foreground state while backgrounded, still post progress notification to shade.
            Log.w(TAG, "startForeground update blocked (${e.message}); posting progress via NotificationManager")
            try {
                nm.notify(NOTIF_ID_SERVER, n)
                notificationPosted = true
            } catch (_: Exception) { }
        }
    }

    private var cachedLargeIcon: Bitmap? = null

    private fun satLargeIcon(): Bitmap {
        cachedLargeIcon?.let { return it }
        val size = 128
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xFF1D4ED8.toInt() }
        canvas.drawRoundRect(0f, 0f, size.toFloat(), size.toFloat(), 26f, 26f, paint)
        val fg = ContextCompat.getDrawable(this, R.drawable.ic_launcher_foreground)
        if (fg != null) {
            fg.bounds = Rect(0, 0, size, size)
            fg.draw(canvas)
        }
        cachedLargeIcon = bmp
        return bmp
    }

    private fun buildStatusNotification(text: String): Notification {
        val pi = contentIntent()
        val stopPi = stopPendingIntent()
        return NotificationCompat.Builder(this, PairingCoordinator.CHANNEL_SERVER)
            .setSmallIcon(R.drawable.ic_stat_sat)
            .setLargeIcon(satLargeIcon())
            .setColor(0xFF2563EB.toInt())
            .setContentTitle("SAT — Simple As That")
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(pi)
            .addAction(0, "Stop", stopPi)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .build()
    }

    private fun buildTransferNotification(
        active: List<app.sat.android.storage.SafStorage.ActiveTransfer>,
        rateBps: Double,
        names: List<String>
    ): Notification {
        val primary = active.maxByOrNull { it.lastUpdateMs } ?: active.first()
        val name = primary.path.substringAfterLast('/')
        val mbDone = primary.transferredBytes.coerceAtLeast(0L) / (1024.0 * 1024.0)
        val speedText = when {
            rateBps >= 1024.0 * 1024.0 -> String.format(java.util.Locale.US, "%.1f MB/s", rateBps / (1024.0 * 1024.0))
            rateBps >= 1024.0 -> String.format(java.util.Locale.US, "%.0f KB/s", rateBps / 1024.0)
            else -> "active"
        }
        val isPhoneReceiving = primary.direction == "upload"
        val dirShort = if (isPhoneReceiving) "Upload to phone" else "Download from phone"

        // Determinate progress bar where total size is exact (phone reads with known size and XFER uploads).
        val determinate = primary.totalBytes > 0L &&
            (primary.direction == "download" || primary.id.startsWith("x")) &&
            primary.transferredBytes <= primary.totalBytes
        val pct = if (determinate) ((primary.transferredBytes * 100L) / primary.totalBytes).coerceIn(0L, 100L).toInt() else 0

        // Keep title compact and subText unset: One UI places subText on the title row and truncates the title,
        // which hid speed. With title = "34% · 16.0 MB/s" and contentText = file/MB, both fit on collapsed rows.
        val titleText = if (determinate) "$pct% · $speedText" else speedText
        val shortContent = if (determinate) {
            String.format(java.util.Locale.US, "%.1f MB of %.0f MB · %s", mbDone, primary.totalBytes / (1024.0 * 1024.0), name)
        } else {
            String.format(java.util.Locale.US, "%s · %.1f MB", dirShort, mbDone)
        }
        val expandedText = StringBuilder()
            .append(shortContent)
            .append("\n").append(dirShort)
            .append(if (active.size > 1) " · ${active.size} transfers active" else "")
            .append(if (names.isNotEmpty()) " · Mac: ${names.joinToString(", ")}" else "")
            .toString()

        val builder = NotificationCompat.Builder(this, PairingCoordinator.CHANNEL_SERVER)
            .setSmallIcon(R.drawable.ic_stat_sat)
            .setLargeIcon(satLargeIcon())
            .setColor(0xFF2563EB.toInt())
            .setContentTitle(titleText)
            .setContentText(shortContent)
            .setStyle(NotificationCompat.BigTextStyle().bigText(expandedText))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setContentIntent(contentIntent())
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
        if (determinate) {
            builder.setProgress(100, pct, false)
        } else {
            builder.setProgress(100, 0, true)
        }
        return builder.build()
    }

    private fun contentIntent(): PendingIntent {
        return PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun stopPendingIntent(): PendingIntent {
        val stopIntent = Intent(this, SatForegroundService::class.java).apply { action = ACTION_STOP }
        return PendingIntent.getService(
            this, 2, stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIF_ID_SERVER, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIF_ID_SERVER, notification)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (intent?.action == ACTION_NOTIFICATION_MODE_CHANGED) {
            try { updateUiAndNotification(SatApplication.instance) } catch (_: Exception) { }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        destroyed = true
        statusPollerThread?.interrupt()
        statusPollerThread = null

        runCatching { getSystemService(android.app.NotificationManager::class.java).cancel(NOTIF_ID_SERVER) }
        val app = SatApplication.instance
        app.nsdAdvertiser?.stop()
        app.nsdAdvertiser = null
        app.server?.stop()
        app.server = null

        releaseLocks()
        app.updateServerState {
            it.copy(running = false, port = 0, mDnsRegistered = false, connectedMacs = emptyList())
        }
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        super.onDestroy()
    }

    companion object {
        private const val TAG = "SAT-Service"
        const val ACTION_START = "app.sat.android.action.START_SERVER"
        const val ACTION_STOP = "app.sat.android.action.STOP_SERVER"
        const val ACTION_NOTIFICATION_MODE_CHANGED = "app.sat.android.action.NOTIFICATION_MODE_CHANGED"
        const val KEY_NOTIFICATION_MODE = "notification_mode"
        const val NOTIF_MODE_ALWAYS = "always"
        const val NOTIF_MODE_AUTO = "auto"
        const val NOTIF_MODE_NEVER = "never"
        const val NOTIF_ID_SERVER = 4201
    }
}
