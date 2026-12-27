package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class IdentityDevicesTest {
    private fun device(id: String, name: String, team: String = "a", kind: String = "phone") =
        JSONObject().put("deviceId", id).put("name", name).put("teamId", team).put("kind", kind)

    @Test fun uniqueCompanionUsesBothIdsWithinTheSameTeam() {
        val rows = groupedDevices(
            JSONArray().put(device("1", "Phone")).put(device("2", "Phone (presence)"))
                .put(device("3", "Phone", "b")).put(device("4", "Phone (presence)", "c")),
            "unlisted",
        )
        assertEquals(listOf(listOf("1", "2"), listOf("3")), rows.map { it.ids })
        assertNull(rows.first().online)
    }

    @Test fun avoidsAmbiguousAndCurrentPhoneMatches() {
        val duplicateNames = JSONArray().put(device("1", "Phone")).put(device("2", "Phone (presence)"))
            .put(device("3", "Phone"))
        val duplicatePresence = JSONArray().put(device("1", "Phone")).put(device("2", "Phone (presence)"))
            .put(device("3", "Phone (presence)"))
        assertEquals(listOf(listOf("1"), listOf("3")), groupedDevices(duplicateNames, "other").map { it.ids })
        assertEquals(listOf("1"), groupedDevices(duplicatePresence, "other").single().ids)
        val own = groupedDevices(JSONArray().put(device("1", "Phone")).put(device("2", "Phone (presence)")), "1").single()
        assertTrue(own.isThisDevice)
        assertEquals(listOf("1"), own.ids)
    }

    @Test fun onlyAwakeOnlineMacsAppearAvailable() {
        val rows = groupedDevices(
            JSONArray().put(device("mac", "Mac", kind = "mac").put("online", true).put("awake", false))
                .put(device("gone", "Mac", kind = "mac").put("online", false))
                .put(device("up", "Mac", kind = "mac").put("online", true))
                .put(device("unsupported", "Unknown", kind = "machine")), "unlisted",
        )
        assertEquals(3, rows.size)
        assertFalse(rows.single { it.id == "mac" }.online!!)
        assertFalse(rows.single { it.id == "gone" }.online!!)
        assertTrue(rows.single { it.id == "up" }.online!!)
    }
}
