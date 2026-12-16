package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class IdentityPresenceWireTest {
    private fun row() = JSONObject().put("deviceId", "mac-1").put("name", "Laptop").put("online", true)
    private fun parse(text: String) = IdentityPresenceWire.parse(text, "personal-user", "user", "phone-presence")
    private fun delta(mac: JSONObject) = parse(JSONObject().put("type", "presence").put("mac", mac).toString())
    private fun snapshot(rows: JSONArray) = IdentityPresenceWire.snapshot(rows, "personal-user", "user")

    @Test fun helloUsesThePresenceDeviceAndInheritsSocketTeam() {
        val hello = JSONObject().put("type", "hello").put("you", "phone-presence")
            .put("macs", JSONArray().put(row().put("ownerUserId", "user")))
        val mac = IdentityMac("mac-1", "Laptop", true, "personal-user")
        assertEquals(IdentityPresenceUpdate(listOf(mac), true), parse(hello.toString()))
        assertEquals(IdentityPresenceUpdate(listOf(mac), false), delta(row()))
        assertNull(parse(hello.put("you", "phone-link").toString()))
        hello.remove("you")
        assertNull(parse(hello.toString()))
    }

    @Test fun removalDoesNotBecomeAnOfflineRow() {
        val removed = row().put("online", false).put("removed", true)
        assertEquals(IdentityPresenceUpdate(emptyList(), false, "mac-1"), delta(removed))
        assertEquals(IdentityPresenceUpdate(emptyList(), true), snapshot(JSONArray().put(removed)))
        assertNull(delta(removed.put("ownerUserId", "somebody-else")))
    }

    @Test fun incompleteOrCrossTeamSnapshotsDoNotReplaceTheList() {
        assertEquals(IdentityPresenceUpdate(emptyList(), true), snapshot(JSONArray()))
        assertNull(snapshot(JSONArray().put(row()).put(row())))
        assertNull(snapshot(JSONArray().put(row()).put(JSONObject.NULL)))
        for (bad in listOf(
            row().put("ownerUserId", "other"),
            row().put("teamId", "other"),
            row().put("deviceId", "../cross-team"),
            row().put("online", "true"),
            row().put("awake", "false"),
            row().put("name", JSONObject.NULL),
            row().put("removed", "true"),
        )) {
            assertNull(delta(bad))
            assertNull(snapshot(JSONArray().put(bad)))
        }
    }

    @Test fun asleepOverridesAnOpenSocketAndLastSeenTakesPriority() {
        val mac = row().put("awake", JSONObject.NULL)
        assertTrue(mac.identityOnline())
        assertFalse(mac.put("awake", false).identityOnline())
        assertTrue(mac.put("awake", true).identityOnline())
        val suspended = mac.put("offlineReason", "sleep").put("offlineAt", "2026-12-14T01:00:00Z")
        assertFalse(suspended.identityOnline())
        assertEquals("2026-12-14T01:00:00Z", delta(suspended)?.macs?.single()?.lastSeen)
        assertEquals("2026-12-14T01:00:01Z", delta(suspended.put("lastSeenAt", "2026-12-14T01:00:01Z"))?.macs?.single()?.lastSeen)
        assertFalse(row().put("online", false).put("awake", true).identityOnline())
    }

    @Test fun unrelatedAndInvalidFramesNeverPublishState() {
        for (text in listOf(
            "pong", "[]", "{", """{"type":"error","message":"ignored"}""", """{"type":"signal"}""",
            """{"type":"presence","mac":null}""", """{"type":"hello","you":"phone-presence"}""",
            """{"type":"hello","you":"phone-presence","macs":[]} trailing""",
        )) assertNull(parse(text))
    }

    @Test fun standbyOnlyKeepsAnOfflineReasonWhenRelevant() {
        val source = row().put("standby", true).put("offlineReason", "quit")
        assertNull(delta(source)?.macs?.single()?.offlineReason)
        val gone = delta(source.put("online", false))!!.macs.single()
        assertTrue(gone.standby)
        assertEquals("quit", gone.offlineReason)
        assertEquals("sleep", delta(row().put("offlineReason", "sleep"))?.macs?.single()?.offlineReason)
        assertNull(delta(source.put("standby", "true")))
        assertNull(delta(row().put("online", false).put("offlineReason", "unknown"))?.macs?.single()?.offlineReason)
    }

    @Test fun wakeProofCanOnlyNameThePreviouslyPairedMacAndPhone() {
        val proof = listOf("cmux-mobile wake v1", "mac", "phone", "1700000000000", "ab".repeat(16)).joinToString("\n")
        assertTrue(PairProof.isWake(proof.toByteArray(), "mac", "PHONE"))
        assertFalse(PairProof.isWake(proof.toByteArray(), "other", "phone"))
        assertFalse(PairProof.isWake(proof.toByteArray(), "mac", "other"))
        assertFalse(PairProof.isWake((proof + "\n").toByteArray(), "mac", "phone"))
        assertFalse(PairProof.isWake(proof.replace("wake", "different").toByteArray(), "mac", "phone"))
    }
}
