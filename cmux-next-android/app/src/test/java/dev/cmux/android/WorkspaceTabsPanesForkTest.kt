package dev.cmux.android

import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WorkspaceTabsPanesForkTest {
    private fun chat(surface: Int, session: String) = JSONObject()
        .put("surface", surface).put("tab_resource_id", "tab-$surface")
        .put("kind", "conversation").put("title", "Transport\nReview")
        .put("conversation", JSONObject().put("agent_session", JSONObject()
            .put("session", session).put("harness", "codex").put("host", "unused")))

    private fun rows(includeCopy: Boolean = false, generation: String = "g", copyId: String = "copy"): List<JSONObject> {
        val tabs = JSONArray().put(chat(7, "original"))
        if (includeCopy) tabs.put(chat(8, copyId))
        val pane = JSONObject().put("id", 3).put("tabs", tabs)
        val screen = JSONObject().put("panes", JSONArray().put(pane))
        return listOf(JSONObject().put("macId", "mac").put("key", "project").put("generation", generation)
            .put("screens", JSONArray().put(screen)))
    }

    private val ws = requireNotNull(daemonWorkspace(rows().single()))
    private val source = ws.tabs.single()

    @Test fun forkEachDestinationMovesOnlyTheConfirmedCopy() {
        val destinations = mapOf("left" to "left", "right" to "right", "up" to "top", "down" to "bottom",
            "column" to "", "tab" to "", "workspace" to "")
        for ((destination, edge) in destinations) {
            val writes = mutableListOf<String>()
            var created = false
            val result = runBlocking {
                forkPaneConversation(ws, source, destination, rows = { rows(created) }, fork = {
                    assertEquals("original", it)
                    writes += "fork"
                    "copy"
                }) { method, params ->
                    writes += method
                    if (method == "new-conversation-tab") {
                        assertEquals(3, params.getInt("pane"))
                        val binding = params.getJSONObject("agent_session")
                        assertEquals("copy", binding.getString("session"))
                        assertEquals("codex", binding.getString("harness"))
                        assertFalse(binding.has("host"))
                        created = true
                        JSONObject().put("surface", 8)
                    } else {
                        assertEquals(8, params.getInt("surface"))
                        if (destination == "workspace") {
                            assertEquals("Transport", params.getString("name"))
                            assertFalse(params.has("pane"))
                        } else {
                            assertEquals(3, params.getInt("pane"))
                            assertEquals(edge, params.optString("edge"))
                        }
                        JSONObject()
                    }
                }
            }
            val moves = when (destination) {
                "tab" -> emptyList()
                "workspace" -> listOf("move-tab-to-new-workspace")
                "column" -> listOf("move-tab-to-column")
                else -> listOf("move-tab-to-split")
            }
            assertEquals(listOf("fork", "new-conversation-tab") + moves, writes)
            assertEquals(if (destination == "workspace") null else "copy", result)
        }
    }

    @Test fun unsupportedDestinationAndRecycledWorkspaceAreRejectedBeforeFork() {
        for (destination in listOf("window", "tab")) {
            assertThrows(LiveError::class.java) {
                runBlocking {
                    forkPaneConversation(ws, source, destination,
                        rows = { if (destination == "tab") rows(generation = "other") else rows() },
                        fork = { error("Unexpected fork") }, request = { _, _ -> error("Unexpected write") })
                }
            }
        }
    }

    @Test fun changedOriginalAfterForkCannotOpenTabInReusedPane() {
        var forked = false
        assertThrows(LiveError::class.java) {
            runBlocking {
                forkPaneConversation(ws, source, "left",
                    rows = { if (forked) rows(generation = "changed") else rows() },
                    fork = { forked = true; "copy" }, request = { _, _ -> error("Unexpected write") })
            }
        }
        assertTrue(forked)
    }

    @Test fun mismatchedNewSessionCannotBeMovedAndWillNotBeRetried() {
        val writes = mutableListOf<String>()
        assertThrows(LiveError::class.java) {
            runBlocking {
                forkPaneConversation(ws, source, "workspace", rows = { rows(writes.size == 2, copyId = "another") },
                    fork = { writes += "fork"; "copy" }) { method, _ ->
                    writes += method
                    JSONObject().put("surface", 8)
                }
            }
        }
        assertEquals(listOf("fork", "new-conversation-tab"), writes)
    }
}
