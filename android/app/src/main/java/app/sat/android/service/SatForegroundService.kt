package app.sat.android.service

import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import app.sat.android.MainActivity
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

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val app = SatApplication.instance
        app.pairingCoordinator.ensureChannels()
        startForegroundCompat(buildNotification("Starting SAT wireless drive…"))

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
                    Thread.sleep(1_500L)
                    updateUiAndNotification(app)
                } catch (_: InterruptedException) {
                    break
                } catch (_: Throwable) { }
            }
        }.apply { isDaemon = true; name = "SAT-StatusPoller"; start() }
    }

    private fun updateUiAndNotification(app: SatApplication) {
        val server = app.server
        val running = server?.isRunning == true
        val (ip, speed, freqSsid) = app.readWifiInfo()
        val names = if (running) app.activeConnectedMacNames() else emptyList()
        val (activeTransfers, rateBps, openCount) = app.activeStorage().getTransferSnapshot()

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

        val summary = when {
            !running -> "Server stopped"
            names.isNotEmpty() -> "Connected: ${names.joinToString(", ")}"
            ip.isNotEmpty() -> "Available on Wi-Fi ($ip) · Waiting for Mac"
            else -> "Running · Connect to Wi-Fi"
        }
        val transferSuffix = if (activeTransfers.isNotEmpty()) {
            val mbps = rateBps / (1024.0 * 1024.0)
            String.format(java.util.Locale.US, " · %d active (%.1f MB/s)", activeTransfers.size, mbps)
        } else ""
        try {
            val nm = getSystemService(android.app.NotificationManager::class.java)
            nm.notify(NOTIF_ID_SERVER, buildNotification(summary + transferSuffix))
        } catch (_: SecurityException) { }
    }

    private fun buildNotification(text: String): Notification {
        val pi = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val stopIntent = Intent(this, SatForegroundService::class.java).apply { action = ACTION_STOP }
        val stopPi = PendingIntent.getService(
            this, 2, stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        return NotificationCompat.Builder(this, PairingCoordinator.CHANNEL_SERVER)
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle("SAT — Simple As That")
            .setContentText(text)
            .setOngoing(true)
            .setContentIntent(pi)
            .addAction(0, "Stop", stopPi)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .build()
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
        return START_STICKY
    }

    override fun onDestroy() {
        destroyed = true
        statusPollerThread?.interrupt()
        statusPollerThread = null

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
        const val NOTIF_ID_SERVER = 4201
    }
}
