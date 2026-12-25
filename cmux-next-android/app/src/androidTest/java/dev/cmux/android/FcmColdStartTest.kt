package dev.cmux.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class FcmColdStartTest {
    private val vault = IdentityVault(InstrumentationRegistry.getInstrumentation().targetContext)

    @Test fun activeMarkerBindsUserAndSession() {
        val key = "test.fcm.active." + UUID.randomUUID()
        val marker = FcmActiveAccount(vault, key)
        fun session(user: String, login: String) = JSONObject().put("id", user).put("sessionId", login)
        try {
            assertFalse(marker.permits(session("u", "s")))
            marker.set(session("u", "s"))
            val restored = FcmActiveAccount(vault, key)
            assertTrue(restored.permits(session("u", "s")))
            assertFalse(restored.permits(session("u", "other")))
            assertFalse(restored.permits(session("other", "s")))
            marker.clear()
            assertFalse(restored.permits(session("u", "s")))
        } finally {
            marker.clear()
        }
    }

    @Test fun replayLedgerPersistsAndExpiresAndCannotCrossAccounts() {
        val key = "test.fcm.replay." + UUID.randomUUID()
        val ledger = FcmReplayLedger(vault, key)
        try {
            assertTrue(ledger.accept("user", "mac", "evt", 1000))
            val restored = FcmReplayLedger(vault, key)
            assertFalse(restored.accept("user", "mac", "evt", 1001))
            assertTrue(restored.accept("user", "otherMac", "evt", 1001))
            assertFalse(restored.accept("other", "mac", "evt2", 1002))
            assertTrue(restored.accept("user", "mac", "evt", 1901))
            ledger.clear()
            assertTrue(restored.accept("other", "mac", "evt", 1902))
        } finally {
            ledger.clear()
        }
    }
}
