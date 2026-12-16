package dev.tailtune.standalone

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.SystemClock
import org.json.JSONObject

internal data class SamsungBattery(val percent: Int?, val status: Status?) {
    enum class Status(val wireValue: String, val legacyCharging: Boolean) {
        CHARGING("charging", true),
        FULL("full", true),
        NOT_CHARGING("not_charging", false),
    }

    fun addTo(device: JSONObject): JSONObject = device
        .put("batteryPercent", percent ?: JSONObject.NULL)
        .put("charging", status?.legacyCharging ?: JSONObject.NULL)
        .put("batteryStatus", status?.wireValue ?: JSONObject.NULL)

    companion object {
        fun fromAndroid(level: Int, scale: Int, status: Int, capacity: () -> Int?): SamsungBattery {
            val percent = if (scale > 0 && level in 0..scale) {
                (100L * level / scale).toInt()
            } else {
                capacity()?.takeIf { it in 0..100 }
            }
            val state = when (status) {
                BatteryManager.BATTERY_STATUS_CHARGING -> Status.CHARGING
                BatteryManager.BATTERY_STATUS_FULL -> Status.FULL
                BatteryManager.BATTERY_STATUS_DISCHARGING,
                BatteryManager.BATTERY_STATUS_NOT_CHARGING -> Status.NOT_CHARGING
                else -> null
            }
            return SamsungBattery(percent, state)
        }
    }
}

/** Read the Android sticky battery status on demand. Access only from the player looper. */
internal class SamsungBatteryReader(private val context: Context) {
    private val manager = context.getSystemService(BatteryManager::class.java)
    private var cached: SamsungBattery? = null
    private var sampledAt = 0L

    fun read(): SamsungBattery {
        val now = SystemClock.elapsedRealtime()
        cached?.let { if (now - sampledAt < 5_000L) return it }

        val sticky = runCatching {
            context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        }.getOrNull()
        return SamsungBattery.fromAndroid(
            level = sticky?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1,
            scale = sticky?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1,
            status = sticky?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1,
            capacity = { runCatching { manager?.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY) }.getOrNull() },
        ).also {
            cached = it
            sampledAt = now
        }
    }
}
