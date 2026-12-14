package dev.tailtune.standalone

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.UserManager

internal object BootRecovery {
    enum class ForegroundMode { MEDIA, CONNECTED_DEVICE, UNAVAILABLE }

    fun foregroundMode(sdk: Int, target: Int, bootOrRestart: Boolean, hasBluetooth: Boolean): ForegroundMode =
        when {
            !bootOrRestart || sdk < 35 || target < 35 -> ForegroundMode.MEDIA
            hasBluetooth -> ForegroundMode.CONNECTED_DEVICE
            else -> ForegroundMode.UNAVAILABLE
        }

    fun dispatch(
        action: String?, unlocked: () -> Boolean, enabled: () -> Boolean,
        mode: () -> ForegroundMode, start: () -> Unit, unavailable: () -> Unit,
    ) {
        if (action != Intent.ACTION_BOOT_COMPLETED || !unlocked() || !enabled()) return
        if (mode() == ForegroundMode.UNAVAILABLE) {
            unavailable()
            return
        }
        try {
            start()
        } catch (_: IllegalStateException) {
            unavailable()
        } catch (_: SecurityException) {
            unavailable()
        }
    }
}

internal class StartupOnce {
    private var attempted = false
    private var initialized = false

    fun run(initialize: () -> Unit): Boolean {
        if (attempted) return initialized
        attempted = true
        initialize()
        initialized = true
        return true
    }
}

internal class BootPreferences(context: Context) {
    private val preferences = context.getSharedPreferences("tailtune_boot", Context.MODE_PRIVATE)
    var enabled: Boolean
        get() = preferences.getBoolean("enabled", DEFAULT_ENABLED)
        set(value) { preferences.edit().putBoolean("enabled", value).apply() }

    companion object {
        const val DEFAULT_ENABLED = true
    }
}

internal fun Context.bootForegroundMode(bootOrRestart: Boolean): BootRecovery.ForegroundMode {
    val bluetoothGranted = Build.VERSION.SDK_INT < 31 ||
        listOf(Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.BLUETOOTH_ADVERTISE)
            .all { checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
    return BootRecovery.foregroundMode(
        Build.VERSION.SDK_INT, applicationInfo.targetSdkVersion, bootOrRestart, bluetoothGranted,
    )
}

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        BootRecovery.dispatch(
            action = intent.action,
            unlocked = { context.getSystemService(UserManager::class.java)?.isUserUnlocked == true },
            enabled = { BootPreferences(context).enabled },
            mode = { context.bootForegroundMode(bootOrRestart = true) },
            start = {
                context.startForegroundService(
                    Intent(context, MusicService::class.java).setAction(MusicService.ACTION_BOOT),
                )
            },
            unavailable = {
                context.getSharedPreferences("tailtune_status", Context.MODE_PRIVATE).edit()
                    .putString("status", "TailTune could not start at boot. Open the app and check Bluetooth permissions.")
                    .apply()
            },
        )
    }
}
