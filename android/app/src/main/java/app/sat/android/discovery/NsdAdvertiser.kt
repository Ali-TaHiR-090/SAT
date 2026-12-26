package app.sat.android.discovery

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.util.Log
import app.sat.android.protocol.Protocol

class NsdAdvertiser(private val context: Context) {

    private val nsdManager: NsdManager by lazy { context.getSystemService(NsdManager::class.java) }
    private var multicastLock: WifiManager.MulticastLock? = null
    private var registrationListener: NsdManager.RegistrationListener? = null

    @Volatile
    var registeredServiceName: String? = null
        private set

    @Volatile
    var isRegistered: Boolean = false
        private set

    fun start(port: Int, deviceDisplayName: String, phoneInstallId: String, certSha256Hex: String) {
        stop()
        acquireMulticastLock()

        val safeIdSuffix = phoneInstallId.replace("-", "").take(6).lowercase()
        val modelTag = app.sat.android.util.DeviceNames.shortModelTag()
        val instanceName = "SAT-$modelTag-$safeIdSuffix"

        val serviceInfo = NsdServiceInfo().apply {
            serviceName = instanceName
            serviceType = Protocol.SERVICE_TYPE // "_sat._tcp."
            setPort(port)
            setAttribute("id", phoneInstallId)
            setAttribute("model", deviceDisplayName)
            setAttribute("model_id", android.os.Build.MODEL)
            setAttribute("proto", "1")
            setAttribute("fp", certSha256Hex)
        }

        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) {
                isRegistered = true
                registeredServiceName = info.serviceName
                Log.i(TAG, "mDNS registered as ${info.serviceName} on port $port")
            }

            override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) {
                isRegistered = false
                Log.e(TAG, "mDNS registration failed with error $errorCode")
            }

            override fun onServiceUnregistered(info: NsdServiceInfo) {
                isRegistered = false
                Log.i(TAG, "mDNS unregistered")
            }

            override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) {
                Log.w(TAG, "mDNS unregistration failed with error $errorCode")
            }
        }
        registrationListener = listener
        try {
            nsdManager.registerService(serviceInfo, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (e: Exception) {
            Log.e(TAG, "Exception registering NSD service", e)
        }
    }

    private fun acquireMulticastLock() {
        try {
            val wm = context.applicationContext.getSystemService(WifiManager::class.java)
            val lock = wm.createMulticastLock("SAT-mDNS").apply {
                setReferenceCounted(false)
            }
            lock.acquire()
            multicastLock = lock
        } catch (e: Exception) {
            Log.w(TAG, "Could not acquire MulticastLock", e)
        }
    }

    fun stop() {
        val listener = registrationListener
        registrationListener = null
        isRegistered = false
        registeredServiceName = null
        if (listener != null) {
            runCatching { nsdManager.unregisterService(listener) }
        }
        multicastLock?.let {
            runCatching { if (it.isHeld) it.release() }
        }
        multicastLock = null
    }

    companion object {
        private const val TAG = "SAT-NSD"
    }
}
