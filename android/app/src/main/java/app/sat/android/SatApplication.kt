package app.sat.android

import android.app.Application
import android.content.Context
import android.content.Intent
import android.net.wifi.WifiManager
import app.sat.android.discovery.NsdAdvertiser
import app.sat.android.security.IdentityManager
import app.sat.android.security.KeystoreCipher
import app.sat.android.security.PairedDeviceStore
import app.sat.android.security.TlsCertManager
import app.sat.android.server.PairingCoordinator
import app.sat.android.server.SatServer
import app.sat.android.server.ServerConfig
import app.sat.android.service.SatForegroundService
import app.sat.android.storage.SafStorage
import app.sat.android.util.DeviceNames
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.UUID

data class ServerUiState(
    val running: Boolean = false,
    val port: Int = 0,
    val mDnsRegistered: Boolean = false,
    val connectedMacs: List<String> = emptyList(),
    val wifiIp: String = "",
    val wifiLinkSpeedMbps: Int = 0,
    val wifiFrequencyMhz: Int = 0,
    val ssid: String? = null,
    val pairedMacsVersion: Int = 0
)

class SatApplication : Application() {

    lateinit var keystoreCipher: KeystoreCipher
        private set
    lateinit var identity: IdentityManager
        private set
    lateinit var tlsCertManager: TlsCertManager
        private set
    lateinit var pairedStore: PairedDeviceStore
        private set
    lateinit var safStorage: SafStorage
        private set
    lateinit var posixStorage: app.sat.android.storage.PosixStorageBackend
        private set
    lateinit var pairingCoordinator: PairingCoordinator
        private set

    val prefs by lazy { getSharedPreferences("sat_app_settings", Context.MODE_PRIVATE) }

    private val _serverUiState = MutableStateFlow(ServerUiState())
    val serverUiState: StateFlow<ServerUiState> = _serverUiState.asStateFlow()

    private val _allowPairing = MutableStateFlow(true)
    val allowPairing: StateFlow<Boolean> = _allowPairing.asStateFlow()

    private val _pairedVersion = MutableStateFlow(0)
    val pairedVersion: StateFlow<Int> = _pairedVersion.asStateFlow()

    @Volatile
    var server: SatServer? = null

    @Volatile
    var nsdAdvertiser: NsdAdvertiser? = null

    val phoneInstallId: String
        get() {
            var id = prefs.getString("phone_install_uuid", null)
            if (id.isNullOrBlank()) {
                id = UUID.randomUUID().toString()
                prefs.edit().putString("phone_install_uuid", id).apply()
            }
            return id
        }

    fun deviceDisplayName(): String {
        val overrideName = prefs.getString("device_name_override", "") ?: ""
        return DeviceNames.displayName(overrideName)
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        _allowPairing.value = prefs.getBoolean("allow_pairing", true)
        keystoreCipher = KeystoreCipher()
        identity = IdentityManager(this, keystoreCipher)
        tlsCertManager = TlsCertManager(this, keystoreCipher)
        pairedStore = PairedDeviceStore(this, keystoreCipher)
        safStorage = SafStorage(this)
        posixStorage = app.sat.android.storage.PosixStorageBackend(this)
        pairingCoordinator = PairingCoordinator(this)
        // Eagerly ensure Keystore keys exist only when server starts; keep onCreate lightweight.
    }

    fun activeStorage(): app.sat.android.storage.StorageBackend =
        if (posixStorage.hasStorageAccess()) posixStorage else safStorage

    fun storageModeSummary(): String = activeStorage().describeMode()

    fun serverConfig(): ServerConfig = ServerConfig(
        port = SatServer.DEFAULT_PORT,
        deviceDisplayName = deviceDisplayName(),
        allowPairing = _allowPairing.value
    )

    fun setAllowPairing(enabled: Boolean) {
        _allowPairing.value = enabled
        prefs.edit().putBoolean("allow_pairing", enabled).apply()
    }

    fun setDeviceNameOverride(name: String) {
        prefs.edit().putString("device_name_override", name).apply()
    }

    fun notifyPairedChanged() {
        _pairedVersion.value = _pairedVersion.value + 1
    }

    fun serverBoundPort(): Int = server?.localPort ?: 0

    fun activeConnectedMacNames(): List<String> = server?.connectedMacNames() ?: emptyList()

    fun updateServerState(transform: (ServerUiState) -> ServerUiState) {
        _serverUiState.value = transform(_serverUiState.value).copy(pairedMacsVersion = _pairedVersion.value)
    }

    fun readWifiInfo(): Triple<String, Int, Pair<Int, String?>> {
        var ip = ""
        try {
            val candidates = ArrayList<Pair<String, String>>() // interfaceName -> ipv4
            val interfaces = java.net.NetworkInterface.getNetworkInterfaces()
            while (interfaces.hasMoreElements()) {
                val ni = interfaces.nextElement()
                if (!ni.isUp || ni.isLoopback) continue
                val addrs = ni.inetAddresses
                while (addrs.hasMoreElements()) {
                    val a = addrs.nextElement()
                    if (a is java.net.Inet4Address && !a.isLoopbackAddress) {
                        candidates.add(Pair(ni.name, a.hostAddress ?: ""))
                    }
                }
            }
            val wifiMatch = candidates.firstOrNull { it.first.contains("wlan", ignoreCase = true) || it.first.contains("wifi", ignoreCase = true) }
                ?: candidates.firstOrNull { it.first.startsWith("ap") || it.first.startsWith("br") }
                ?: candidates.firstOrNull {
                    !it.first.startsWith("tun") && !it.first.startsWith("ppp") && (
                        it.second.startsWith("192.168.") || it.second.startsWith("10.") ||
                        (it.second.startsWith("172.") && (it.second.split(".").getOrNull(1)?.toIntOrNull() ?: 0) in 16..31)
                    )
                }
            ip = wifiMatch?.second ?: ""
        } catch (_: Exception) { }

        var speed = 0
        var freq = 0
        var ssid: String? = null
        try {
            val info: android.net.wifi.WifiInfo? = if (android.os.Build.VERSION.SDK_INT >= 29) {
                val cm = applicationContext.getSystemService(android.net.ConnectivityManager::class.java)
                val activeNet = cm.activeNetwork
                (cm.getNetworkCapabilities(activeNet)?.transportInfo as? android.net.wifi.WifiInfo)
            } else {
                @Suppress("DEPRECATION")
                val info = applicationContext.getSystemService(WifiManager::class.java)?.connectionInfo
                info
            }
            if (info != null) {
                speed = info.linkSpeed
                freq = info.frequency
                try {
                    val rawSsid = info.ssid
                    if (!rawSsid.isNullOrBlank() && rawSsid != "<unknown ssid>") {
                        ssid = rawSsid.removeSurrounding("\"")
                    }
                } catch (_: SecurityException) { }
            }
        } catch (_: Exception) { }
        return Triple(ip, speed, Pair(freq, ssid))
    }

    fun startServer() {
        val intent = Intent(this, SatForegroundService::class.java).apply {
            action = SatForegroundService.ACTION_START
        }
        startForegroundService(intent)
    }

    fun stopServer() {
        stopService(Intent(this, SatForegroundService::class.java))
    }

    companion object {
        lateinit var instance: SatApplication
            private set
    }
}
