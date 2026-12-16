package dev.cmux.android

import java.io.IOException
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentStartTest {
    @Test fun capabilityComesOnlyFromIdentifyAndDistinguishesOldDaemon() {
        val noAnswer = appTabStartSupport(null)
        assertEquals(AgentStartSupport.UNKNOWN, noAnswer)
        val old = daemonCapabilities(JSONObject("""{"capabilities":["agent-session-start-v1"]}"""))
        assertEquals(AgentStartSupport.OUTDATED, appTabStartSupport(old))
        val current = daemonCapabilities(JSONObject("""{"capabilities":["agent-session-start-v1","agent-session-start-app-tab-v1"]}"""))
        assertEquals(AgentStartSupport.SUPPORTED, appTabStartSupport(current))
        assertFalse(supportsAppTabStart(emptySet()))
        assertTrue(mayStartAppTab(emptySet()))
        assertFalse(mayStartAppTab(old))
    }

    @Test fun paramsOmitEmptyHarnessAndUntrustedPaths() {
        val default = appTabStartParams(12)
        assertEquals(12, default.getInt("surface"))
        assertFalse(default.has("harness"))
        assertFalse(default.has("cwd"))
        val picked = appTabStartParams(12, " claude ", "sonnet", "/Users/aziz/project", true)
        assertEquals("claude", picked.getString("harness"))
        assertEquals("sonnet", picked.getString("model"))
        assertEquals("/Users/aziz/project", picked.getString("cwd"))
        assertTrue(picked.getBoolean("home_confirmed"))
        assertThrows(IllegalArgumentException::class.java) { appTabStartParams(1, cwd = "relative") }
    }

    @Test fun replyMapsBoundTrustHomeOldOfflineWithoutRawBody() {
        assertEquals(AppTabStartResult.Bound("s"), appTabStartResult(JSONObject("""{"ok":true,"data":{"session":"s"}}""")))
        assertEquals(AppTabStartResult.Untrusted("/x"), appTabStartResult(JSONObject("""{"ok":false,"data":{"reason":"not_trusted"}}"""), "/x"))
        assertEquals(AppTabStartResult.HomeUnconfirmed("/home/a"), appTabStartResult(JSONObject("""{"ok":false,"data":{"reason":"home_unconfirmed","cwd":"/home/a"}}""")))
        assertEquals(AppTabStartResult.Unsupported, appTabStartResult(JSONObject("""{"ok":false,"data":{"reason":"daemon.outdated","message":"private"}}""")))
        assertEquals(AppTabStartResult.Offline, appTabStartResult(JSONObject("""{"ok":false,"data":{"reason":"link.closed"}}""")))
        assertEquals(AppTabStartResult.Refused("permission_denied"), appTabStartResult(JSONObject("""{"ok":false,"data":{"reason":"permission_denied","url":"https://private"}}""")))
        assertThrows(IOException::class.java) { appTabStartResult(JSONObject("""{"ok":true,"data":{}}""")) }
    }

    @Test fun composerPicksWinAndFirstMessageGetsStableTurnIdentity() {
        val picks = AgentConfig(harness = "codex", model = "gpt", effort = "high")
        assertEquals(picks, mergedAppTabConfig(picks, "claude"))
        assertEquals("claude", mergedAppTabConfig(AgentConfig(), "claude").harness)
        val first = AppTabFirstMessage("p-1", "Review this", listOf("/tmp/a.txt"))
        assertEquals("start-p-1", first.turnId)
        assertThrows(IllegalArgumentException::class.java) { AppTabFirstMessage("p", "", emptyList()) }
        assertThrows(IllegalArgumentException::class.java) { AppTabFirstMessage("p", "x", listOf("relative")) }
    }
}
