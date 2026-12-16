package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AccountPreferencePolicyTest {
    @Test fun durablePreferencesUseAnAllowlistOnCaptureAndRestore() {
        val durable = mapOf(
            "setupFinished" to true, "activeTeam" to "team-one", "tab" to "workspaces",
            "live.mac.team-one" to "mac-a", "workspaceMac.team-one" to "mac-a",
            "teamColor.team-one" to "#446688", "teamEmoji.team-one" to "🌿", "teamTransparent.team-one" to true,
            "notifications.mac.mac-a" to false, "chief.mute.false.mac-a.c1" to true,
            "feed.team-one.read" to """["one","two"]""",
        )
        val transient = mapOf(
            "folderAccess.mac-a" to "allow", "folderAllowAll" to true, "browserSignIns.mac-a" to "allow",
            "chief.agreements" to "accepted", "diagnostics.local" to true, "agent.mode" to "auto",
            "notifications.previews" to true,
            "grant" to true, "selected" to "team-one", "workspaceFolds.team-one" to setOf("group"),
            "feed.team-one.messages" to "draft", "access" to "sample", "refresh" to "sample",
        )
        val record = AccountPreferencePolicy.capture(durable + transient, false)
        assertEquals(durable, AccountPreferencePolicy.restore(record, false))
        for ((key, value) in transient) {
            assertFalse(record.has(key))
            record.put(key, value)
            assertFalse(AccountPreferencePolicy.deviceSetting(key))
        }
        assertEquals(durable, AccountPreferencePolicy.restore(record, false))
        assertEquals(mapOf("setupFinished" to true), AccountPreferencePolicy.restore(record, true))
    }

    @Test fun malformedSettingsCannotChangeTheLaunchDestinationOrGrantAccess() {
        val bad = JSONObject().put("setupFinished", "yes").put("tab", "workspace:private")
            .put("teamTransparent.a", 1).put("live.mac.team/other", "mac").put("teamColor.a", true)
            .put("feed.a.read", """[{"body":"message"}]""").put("chief.mute.false.a.b", "true")
            .put("feed.a.done", "x".repeat(270_000)).put("notifications.mac.a", "true")
        assertTrue(AccountPreferencePolicy.restore(bad, false).isEmpty())
    }

    @Test fun deviceChoicesAreNeverBundledWithAccountData() {
        val keys = listOf("appearance", "accent", "lock", "haptics", "notifications.level",
            "terminalFont", "terminalFontSize", "terminalTheme", "transport", "followUp", "keyClicks",
            "wrapCode", "devswitch.tabs.history", "menu.close", "developer.mock")
        assertTrue(keys.all(AccountPreferencePolicy::deviceSetting))
        assertEquals(0, AccountPreferencePolicy.capture(keys.associateWith { true }, false).length())
    }

    @Test fun reviewContentRequiresTheVerifiedServersBoolean() {
        val flag = "cmuxReviewDemoContent"
        val user = JSONObject()
            .put("primary_email", "review@example.invalid")
            .put("display_name", "Reviewer")
            .put("client_metadata", JSONObject().put(flag, true))
            .put("demo", true)
        assertFalse(reviewContentForVerifiedAccount(user))
        val metadata = JSONObject()
        user.put("client_read_only_metadata", metadata)
        for (value in listOf(false, "true", 1, 2.5, JSONObject.NULL, JSONObject().put("enabled", true))) {
            metadata.put(flag, value)
            assertFalse(reviewContentForVerifiedAccount(user))
        }
        metadata.put(flag, true)
        assertTrue(reviewContentForVerifiedAccount(user))
        user.remove("primary_email")
        assertTrue(reviewContentForVerifiedAccount(user))
    }

    @Test fun ownerRecordsSurviveReloginAndLiveMarkersDoNot() {
        val owner = AccountPreferencePolicy.record("account-a", false)
        assertFalse(owner.contains("account-a"))
        assertNotEquals(owner, AccountPreferencePolicy.record("account-b", false))
        assertNotEquals(owner, AccountPreferencePolicy.record("account-a", true))
        val first = AccountPreferencePolicy.marker("account-a", false, "first")
        assertNotEquals(first, AccountPreferencePolicy.marker("account-a", false, "second"))
        assertNotEquals(first, AccountPreferencePolicy.marker("account-b", false, "first"))
    }

    @Test fun serverTeamWinsAndEveryFallbackRequiresMembership() {
        val teams = listOf("personal", "team1", "team2")
        assertEquals("team2", selectedTeamId(teams, "team2", "team1"))
        assertEquals("team1", selectedTeamId(teams, "removed", "team1"))
        assertEquals("personal", selectedTeamId(teams, null, "removed"))
    }

    @Test fun staleConfirmationCannotRunAgainstADifferentLoginOrReviewAccount() {
        val marker = AccountPreferencePolicy.marker("alice", false, "one")
        val account = JSONObject().put("id", "alice").put("sessionId", "one")
        assertTrue(matchesLiveLogin(account, marker))
        assertFalse(matchesLiveLogin(account, null))
        assertFalse(matchesLiveLogin(account, AccountPreferencePolicy.marker("bob", false, "one")))
        assertFalse(matchesLiveLogin(account, AccountPreferencePolicy.marker("alice", false, "two")))
        assertFalse(matchesLiveLogin(account.put("demo", true), marker))
        assertFalse(matchesLiveLogin(JSONObject(), marker))
    }

    @Test fun lateRegistrationCannotBelongToAnotherLogin() {
        fun login(owner: String, request: String) = JSONObject().put("id", owner).put("sessionId", request)
        val active = login("a", "current")
        assertTrue(sameLogin(active, login("a", "current")))
        assertFalse(sameLogin(active, login("a", "old")))
        assertFalse(sameLogin(active, login("b", "current")))
        assertFalse(sameLogin(JSONObject(), JSONObject()))
        assertFalse(sameLogin(login("a", ""), login("a", "")))
    }
}
