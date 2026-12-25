package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertFalse
import org.junit.Test

class IdentityBootstrapTest {
    private fun reply() = JSONObject()
        .put("devices", JSONArray().put(JSONObject().put("device", JSONObject()
            .put("deviceId", "link").put("kind", "phone").put("teamId", "team-1").put("ownerUserId", "user-1"))))
        .put("macs", JSONObject().put("macs", JSONArray().put(JSONObject().put("deviceId", "mac-1"))))
        .put("myMacs", JSONObject().put("macs", JSONArray().put(JSONObject().put("deviceId", "mac-1"))))

    @Test fun parsesTeamAndAccountSnapshotsAsIndependentCopies() {
        val result = IdentityBootstrap.parse(reply(), setOf("link"), "team-1", "user-1")
        assertEquals("mac-1", result.teamMacs.getJSONObject(0).getString("deviceId"))
        assertEquals("mac-1", result.accountMacs!!.getJSONObject(0).getString("deviceId"))
        assertNotSame(result.teamMacs, result.accountMacs)
        result.teamMacs.getJSONObject(0).put("deviceId", "changed")
        assertEquals("mac-1", result.accountMacs.getJSONObject(0).getString("deviceId"))
    }

    @Test
    fun rejectsPerDeviceErrorsWithoutLeakingBackendMessage() {
        val error = runCatching {
            IdentityBootstrap.parse(JSONObject()
                .put("devices", JSONArray().put(JSONObject().put("error", JSONObject()
                    .put("code", "private_code").put("message", "private backend details"))))
                .put("macs", JSONObject().put("macs", JSONArray())))
        }.exceptionOrNull() as? IdentityError
        assertFalse(error == null)
        assertFalse(error!!.message.orEmpty().contains("private"))
    }

    @Test(expected = IdentityError::class)
    fun rejectsDeviceFromAnotherRegistration() {
        IdentityBootstrap.parse(reply(), setOf("other"), "team-1", "user-1")
    }

    @Test(expected = IdentityError::class)
    fun rejectsDeviceFromAnotherTeam() {
        IdentityBootstrap.parse(reply(), setOf("link"), "team-2", "user-1")
    }

    @Test(expected = IdentityError::class)
    fun rejectsRegistrationMissingTeamOrOwner() {
        val missingTeam = reply().apply {
            getJSONArray("devices").getJSONObject(0).getJSONObject("device").remove("teamId")
        }
        IdentityBootstrap.parse(missingTeam, setOf("link"), "team-1", "user-1")
    }

    @Test(expected = IdentityError::class)
    fun rejectsDeviceFromAnotherOwner() {
        IdentityBootstrap.parse(reply(), setOf("link"), "team-1", "user-2")
    }

    @Test(expected = IdentityError::class)
    fun rejectsDuplicateOrMissingRegistrationRows() {
        val duplicate = reply().put("devices", JSONArray()
            .put(JSONObject().put("device", JSONObject().put("deviceId", "link").put("kind", "phone")
                .put("teamId", "team-1").put("ownerUserId", "user-1")))
            .put(JSONObject().put("device", JSONObject().put("deviceId", "link").put("kind", "phone")
                .put("teamId", "team-1").put("ownerUserId", "user-1"))))
        IdentityBootstrap.parse(duplicate, setOf("link", "presence"), "team-1", "user-1")
    }

    @Test(expected = IdentityError::class)
    fun rejectsMissingMacSnapshot() {
        IdentityBootstrap.parse(reply().apply { remove("macs") })
    }

    @Test(expected = IdentityError::class)
    fun rejectsDeviceWithoutSuccessOrError() {
        IdentityBootstrap.parse(reply().put("devices", JSONArray().put(JSONObject())))
    }
}

private fun bootstrapMac(
    id: String = "mac-1", team: String = "team-1", owner: String = "user-1",
) = JSONObject().put("deviceId", id).put("name", "Laptop").put("teamId", team)
    .put("ownerUserId", owner).put("online", true)

class IdentityBootstrapMacRowsTest {
    @Test fun strictRowsRequireOwnerAndTeamAndKeepPresenceFields() {
        val rows = parseIdentityMacRows("user-1", JSONArray().put(bootstrapMac()), "team-1", strict = true)
        assertEquals(listOf(IdentityMac("mac-1", "Laptop", true, "team-1")), rows)
    }

    @Test(expected = IdentityError::class)
    fun strictRowsRejectCrossOwner() {
        parseIdentityMacRows("user-1", JSONArray().put(bootstrapMac(owner = "other")), "team-1", strict = true)
    }

    @Test(expected = IdentityError::class)
    fun strictRowsRejectCrossTeam() {
        parseIdentityMacRows("user-1", JSONArray().put(bootstrapMac(team = "other")), "team-1", strict = true)
    }

    @Test(expected = IdentityError::class)
    fun strictRowsRejectDuplicateIds() {
        parseIdentityMacRows("user-1", JSONArray().put(bootstrapMac()).put(bootstrapMac()), "team-1", strict = true)
    }

    @Test fun legacyRowsSkipForeignOwnerAndRetainValidRows() {
        val rows = parseIdentityMacRows("user-1", JSONArray()
            .put(bootstrapMac(owner = "other"))
            .put(bootstrapMac(id = "mac-2")))
        assertEquals(listOf("mac-2"), rows.map { it.id })
    }
}

class IdentityBootstrapServiceTest {
    private fun teamRow() = bootstrapMac().apply { remove("teamId") }
    private fun snapshot(team: JSONObject, mine: JSONObject? = null) = IdentityBootstrapResult(
        JSONArray().put(team), mine?.let { JSONArray().put(it) },
    )

    @Test fun teamRouteInheritsPlacementAndWinsOverTheAccountWideDuplicate() {
        val team = teamRow().put("awake", false).put("standby", true)
        val result = snapshot(team, bootstrapMac(team = "stale"))
        val mac = result.macs("user-1", "team-1").single()
        assertEquals("team-1", mac.teamId)
        assertFalse(mac.online)
        assertEquals(true, mac.standby)
        assertFalse(team.has("teamId"))
        assertEquals(listOf("team-1", "other"), snapshot(team, bootstrapMac("second", "other"))
            .macs("user-1", "team-1").map { it.teamId })
    }

    @Test fun teamRouteRejectsUnexpectedScopeAndMalformedPresence() {
        val invalid = listOf(
            teamRow().put("teamId", "other"),
            teamRow().put("teamId", JSONObject.NULL),
            teamRow().put("ownerUserId", "other"),
            teamRow().apply { remove("ownerUserId") },
            teamRow().put("online", "true"),
        )
        invalid.forEach {
            assertEquals(IdentityError::class.java, runCatching {
                snapshot(it).macs("user-1", "team-1")
            }.exceptionOrNull()?.javaClass)
        }
    }

    @Test(expected = IdentityError::class)
    fun accountWideRowsNeverInheritATeam() {
        snapshot(teamRow(), teamRow()).macs("user-1", "team-1")
    }

    @Test fun extractsOnlyTheRelayFlagAndToleratesAPartialFailure() {
        fun parse(ice: JSONObject) = IdentityBootstrap.parse(JSONObject()
            .put("devices", JSONArray()).put("macs", JSONObject().put("macs", JSONArray()))
            .put("myMacs", JSONObject().put("error", JSONObject()))
            .put("ice", ice))
        val ice = JSONObject().put("iceServers", JSONArray().put(JSONObject().put("credential", "excluded")))
        assertEquals(true, parse(ice).relayAvailable)
        val result = parse(ice.put("turn", false))
        assertEquals(false, result.relayAvailable)
        assertFalse(result.toString().contains("excluded"))
        assertEquals(null, parse(ice.put("turn", "true")).relayAvailable)
        assertEquals(null, parse(ice.put("turn", true).put("error", JSONObject())).relayAvailable)
    }
}
