package app.sat.android.util

import android.os.Build

object DeviceNames {
    private val KNOWN_MODELS = mapOf(
        "SM-A256E" to "Samsung Galaxy A25",
        "SM-A256B" to "Samsung Galaxy A25",
        "SM-A256U" to "Samsung Galaxy A25",
        "SM-A2560" to "Samsung Galaxy A25",
        "SM-S918B" to "Samsung Galaxy S23 Ultra",
        "SM-S928B" to "Samsung Galaxy S24 Ultra",
        "SM-S938B" to "Samsung Galaxy S25 Ultra",
        "SM-S721B" to "Samsung Galaxy S24 FE",
        "SM-A546E" to "Samsung Galaxy A54",
        "SM-A556E" to "Samsung Galaxy A55"
    )

    fun displayName(overrideName: String? = null): String {
        if (!overrideName.isNullOrBlank()) return overrideName.trim().take(48)
        KNOWN_MODELS[Build.MODEL]?.let { return it }
        val m = Build.MODEL.orEmpty()
        if (m.startsWith("SM-")) {
            // Unknown Samsung model: e.g. "SM-A057F" -> "Samsung SM-A057F" is clearer than raw model alone
            val manufacturer = Build.MANUFACTURER.orEmpty().replaceFirstChar { it.uppercase() }
            return if (manufacturer.equals("samsung", ignoreCase = true)) "Samsung $m" else "$manufacturer $m".trim()
        }
        val manufacturer = Build.MANUFACTURER.orEmpty()
        return if (m.startsWith(manufacturer, ignoreCase = true) || manufacturer.isBlank()) m else "$manufacturer $m"
    }

    fun shortModelTag(): String {
        val raw = Build.MODEL.ifBlank { "android" }.uppercase().filter { it.isLetterOrDigit() }
        return raw.take(12).ifBlank { "android" }
    }
}
