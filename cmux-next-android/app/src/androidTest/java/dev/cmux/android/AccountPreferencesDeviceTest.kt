package dev.cmux.android

import android.content.Context
import android.content.SharedPreferences
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class AccountPreferencesDeviceTest {
    private val a = LaunchSession("a", false)
    private val b = LaunchSession("b", false)

    private fun withPreferences(test: (SharedPreferences, AccountPreferences) -> Unit) {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val name = "test-account-prefs-" + UUID.randomUUID()
        try {
            val prefs = context.getSharedPreferences(name, Context.MODE_PRIVATE)
            test(prefs, AccountPreferences(prefs))
        } finally {
            context.deleteSharedPreferences(name)
        }
    }

    @Test fun roundTripDoesNotCarryGrantsAndStaleEditorsCannotWriteToTheNextLogin() =
        withPreferences { live, store ->
            val records = mutableMapOf<String, JSONObject>()
            live.edit().putBoolean("lock", true).putString("appearance", "dark").commit()
            val account = store.activate(a, "first", true, records::get)
            val old = account.preferences
            old.edit().putBoolean("setupFinished", true).putString("activeTeam", "team-a")
                .putString("live.mac.team-a", "mac-a").putString("teamColor.team-a", "#407530")
                .putString("browserSignIns.mac-a", "allow").putBoolean("folderAllowAll", true).commit()
            val delayed = old.edit().putBoolean("setupFinished", true).putString("activeTeam", "wrong")
            val record = checkNotNull(store.retire(a, "first"))
            records[AccountPreferencePolicy.record("a", false)] = record
            store.signedOut()
            assertEquals(mapOf("lock" to true, "appearance" to "dark"), live.all)
            assertFalse(account.current)
            live.edit().putBoolean("setupFinished", true).commit() // unowned write
            val other = store.activate(b, "second", true, records::get).preferences
            assertFalse(delayed.commit())
            old.edit().putBoolean("folderAllowAll", true).apply()
            assertFalse(other.getBoolean("setupFinished", false))
            assertFalse(other.contains("activeTeam"))
            assertFalse(other.contains("live.mac.team-a"))
            assertFalse(other.contains("folderAllowAll"))
            other.edit().putString("activeTeam", "team-b").commit()
            assertNull(old.getString("activeTeam", null))
            store.signedOut()
            val restored = store.activate(a, "third", true, records::get).preferences
            assertTrue(restored.getBoolean("lock", false))
            assertEquals("dark", restored.getString("appearance", null))
            assertTrue(restored.getBoolean("setupFinished", false))
            assertEquals("team-a", restored.getString("activeTeam", null))
            assertEquals("mac-a", restored.getString("live.mac.team-a", null))
            assertEquals("#407530", restored.getString("teamColor.team-a", null))
            assertFalse(restored.contains("browserSignIns.mac-a"))
            assertFalse(restored.contains("folderAllowAll"))
        }

    @Test fun legacySettingsAreAdoptedOnlyByAnAlreadyAuthenticatedSession() =
        withPreferences { live, store ->
            live.edit().putBoolean("setupFinished", true).putString("folderAccess.mac-a", "allow").commit()
            val account = store.activate(a, "existing", false) { null }
            assertTrue(account.preferences.getBoolean("setupFinished", false))
            assertFalse(account.preferences.contains("folderAccess.mac-a"))
            // Rotation shares the existing lease and keeps in-session decisions.
            account.preferences.edit().putString("folderAccess.mac-a", "deny").commit()
            val again = store.activate(a, "existing", false) { error("no archive needed") }
            assertTrue(account.preferences === again.preferences)
            assertEquals("deny", again.preferences.getString("folderAccess.mac-a", null))
            // Simulate a crash after the vault removed its session, before clearing live keys.
            val afterCrash = AccountPreferences(live)
            val next = afterCrash.activate(b, "new", true) { null }
            assertFalse(next.preferences.contains("setupFinished"))
            assertFalse(next.preferences.contains("folderAccess.mac-a"))
        }

    @Test fun signedOutUpgradeAndDeletedRecordsCannotBeAdoptedAtLogin() =
        withPreferences { live, store ->
            live.edit().putBoolean("setupFinished", true).putString("tab", "settings").commit()
            store.signedOut()
            val signed = store.activate(a, "current", true) { null }
            assertFalse(signed.preferences.contains("setupFinished"))
            signed.preferences.edit().putBoolean("setupFinished", true).commit()
            store.retire(a, "current")
            store.signedOut()
            // Account deletion discards the snapshot instead of committing it.
            val again = store.activate(a, "later", true) { null }
            assertFalse(again.preferences.contains("setupFinished"))
            assertFalse(again.preferences.contains("tab"))
        }

    @Test fun aRetiredObserverCannotReceiveTheNextOwnersValues() =
        withPreferences { _, store ->
            val old = store.activate(a, "first", true) { null }.preferences
            var observed = false
            val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
                if (key == "activeTeam") observed = true
            }
            old.registerOnSharedPreferenceChangeListener(listener)
            store.signedOut()
            val next = store.activate(b, "second", true) { null }
            next.preferences.edit().putString("activeTeam", "secret-team").commit()
            InstrumentationRegistry.getInstrumentation().waitForIdleSync()
            assertFalse(observed)
            old.unregisterOnSharedPreferenceChangeListener(listener)
        }
}
