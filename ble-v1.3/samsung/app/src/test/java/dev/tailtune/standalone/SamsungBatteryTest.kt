package dev.tailtune.standalone

import android.os.BatteryManager
import org.junit.Assert.*
import org.junit.Test

class SamsungBatteryTest {
    @Test
    fun scalesValidReadingsWithoutPollingCapacity() {
        fun percent(level: Int, scale: Int) =
            SamsungBattery.fromAndroid(level, scale, BatteryManager.BATTERY_STATUS_CHARGING) {
                error("Fallback should only be used for invalid sticky readings")
            }.percent

        assertEquals(0, percent(0, 200))
        assertEquals(14, percent(29, 200))
        assertEquals(15, percent(30, 200))
        assertEquals(100, percent(Int.MAX_VALUE, Int.MAX_VALUE))
    }

    @Test
    fun invalidLevelUsesOnlyValidCapacity() {
        assertEquals(42, SamsungBattery.fromAndroid(101, 100, -1) { 42 }.percent)
        assertNull(SamsungBattery.fromAndroid(-1, 0, -1) { Int.MIN_VALUE }.percent)
        assertNull(SamsungBattery.fromAndroid(0, 0, -1) { 101 }.percent)
        assertNull(SamsungBattery.fromAndroid(-1, -1, -1) { null }.percent)
    }

    @Test
    fun detailedStatusPreservesLegacyFullAndChargingSemantics() {
        val states = listOf(
            Triple(BatteryManager.BATTERY_STATUS_CHARGING, "charging", true),
            Triple(BatteryManager.BATTERY_STATUS_FULL, "full", true),
            Triple(BatteryManager.BATTERY_STATUS_DISCHARGING, "not_charging", false),
            Triple(BatteryManager.BATTERY_STATUS_NOT_CHARGING, "not_charging", false),
        )
        for ((platformStatus, label, legacy) in states) {
            val reading = SamsungBattery.fromAndroid(-1, 0, platformStatus) { null }
            assertEquals(label, reading.status?.wireValue)
            assertEquals(legacy, reading.status?.legacyCharging)
            assertNull(reading.percent)
        }
    }

    @Test
    fun unknownChargingIsIndependentOfAnAvailablePercentage() {
        val reading = SamsungBattery.fromAndroid(40, 100, BatteryManager.BATTERY_STATUS_UNKNOWN) { null }
        assertEquals(40, reading.percent)
        assertNull(reading.status)
    }
}
