package dev.cmux.android

import java.net.URI
import java.net.URLDecoder
import kotlinx.coroutines.CancellationException
import org.json.JSONObject

internal data class IdentityTeam(val id: String, val name: String, val selected: Boolean)
internal data class IdentityMac(
    val id: String,
    val name: String,
    val online: Boolean,
    val teamId: String,
    val lastSeen: String? = null,
    val offlineReason: String? = null,
    val standby: Boolean = false,
)

private val routeId = Regex("[a-zA-Z0-9_-]{1,128}")

internal suspend fun IdentityService.teams(): List<IdentityTeam> = identityIO {
    val account = session()
    val list = request(account, IdentityServer.STACK, "/teams?user_id=me")
        .value("Couldn’t load your teams.").getJSONArray("items")
    val personal = "personal-" + account.getString("id")
    val teams = buildList {
        for (i in 0 until list.length()) {
            val team = list.getJSONObject(i)
            val id = team.text("id") ?: continue
            if (routeId.matches(id) && id != personal) {
                add(IdentityTeam(id, team.text("display_name") ?: id, false))
            }
        }
        add(IdentityTeam(personal, "Personal", false))
    }.distinctBy { it.id }
    // Match AppStore.applyLiveTeams. A remembered team is a hint, never membership.
    val selected = selectedTeamId(teams.map { it.id }, account.text("selected"), rememberedTeam(account))
    teams.map { it.copy(selected = it.id == selected) }
}

private suspend fun IdentityService.setSelection(account: JSONObject, team: String) {
    if (team != "personal-" + account.getString("id")) {
        // The server's selected team is best-effort. A local selection remains available offline.
        try {
            request(account, IdentityServer.STACK, "/users/me", "PATCH", JSONObject().put("selected_team_id", team))
        } catch (e: CancellationException) {
            throw e
        } catch (_: java.io.IOException) {
            // The next team read reconciles membership.
        }
    }
    updateSession(account) { it.put("selected", team) }
    IdentityPresence.stop()
    closeLinks()
}

internal suspend fun IdentityService.selectTeam(id: String?) = identityIO {
    val account = session()
    val personal = "personal-" + account.getString("id")
    val team = id ?: personal
    if (team != personal && teams().none { it.id == team }) throw IdentityError("Choose a team you belong to.")
    setSelection(account, team)
}

internal suspend fun IdentityService.createTeam(name: String): IdentityTeam = identityIO {
    val account = session()
    val label = name.trim()
    val limit = if (BuildConfig.DEBUG) 64 else 120
    if (label.length !in 1..limit || label.any(Char::isISOControl)) {
        throw IdentityError("Use a team name of 1 to $limit characters.")
    }
    val reply = if (BuildConfig.DEBUG) {
        request(account, IdentityServer.MOBILE, "/v1/teams", "POST", JSONObject().put("name", label))
    } else {
        request(account, IdentityServer.TEAMS, "/api/teams", "POST", JSONObject().put("displayName", label))
    }
    val team = reply.value("Couldn’t create this team.").getJSONObject("team")
    val id = team.text("id")?.takeIf { routeId.matches(it) } ?: throw IdentityError("Couldn’t confirm the new team.")
    setSelection(account, id)
    IdentityTeam(id, team.text("name") ?: team.text("displayName") ?: label, true)
}

internal suspend fun IdentityService.joinTeam(inviteLink: String) = identityIO {
    val trimmed = inviteLink.trim()
    val code = if ("://" in trimmed) {
        val link = URI(trimmed)
        if (link.scheme != "https" || link.userInfo != null || link.host == null) throw IdentityError("Invalid invitation.")
        link.rawQuery.orEmpty().split('&').filter { it.startsWith("code=") }.singleOrNull()
            ?.let { URLDecoder.decode(it.substringAfter('='), "UTF-8") }
    } else trimmed
    if (code.isNullOrBlank() || code.length > 4096) throw IdentityError("Invalid invitation.")
    request(session(), IdentityServer.STACK, "/team-invitations/accept", "POST", JSONObject().put("code", code))
        .value("This invitation was refused or expired.")
    Unit
}

internal suspend fun IdentityService.inviteLink(teamID: String, email: String): String = identityIO {
    if (!routeId.matches(teamID) || teamID.startsWith("personal-")) throw IdentityError("Select a team to send an invitation.")
    val address = email.trim()
    if (!IdentityProtocol.validEmail(address)) throw IdentityError("Enter a valid email address.")
    val sent = request(session(), IdentityServer.MOBILE, "/v1/teams/$teamID/invites", "POST", JSONObject().put("email", address))
        .value("The team couldn’t send this invitation.")
    if (sent.opt("sent") != true) throw IdentityError("Couldn’t confirm that the invitation was sent.")
    sent.getString("url")
}

internal suspend fun IdentityService.macs(teamId: String? = null): List<IdentityMac> = identityIO {
    val account = session()
    val filter = teamId
    val list = request(account, IdentityServer.MOBILE, "/v1/me/macs")
        .value("Couldn’t discover your Macs.").getJSONArray("macs")
    buildList {
        for (i in 0 until list.length()) {
            val mac = list.getJSONObject(i)
            if (mac.optBoolean("removed")) continue
            val id = mac.text("deviceId")?.takeIf { routeId.matches(it) } ?: continue
            val teamId = mac.text("teamId")?.takeIf { routeId.matches(it) } ?: continue
            if (filter != null && teamId != filter) continue
            val owner = mac.text("ownerUserId")
            if (owner != null && owner != account.getString("id")) continue
            val available = mac.identityOnline()
            add(IdentityMac(
                id, mac.text("name") ?: "Mac", available, teamId, mac.text("lastSeenAt") ?: mac.text("offlineAt"),
                mac.identityOfflineReason(), mac.opt("standby") == true,
            ))
        }
    }.distinctBy { it.id }
}

internal suspend fun IdentityService.unpair(macId: String) = identityIO {
    if (!routeId.matches(macId)) throw IdentityError("Choose a Mac to remove.")
    val account = session()
    val reply = request(account, IdentityServer.MOBILE, "/v1/devices/$macId", "DELETE")
    if (reply.status != 404 && reply.value("Couldn’t remove this Mac.").opt("deleted") != true) {
        throw IdentityError("Couldn’t confirm removal.")
    }
    closeLinks()
    IdentityProof(app, account.getString("id"), phoneId(account), macId).forget()
    forgetBrowserSignIns(app, macId)
    Unit
}

internal suspend fun IdentityService.deletionWarning(): String = identityIO {
    val response = try {
        request(session(), IdentityServer.ACCOUNT, "/api/account/deletion-check")
    } catch (_: java.io.IOException) {
        null
    }
    if (response?.json?.opt("appStoreSubscriptionRenews") == true) {
        "Your Apple subscription will keep renewing. Cancel it separately at https://apps.apple.com/account/subscriptions."
    } else ""
}

/** Only invoked by the explicit final confirmation in Settings. */
internal suspend fun IdentityService.deleteAccount(lease: AccountPreferenceLease?) = identityIO {
    val account = session()
    if (lease == null || !lease.current || !matchesLiveLogin(account, lease.marker)) {
        throw IdentityError("Sign in again to confirm account deletion.")
    }
    request(account, IdentityServer.MOBILE, "/v1/me", "DELETE").value("Couldn’t remove your devices.")
    requireCurrentLogin(account)
    val result = request(account, IdentityServer.ACCOUNT, "/api/account", "DELETE")
        .value("Couldn’t delete your account. Please try again.")
    if (result.optBoolean("deletionPending")) throw IdentityError("Couldn’t confirm deletion. Try again in a moment.")
    finishDeletion(account)
}

internal suspend fun IdentityService.deviceId(): String = identityIO { phoneId(session()) }

internal suspend fun IdentityService.teamPrefs(teamId: String): JSONObject = identityIO {
    if (!routeId.matches(teamId)) throw IdentityError("Choose a team.")
    request(session(), IdentityServer.MOBILE, "/v1/teams/$teamId/prefs")
        .value("Couldn’t read your team appearance.")
}

internal suspend fun IdentityService.setTeamPrefs(teamId: String, patch: JSONObject) = identityIO {
    if (!routeId.matches(teamId)) throw IdentityError("Choose a team.")
    val fields = JSONObject()
    for (key in listOf("emoji", "color", "transparent")) {
        if (patch.has(key)) fields.put(key, patch.get(key))
    }
    if (fields.length() == 0) throw IdentityError("Choose an appearance to save.")
    request(session(), IdentityServer.MOBILE, "/v1/teams/$teamId/prefs", "PUT", fields)
        .value("Couldn’t update your team appearance.")
    Unit
}
