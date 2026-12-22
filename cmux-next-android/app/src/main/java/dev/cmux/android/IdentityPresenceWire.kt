package dev.cmux.android

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import org.json.JSONTokener

internal data class IdentityPresenceUpdate(
    val macs: List<IdentityMac>,
    val snapshot: Boolean,
    val removedId: String? = null,
)

/** A sleeping Mac can still have a half-open signaling socket. Older hosts omit awake. */
internal fun JSONObject.identityOnline(): Boolean =
    opt("online") == true && opt("awake") != false && opt("offlineReason") != "sleep"

internal fun JSONObject.identityOfflineReason(): String? = text("offlineReason")?.takeIf { reason ->
    reason == "sleep" || (opt("online") != true && reason in setOf("quit", "signed_out", "connections_off"))
}

internal object IdentityPresenceWire {
    private val routeId = Regex("[a-zA-Z0-9_-]{1,128}")

    fun parse(text: String, teamId: String, owner: String, deviceId: String): IdentityPresenceUpdate? {
        val frame = try {
            val reader = JSONTokener(text)
            val value = reader.nextValue() as? JSONObject ?: return null
            if (reader.nextClean() != '\u0000') return null
            value
        } catch (_: JSONException) {
            return null
        }
        if (deviceId.isBlank() || (frame.has("you") && frame.opt("you") != deviceId)) return null
        return when (frame.opt("type")) {
            "hello" -> {
                if (!frame.has("you")) return null
                snapshot(frame.optJSONArray("macs") ?: return null, teamId, owner)
            }
            "presence" -> {
                val row = frame.optJSONObject("mac") ?: return null
                val id = row.scopedId(teamId, owner) ?: return null
                if (row.opt("removed") == true) {
                    IdentityPresenceUpdate(emptyList(), snapshot = false, removedId = id)
                } else {
                    val mac = row.readMac(id, teamId) ?: return null
                    IdentityPresenceUpdate(listOf(mac), snapshot = false)
                }
            }
            else -> null
        }
    }

    /** Replacing a team's list is atomic. A malformed row cannot erase a previously known Mac. */
    fun snapshot(macs: JSONArray, teamId: String, owner: String): IdentityPresenceUpdate? {
        if (!routeId.matches(teamId) || owner.isBlank()) return null
        val rows = mutableListOf<IdentityMac>()
        val seen = hashSetOf<String>()
        for (index in 0 until macs.length()) {
            val row = macs.optJSONObject(index) ?: return null
            val id = row.scopedId(teamId, owner) ?: return null
            if (!seen.add(id)) return null
            if (row.opt("removed") != true) rows.add(row.readMac(id, teamId) ?: return null)
        }
        return IdentityPresenceUpdate(rows, snapshot = true)
    }

    // The authenticated team socket omits teamId, and deltas omit ownerUserId as well.
    private fun JSONObject.scopedId(teamId: String, owner: String): String? {
        if (!routeId.matches(teamId) || owner.isBlank()) return null
        if (has("teamId") && opt("teamId") != teamId) return null
        if (has("ownerUserId") && opt("ownerUserId") != owner) return null
        if (!isNull("removed") && opt("removed") !is Boolean) return null
        return text("deviceId")?.takeIf { routeId.matches(it) }
    }

    private fun JSONObject.readMac(id: String, teamId: String): IdentityMac? {
        val name = text("name") ?: return null
        if (opt("online") !is Boolean || (!isNull("awake") && opt("awake") !is Boolean)) return null
        if (!isNull("offlineReason") && opt("offlineReason") !is String) return null
        if (!isNull("standby") && opt("standby") !is Boolean) return null
        return IdentityMac(
            id, name, identityOnline(), teamId, text("lastSeenAt") ?: text("offlineAt"),
            identityOfflineReason(), opt("standby") == true,
        )
    }
}
