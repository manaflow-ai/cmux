package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject

internal data class IdentityMember(val id: String, val name: String, val isYou: Boolean)

internal data class IdentityDevice(
    val ids: List<String>,
    val name: String,
    val kind: String,
    val online: Boolean?,
    val teamId: String,
    val isThisDevice: Boolean,
    val lastSeenAt: String?,
    val createdAt: String?,
    val receivesNotifications: Boolean,
    val offlineReason: String? = null,
) {
    val id get() = ids.first()
}

internal suspend fun IdentityService.teamMembers(teamId: String): List<IdentityMember> = identityIO {
    val account = session()
    val id = account.getString("id")
    val you = IdentityMember(id, account.text("name") ?: account.getString("email"), true)
    if (teamId == "personal-$id") return@identityIO listOf(you)
    if (!Regex("[a-zA-Z0-9_-]{1,128}").matches(teamId)) throw IdentityError("Choose a team.")
    val profiles = request(account, IdentityServer.STACK, "/team-member-profiles?team_id=$teamId")
        .value("Couldn’t load team members.").getJSONArray("items")
    buildList {
        add(you)
        for (i in 0 until profiles.length()) {
            val profile = profiles.getJSONObject(i)
            val user = profile.text("id") ?: profile.text("user_id") ?: continue
            val name = profile.optJSONObject("team_profile")?.text("display_name") ?: profile.text("display_name")
            add(IdentityMember(user, name ?: "Team member", false))
        }
    }.distinctBy { it.id }
}

internal suspend fun IdentityService.signInMethods(): List<String> = identityIO {
    val account = request(session(), IdentityServer.STACK, "/users/me").value("Couldn’t load sign-in methods.")
    val providers = account.optJSONArray("oauth_providers") ?: JSONArray()
    buildList {
        for (i in 0 until providers.length()) {
            val provider = providers.getJSONObject(i).text("id") ?: continue
            add(when (provider) {
                "github" -> "GitHub"
                "google" -> "Google"
                "apple" -> "Apple"
                else -> provider.replaceFirstChar { it.uppercase() }
            })
        }
        if (account.optBoolean("otp_auth_enabled")) {
            add(account.text("primary_email")?.let { "Email code · $it" } ?: "Email code")
        }
        if (account.optBoolean("has_password")) add("Password")
        if (account.optBoolean("passkey_auth_enabled")) add("Passkey")
    }.distinct()
}

internal suspend fun IdentityService.devices(): List<IdentityDevice> = identityIO {
    val account = session()
    val source = request(account, IdentityServer.MOBILE, "/v1/me/devices")
        .value("Couldn’t load devices.").getJSONArray("devices")
    val ids = phoneIds(account)
    groupedDevices(source, ids.link, ids.presence)
}

/** Fold a companion presence row only when the phone is unambiguous in this team. */
internal fun groupedDevices(source: JSONArray, thisId: String, thisPresence: String? = null): List<IdentityDevice> {
    val suffix = " (presence)"
    val rows = buildList {
        for (i in 0 until source.length()) {
            val item = source.getJSONObject(i)
            val id = item.text("deviceId") ?: continue
            val kind = item.text("kind") ?: continue
            if (kind !in setOf("mac", "phone")) continue
            val online = if (kind == "mac") item.identityOnline() else null
            add(IdentityDevice(
                listOf(id), item.text("name") ?: "Device", kind, online, item.text("teamId").orEmpty(),
                id == thisId, item.text("lastSeenAt") ?: item.text("offlineAt"), item.text("createdAt"), item.optBoolean("push"),
                if (kind == "mac") item.identityOfflineReason() else null,
            ))
        }
    }
    val phones = rows.filter { it.kind == "phone" }.groupBy { it.teamId to it.name }
    return rows.mapNotNull { device ->
        when {
            device.kind == "mac" -> device
            device.id == thisPresence -> null
            device.isThisDevice -> {
                val partner = rows.firstOrNull { it.id == thisPresence && it.kind == "phone" }
                if (partner != null) device.copy(ids = listOf(device.id, partner.id)) else device
            }
            device.name.endsWith(suffix) -> null
            phones[device.teamId to device.name]?.size == 1 -> {
                val partner = phones[device.teamId to device.name + suffix]?.singleOrNull()
                if (partner != null && partner.id != thisPresence) device.copy(ids = listOf(device.id, partner.id)) else device
            }
            else -> device
        }
    }.sortedWith(compareBy({ it.kind != "mac" }, { !it.isThisDevice }, { it.name }, { it.id }))
}
