package app.sat.android.service

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import app.sat.android.SatApplication

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED) return
        val app = context.applicationContext as? SatApplication ?: return
        val autoStart = app.prefs.getBoolean("auto_start_on_boot", false)
        if (!autoStart) return
        if (!app.activeStorage().hasStorageAccess()) return
        try {
            context.startForegroundService(Intent(context, SatForegroundService::class.java))
            Log.i("SAT-Boot", "Auto-started SAT server after boot")
        } catch (e: Exception) {
            Log.w("SAT-Boot", "Could not auto-start server after boot: ${e.message}")
        }
    }
}
