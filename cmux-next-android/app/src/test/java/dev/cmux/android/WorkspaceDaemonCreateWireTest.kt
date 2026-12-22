package dev.cmux.android

import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkspaceDaemonCreateWireTest {
    private val transcript = mutableListOf<JSONObject>()
    private val listed = JSONObject("""{"workspaces":[{
        "id":17,"key":"key-a","resource_id":"ws_one","screens":[{"panes":[{"id":32,"tabs":[
        {"surface":12,"kind":"pty"},
        {"surface":13,"kind":"browser","url":"about:blank"},
        {"surface":14,"kind":"conversation","conversation":{"agent_session":{}}}
        ]}]}]}]}""")

    private fun exchange(
        refusal: String? = null,
        refusalMethod: String = "new-conversation-tab",
        operation: suspend (LiveDaemon) -> WsItem,
    ): WsItem = runBlocking {
        val responses = Channel<ByteArray>(Channel.UNLIMITED)
        val daemon = LiveDaemon(LiveLines(read = { responses.receive() }, write = { bytes ->
            val packet = JSONObject(bytes.decodeToString())
            transcript += packet
            val method = packet.getString("cmd")
            val data = when (method) {
                "create-workspace" -> JSONObject().put("workspace", 17).put("key", "key-a")
                "new-workspace" -> JSONObject().put("surface", 12)
                "new-browser-tab" -> JSONObject().put("surface", 13)
                "new-conversation-tab" -> JSONObject().put("surface", 14)
                "list-workspaces" -> listed
                "identify", "send", "close-workspace" -> JSONObject()
                else -> error("Unexpected method $method")
            }
            val reply = JSONObject().put("id", packet.getString("id"))
            if (method == refusalMethod && refusal != null) {
                reply.put("ok", false).put("error_code", refusal)
            } else reply.put("ok", true).put("data", data)
            responses.send((reply.toString() + "\n").toByteArray())
        }))
        val reader = launch { daemon.listen {} }
        try {
            operation(daemon)
        } finally {
            reader.cancelAndJoin()
            responses.close()
        }
    }

    @Test fun homeExpansionRequiresTheSelectedMacsActualHome() {
        val home = "/Volumes/Team/ba/"
        assertEquals("/Volumes/Team/ba/dev", agentWorkspaceDirectory("~/dev", home))
        assertEquals("/Volumes/Team/ba", agentWorkspaceDirectory("~", home))
        assertNull(agentWorkspaceDirectory(""))
        for (invalid in listOf(null, "", "/", "relative", "/Users/../other", "/Users/bad\u0000path")) {
            assertThrows(LiveError::class.java) { agentWorkspaceDirectory("~/dev", invalid) }
        }
        assertThrows(LiveError::class.java) { agentWorkspaceDirectory("/private/../etc", home) }
    }

    @Test fun unresolvedHomeFailsBeforeLookingAtWorkspacesOrMutatingTheMac() {
        assertThrows(LiveError::class.java) {
            exchange { it.createAgent("test-mac", "key-a", "~/project", null) }
        }
        assertTrue(transcript.isEmpty())
    }

    @Test fun sameCreateKeyAddressesWorkspaceAndFirstTabAcrossChannels() {
        repeat(2) {
            val created = exchange { daemon ->
                createWorkspace(daemon, "mac-test", "agent", "/Users/test/work", harness = "codex", creationKey = "key-a")
            }
            assertEquals("key-a", created.id)
        }
        val workspaces = transcript.filter { it.text("cmd") == "create-workspace" }
        val tabs = transcript.filter { it.text("cmd") == "new-conversation-tab" }
        assertEquals(2, workspaces.size)
        assertEquals(2, tabs.size)
        for (request in workspaces) {
            assertEquals("key-a", request.getString("key"))
            assertEquals("key-a", request.getString("mutation_id"))
            assertFalse(request.has("cwd"))
        }
        for (tab in tabs) {
            assertEquals(workspaces.first().getString("origin"), tab.getString("origin"))
            assertEquals("key-a-tab", tab.getString("mutation_id"))
            assertEquals(17, tab.getInt("workspace"))
            assertEquals("codex", tab.getJSONObject("agent_session").getString("harness"))
            assertFalse(tab.has("cwd"))
            assertFalse(tab.getJSONObject("agent_session").has("cwd"))
        }
        assertEquals("/Users/test/work" to "codex", pendingWorkspaceStart("mac-test", "ws_one"))
        assertNull(pendingWorkspaceStart("other-mac", "ws_one"))
        clearPendingWorkspaceStart("mac-test", "ws_one")
        assertNull(pendingWorkspaceStart("mac-test", "key-a"))
    }

    @Test fun rejectedTabOnlyClosesItsOwnEmptyWorkspace() {
        val row = listed.getJSONArray("workspaces").getJSONObject(0)
        for (code in listOf("forbidden", "busy", "forbidden")) {
            transcript.clear()
            val error = runCatching {
                exchange(code) { it.createAgent("test-mac", "key-a", "", null) }
            }.exceptionOrNull()
            assertEquals(code, (error as LiveError).code)
            val closes = transcript.filter { it.text("cmd") == "close-workspace" }
            if (code == "forbidden" && !row.has("screens")) {
                assertEquals("key-a", closes.single().getString("key"))
            } else assertTrue(closes.isEmpty())
            row.remove("screens")
        }
    }

    @Test fun staleReplyMustNotAttachChatToAnotherWorkspace() {
        val error = runCatching {
            exchange { it.createAgent("test-mac", "other-key", "", null) }
        }.exceptionOrNull()
        assertEquals("invalid_reply", (error as LiveError).code)
        assertEquals(listOf("create-workspace"), transcript.map { it.text("cmd") })
    }

    @Test fun terminalAndBrowserWritesAreScopedToTheCreatedSurfaceAndPane() {
        val created = exchange { createWorkspace(it, "test-mac", "browser", directory = "/Users/test/project") }
        assertEquals("13", created.active)
        val change = transcript.single { it.text("cmd") == "send" }
        assertEquals(12, change.getInt("surface"))
        assertEquals("cd '/Users/test/project' && clear\n", change.getString("text"))
        val browser = transcript.single { it.text("cmd") == "new-browser-tab" }
        assertEquals(32, browser.getInt("pane"))
        assertEquals("about:blank", browser.getString("url"))
        assertTrue(transcript.none { it.has("cwd") })
    }

    @Test fun unavailableBrowserKeepsCreatedTerminalWithoutReplaying() {
        for (code in listOf("no_browser_host", "unsupported", "unknown_command")) {
            transcript.clear()
            val created = exchange(code, "new-browser-tab") { createWorkspace(it, "test-mac", "browser") }
            assertEquals("12", created.active)
            assertEquals(1, transcript.count { it.text("cmd") == "new-workspace" })
            assertEquals(1, transcript.count { it.text("cmd") == "new-browser-tab" })
            assertTrue(transcript.none { it.text("cmd") == "close-workspace" })
        }
    }

    @Test fun lostBrowserReplyAndDeniedAccessAreNeverTreatedAsUnavailable() {
        for (code in listOf("closed", "reply_timeout", "forbidden", "refused")) {
            transcript.clear()
            val error = runCatching {
                exchange(code, "new-browser-tab") { createWorkspace(it, "test-mac", "browser") }
            }.exceptionOrNull()
            assertEquals(code, (error as LiveError).code)
            assertEquals(1, transcript.count { it.text("cmd") == "new-workspace" })
            assertEquals(1, transcript.count { it.text("cmd") == "new-browser-tab" })
            assertTrue(transcript.none { it.text("cmd") == "close-workspace" })
        }
    }

    @Test fun staleSourceCannotCreateDuplicateAfterDaemonRestarts() {
        val source = WsItem("key-a", "project", "mac-test", "Mac", emptyList(),
            publicId = "ws_one", generation = "old")
        val error = runCatching {
            exchange { createWorkspace(it, source.macId, "duplicate", duplicate = source) }
        }.exceptionOrNull()
        assertEquals("stale_workspace", (error as LiveError).code)
        assertTrue(transcript.none { it.text("cmd") == "new-workspace" })
    }

    @Test fun refusesUnsafeInputBeforeOpeningAnyWorkspace() {
        val error = runCatching {
            exchange { createWorkspace(it, "test-mac", "terminal", directory = "/tmp/a\nb") }
        }.exceptionOrNull()
        assertEquals("invalid_directory", (error as LiveError).code)
        assertTrue(transcript.isEmpty())
    }
}
