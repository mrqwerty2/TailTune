package dev.tailtune.standalone

import android.content.Intent
import dev.tailtune.standalone.BootRecovery.ForegroundMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.fail
import org.junit.Test

class BootRecoveryTest {
    @Test fun ignoresUnrelatedAndLockedBroadcastsWithoutReadingPreferences() {
        BootRecovery.dispatch("unrelated", { error("checked unlock") }, { error("read preference") },
            { error("checked mode") }, { error("started") }, { error("reported failure") })
        BootRecovery.dispatch(Intent.ACTION_BOOT_COMPLETED, { false }, { error("read preference") },
            { error("checked mode") }, { error("started") }, { error("reported failure") })
    }

    @Test fun respectsStoredOptOutAndDefaultsToStarting() {
        var starts = 0
        for (enabled in listOf(false, BootPreferences.DEFAULT_ENABLED)) {
            BootRecovery.dispatch(Intent.ACTION_BOOT_COMPLETED, { true }, { enabled },
                { ForegroundMode.MEDIA }, { starts++ }, { error("reported failure") })
        }
        assertEquals(1, starts)
    }

    @Test fun startsOfflineWithBluetoothUnavailableOnAndroid11AndInitializesOnce() {
        var initialized = 0
        val startup = StartupOnce()
        repeat(2) {
            BootRecovery.dispatch(Intent.ACTION_BOOT_COMPLETED, { true }, { true },
                { BootRecovery.foregroundMode(30, 35, bootOrRestart = true, hasBluetooth = false) },
                { startup.run { initialized++ } }, { error("reported failure") })
        }
        assertEquals(1, initialized)
    }

    @Test fun doesNotReinitializeAPartiallyStartedService() {
        val startup = StartupOnce()
        val firstStart = runCatching { startup.run { throw IllegalStateException("startup failed") } }
        assertEquals("startup failed", firstStart.exceptionOrNull()?.message)
        assertFalse(startup.run { fail("initialized a second time") })
    }

    @Test fun selectsACompatibleForegroundType() {
        assertEquals(ForegroundMode.MEDIA, BootRecovery.foregroundMode(34, 35, true, true))
        assertEquals(ForegroundMode.MEDIA, BootRecovery.foregroundMode(35, 34, true, true))
        assertEquals(ForegroundMode.CONNECTED_DEVICE, BootRecovery.foregroundMode(35, 35, true, true))
        assertEquals(ForegroundMode.UNAVAILABLE, BootRecovery.foregroundMode(35, 35, true, false))
        assertEquals(ForegroundMode.MEDIA, BootRecovery.foregroundMode(35, 35, false, false))
    }

    @Test fun reportsMissingPermissionAndRejectedServiceLaunch() {
        var failures = 0
        BootRecovery.dispatch(Intent.ACTION_BOOT_COMPLETED, { true }, { true },
            { ForegroundMode.UNAVAILABLE }, { fail("started without permission") }, { failures++ })
        for (error in listOf(IllegalStateException(), SecurityException())) {
            BootRecovery.dispatch(Intent.ACTION_BOOT_COMPLETED, { true }, { true },
                { ForegroundMode.MEDIA }, { throw error }, { failures++ })
        }
        assertEquals(3, failures)
    }
}
