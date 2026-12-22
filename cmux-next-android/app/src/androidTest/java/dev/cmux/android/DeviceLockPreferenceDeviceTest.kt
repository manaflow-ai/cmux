package dev.cmux.android

import android.content.Context
import android.content.SharedPreferences
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class DeviceLockPreferenceDeviceTest {
    @Test fun sessionRemovalKeepsDeviceLockAndNeverSignalsUnlock() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = instrumentation.targetContext
        val name = "test-account-" + UUID.randomUUID()
        val prefs = context.getSharedPreferences(name, Context.MODE_PRIVATE)
        val lockChanges = mutableListOf<Boolean>()
        val observer = SharedPreferences.OnSharedPreferenceChangeListener { updated, key ->
            if (key == null || key == "lock") lockChanges += updated.getBoolean("lock", false)
        }
        try {
            for (locked in listOf(true, false, null)) {
                instrumentation.runOnMainSync {
                    val seed = prefs.edit().clear().putString("lastTab", "feed")
                        .putBoolean("browserSignIns.demo", true).putString("lastTeam", "team")
                    if (locked != null) seed.putBoolean("lock", locked)
                    seed.apply()
                    prefs.registerOnSharedPreferenceChangeListener(observer)
                }
                try {
                    removeAccountPreferences(prefs)
                    instrumentation.waitForIdleSync()
                    val expected = if (locked == null) emptyMap() else mapOf("lock" to locked)
                    assertEquals(expected, prefs.all)
                    assertTrue(lockChanges.isEmpty())
                } finally {
                    prefs.unregisterOnSharedPreferenceChangeListener(observer)
                }
            }
        } finally {
            context.deleteSharedPreferences(name)
        }
    }
}
