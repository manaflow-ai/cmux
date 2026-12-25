package dev.cmux.android

import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

/** Device preferences stay in place. Everything else is session-only unless explicitly
 * admitted below. Never restore permission prompts, folder access or browser consent. */
internal object AccountPreferencePolicy {
    private val device = setOf(
        "lock", "appearance", "accent", "matchMacTheme", "compactWorkspaceList", "horizontalTabs",
        "haptics", "dismissKeyboardAfterSend", "followUp", "wrapCode", "keyClicks", "keyBar",
        "terminalFont", "terminalFontSize", "terminalTheme", "terminalJumpToBottom", "terminalCustomKeys",
        "predictiveEcho", "fitToPhone", "workspaceGroupFolder", "transport", "tailscaleFallback",
        "alignKeepalives", "ultra", "agentCLIHybrid", "relayOnly", "blockUDP", "forceRelay",
        "proxyOnly", "dropWireGuard", "browserVideoOnChannel", "browserSearchEngine", "browserOpenDefault",
        "notifications", "askedNotifications", "notifications.level",
        "screen.fit", "screen.quality", "screen.trackpad", "screen.indirect", "screen.viewOnly", "screen.stats",
        "callModel", "callVoice", "chief.zoom", "terminalChat", "feed", "calls", "cloud", "voice",
        "screenSharing", "longPressMenusAvailable", "matchMacThemeAvailable", "billingDemo",
        "developer.mock", "developer.demo", "developer.indicator", "developer.demoTimeline",
        "developer.slowApproval", "bench.seconds", "bench.scroll", "bench.whole",
        "stress.count", "stress.groups", "stress.rate",
    )

    fun deviceSetting(key: String) = key in device || key.startsWith("devswitch.") || key.startsWith("menu.")

    private val identifier = Regex("[A-Za-z0-9_-]{1,128}")
    private val teamSetting = Regex("(live\\.mac|workspaceMac|teamColor|teamEmoji|teamTransparent|notifications\\.mac)\\.[A-Za-z0-9_-]{1,128}")
    private val feedMarks = Regex("feed\\.[A-Za-z0-9_-]{1,128}\\.(read|acknowledged|done|muted)")
    private val threadSetting = Regex("chief\\.(mute|read|colors)\\.false\\.[A-Za-z0-9_-]{1,128}\\.[A-Za-z0-9_-]{1,128}")

    private fun keep(key: String, value: Any?, review: Boolean): Boolean {
        if (key == "setupFinished") return value is Boolean
        if (review) return false
        if (key == "tab") return value is String && RootTab.entries.any { it.route == value }
        if (key == "activeTeam") return value is String && identifier.matches(value)
        if (validChiefTranslationKey(key)) return value is String && validChiefLanguage(value)
        if (teamSetting.matches(key)) return when (key.substringBefore('.')) {
            "teamTransparent", "notifications" -> value is Boolean
            "teamColor", "teamEmoji" -> value is String && value.length <= 128
            else -> value is String && identifier.matches(value)
        }
        if (threadSetting.matches(key)) {
            return if (key.startsWith("chief.colors.")) value is String && value.length <= 512 else value is Boolean
        }
        // FeedMarks retains at most 500 interaction IDs. A message, approval or workspace
        // snapshot is never a preference, even if it was put under a read-mark key.
        if (!feedMarks.matches(key) || value !is String || value.length > 262144) return false
        return runCatching {
            val ids = JSONArray(value)
            ids.length() <= 500 && (0 until ids.length()).all { i ->
                val id = ids.opt(i)
                id is String && id.length in 1..512 && id.none { it.isISOControl() }
            }
        }.getOrDefault(false)
    }

    fun capture(values: Map<String, *>, review: Boolean): JSONObject = JSONObject().apply {
        for ((key, value) in values) if (keep(key, value, review)) put(key, value)
    }

    fun restore(record: JSONObject?, review: Boolean): Map<String, Any> = buildMap {
        if (record != null) for (key in record.keys()) {
            val value = record.opt(key)
            if (value != null && keep(key, value, review)) put(key, value)
        }
    }

    fun record(owner: String, review: Boolean): String {
        require(owner.isNotBlank())
        return "preferences.v1." + digest(if (review) "review:$owner" else "live:$owner")
    }

    fun marker(owner: String, review: Boolean, request: String): String {
        require(request.isNotBlank())
        return digest(record(owner, review) + ":" + request)
    }

    private fun digest(value: String) = MessageDigest.getInstance("SHA-256")
        .digest(value.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
}

/** Only the verified account response can select review content. Match the strict
 * Boolean in CMUXAuthUser.demonstrationContentEnabled, excluding editable metadata. */
internal fun reviewContentForVerifiedAccount(user: JSONObject): Boolean =
    user.optJSONObject("client_read_only_metadata")?.opt("cmuxReviewDemoContent") == true

/** A confirmation or asynchronous write only belongs to the live login that opened it. */
internal fun matchesLiveLogin(account: JSONObject, marker: String?): Boolean {
    if (marker == null || account.optBoolean("demo")) return false
    val id = account.text("id") ?: return false
    val request = account.text("sessionId") ?: return false
    return AccountPreferencePolicy.marker(id, false, request) == marker
}

internal fun selectedTeamId(teams: List<String>, selected: String?, remembered: String?): String =
    selected?.takeIf { it in teams } ?: remembered?.takeIf { it in teams } ?: teams.first()

/** Device registration and vault writes begun before a switch must fail closed, even
 * if the same owner has already signed in again with a different request. */
internal fun sameLogin(active: JSONObject, expected: JSONObject): Boolean {
    val account = active.text("id") ?: return false
    val request = active.text("sessionId") ?: return false
    return account == expected.text("id") && request == expected.text("sessionId")
}
