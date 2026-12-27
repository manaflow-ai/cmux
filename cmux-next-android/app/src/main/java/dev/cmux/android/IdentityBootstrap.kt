package dev.cmux.android

import android.os.Build
import org.json.JSONArray
import org.json.JSONObject

/** The two service registrations sent together by the mobile bootstrap API. */
internal data class IdentityBootstrapDevice(
    val id: String,
    val kind: String,
    val name: String,
)

/** A launch snapshot returned by POST /v1/me/bootstrap. Arrays are private copies. */
internal data class IdentityBootstrapResult(
    val teamMacs: JSONArray,
    val accountMacs: JSONArray?,
    val relayAvailable: Boolean? = null,
) {
    fun macs(owner: String, teamId: String): List<IdentityMac> {
        // GET /v1/teams/{id}/macs omits teamId, including inside bootstrap. Only
        // this part may inherit the team from its authenticated route. HTTP rows
        // still have to identify the owner, unlike a delta on a presence socket.
        for (index in 0 until teamMacs.length()) {
            if (teamMacs.optJSONObject(index)?.text("ownerUserId") != owner) {
                throw IdentityError("Couldn’t discover your Macs.")
            }
        }
        val team = IdentityPresenceWire.snapshot(teamMacs, teamId, owner)?.macs
            ?: throw IdentityError("Couldn’t discover your Macs.")
        val account = accountMacs?.let { parseIdentityMacRows(owner, it, strict = true) }.orEmpty()
        val seen = team.mapTo(hashSetOf()) { it.id }
        return team + account.filter { seen.add(it.id) }
    }
}

/** Parsing and endpoint policy for the iOS-compatible one-round-trip launch. */
internal object IdentityBootstrap {
    /** Parse the service envelope without exposing server messages to the UI. */
    fun parse(
        reply: JSONObject,
        expectedDeviceIds: Set<String>? = null,
        expectedTeamId: String? = null,
        expectedOwnerId: String? = null,
    ): IdentityBootstrapResult {
        val devices = reply.optJSONArray("devices")
            ?: throw IdentityError("Couldn’t register this phone.")
        val returned = hashSetOf<String>()
        for (index in 0 until devices.length()) {
            val item = devices.optJSONObject(index)
                ?: throw IdentityError("Couldn’t register this phone.")
            if (item.optJSONObject("error") != null) throw IdentityError("Couldn’t register this phone.")
            val device = item.optJSONObject("device")
                ?: throw IdentityError("Couldn’t register this phone.")
            val id = device.text("deviceId")
            if (expectedDeviceIds != null || expectedTeamId != null || expectedOwnerId != null) {
                if (id == null || (expectedDeviceIds != null && !expectedDeviceIds.contains(id)) ||
                    device.text("kind") != "phone" ||
                    (expectedTeamId != null && device.text("teamId") != expectedTeamId) ||
                    (expectedOwnerId != null && device.text("ownerUserId") != expectedOwnerId) ||
                    (expectedDeviceIds != null && !returned.add(id))) {
                    throw IdentityError("Couldn’t register this phone.")
                }
            }
        }
        if (expectedDeviceIds != null && returned != expectedDeviceIds) {
            throw IdentityError("Couldn’t register this phone.")
        }
        val macsPart = reply.optJSONObject("macs")
            ?: throw IdentityError("Couldn’t discover your Macs.")
        val teamMacs = macsPart.optJSONArray("macs")
            ?: throw IdentityError("Couldn’t discover your Macs.")
        val minePart = reply.optJSONObject("myMacs")
        val accountMacs = minePart?.optJSONArray("macs")
        return IdentityBootstrapResult(
            JSONArray(teamMacs.toString()),
            accountMacs?.let { JSONArray(it.toString()) },
            // Rust owns GET /v1/ice during prewarm and dial. Keep only the TURN
            // flag from this response, never the short-lived server credentials.
            reply.optJSONObject("ice")?.takeUnless { it.has("error") }?.let {
                if (it.isNull("turn") && it.optJSONArray("iceServers") != null) true
                else it.opt("turn") as? Boolean
            },
        )
    }
}

/** Register both IDs, load the current team and merge the account-wide Mac snapshot. */
internal suspend fun IdentityService.bootstrapMacs(teamId: String): List<IdentityMac> = identityIO {
    val account = session()
    if (!Regex("[a-zA-Z0-9_-]{1,128}").matches(teamId)) {
        throw IdentityError("Couldn’t discover your Macs.")
    }
    val ids = phoneIds(account)
    val deviceName = Build.MODEL.take(64).ifBlank { "Android" }
    val devices = listOf(
        IdentityBootstrapDevice(ids.link, "phone", deviceName),
        IdentityBootstrapDevice(ids.presence, "phone", "$deviceName (presence)"),
    )
    val bodyDevices = JSONArray().also { array ->
        devices.forEach { device ->
            array.put(JSONObject().put("deviceId", device.id).put("kind", device.kind).put("name", device.name))
        }
    }
    val response = request(
        account, IdentityServer.MOBILE, "/v1/me/bootstrap", "POST",
        JSONObject().put("teamId", teamId).put("devices", bodyDevices),
    )
    val result = if (response.status == 404) {
        // Older Workers do not expose bootstrap. Keep the exact iOS fallback
        // order and use the team endpoint rather than silently broadening scope.
        devices.forEach { registerPhone(account, teamId, it.id, presence = it.id == ids.presence) }
        val legacy = request(account, IdentityServer.MOBILE, "/v1/teams/$teamId/macs")
            .value("Couldn’t discover your Macs.")
        IdentityBootstrapResult(legacy.getJSONArray("macs"), null)
    } else {
        IdentityBootstrap.parse(
            response.value("Couldn’t load your Macs."),
            devices.map { it.id }.toSet(), teamId, account.getString("id"),
        )
    }
    val macs = result.macs(account.getString("id"), teamId)
    requireCurrentLogin(account)
    diagnosticRelay.record(account, teamId, result.relayAvailable)
    macs
}
