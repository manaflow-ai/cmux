package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentDirectoryTest {
    private fun summary(id: String) = JSONObject().put("sessionId", id).put("harness", "codex")

    @Test
    fun inferenceModeDestinationsAreSkippedButCustomEndpointsRemainAvailable() {
        val reply = JSONObject("""
            {"defaultHarness":"cmux","harnesses":{
              "cmux":{"requiresInferenceMode":true,"particle":true},
              "cmux-models":{"requiresInferenceMode":true},
              "custom":{"endpoint":true,"particle":true},
              "codex":{"family":"codex"}}}
        """)

        assertEquals(listOf("codex", "custom"), agentMenus(reply, null).map { it.choice.id }.sorted())
    }

    @Test
    fun savedDirectoryKeepsOnlyDisplayFieldsForTheSameTeamAndMac() {
        val row = AgentListing("a", "  Sharpen the icons  ", "codex", "/Work", "running",
            archived = true, updatedAt = 123L, lastPrompt = "Private history", unread = true)
        val saved = requireNotNull(SavedAgentDirectory.encode("team", "mac", listOf(row, row)))
        val value = saved.getJSONArray("rows").getJSONObject(0)
        assertEquals(1, saved.getJSONArray("rows").length())
        assertEquals(setOf("id", "title", "cwd", "harness", "archived", "updatedAt"), value.keys().asSequence().toSet())
        assertFalse(saved.toString().contains("Private history"))
        val restored = SavedAgentDirectory.decode("team", "mac", JSONObject(saved.toString())).single()
        assertEquals(row.copy(title = row.displayTitle, status = "idle", lastPrompt = "", unread = false), restored)
        assertTrue(SavedAgentDirectory.decode("team", "elsewhere", saved).isEmpty())
        assertTrue(SavedAgentDirectory.decode("elsewhere", "mac", saved).isEmpty())
        assertNull(SavedAgentDirectory.encode("", "mac", listOf(row)))
        assertNull(SavedAgentDirectory.encode("team", " ", listOf(row)))
        value.put("status", "running").put("unread", true).put("lastPrompt", "Extra")
        assertEquals(restored, SavedAgentDirectory.decode("team", "mac", saved).single())
        value.put("archived", "true")
        assertTrue(SavedAgentDirectory.decode("team", "mac", saved).isEmpty())
        value.put("archived", true)
        assertTrue(SavedAgentDirectory.decode("team", "mac", saved.put("version", 2)).isEmpty())
    }

    @Test
    fun savedDirectoryLimitsRowsAndEscapedBytesAndNeverTruncatesIds() {
        val rows = List(160) { AgentListing("chat-$it", "title", "codex", "cwd", "idle") }
        fun saved(chats: List<AgentListing>) = requireNotNull(SavedAgentDirectory.encode("team", "mac", chats))
        val invalid = listOf(rows.first().copy(id = "x".repeat(257)), rows.first().copy(harness = "a".repeat(129)))
        assertEquals(rows.take(100), SavedAgentDirectory.decode("team", "mac", saved(invalid + rows)))
        val large = saved(rows.map { it.copy(title = "a".repeat(199) + "🙂", cwd = "\n".repeat(511) + "🙂") })
        assertTrue(large.toString().toByteArray().size <= 128 * 1024)
        val kept = SavedAgentDirectory.decode("team", "mac", large)
        assertTrue(kept.isNotEmpty())
        assertEquals("a".repeat(199), kept.first().title)
        assertEquals("\n".repeat(511), kept.first().cwd)
        val escaped = saved(rows.map { it.copy(cwd = "\u0001".repeat(512)) })
        assertTrue(escaped.toString().toByteArray().size <= 128 * 1024)
        assertTrue(escaped.getJSONArray("rows").length() in 1..99)
        assertTrue(SavedAgentDirectory.decode("team", "mac", escaped.put("extra", "a".repeat(131072))).isEmpty())
    }

    @Test
    fun firstPageReplacesCachedTailAndConfirmedEmptyPageClearsIt() {
        val a = AgentListing("a", "First", "codex", "", "idle")
        val b = a.copy(id = "b")
        val before = AgentDirectoryPage(listOf(a, b), "after-b")
        val first = AgentDirectoryPage(listOf(a), "after-a")
        assertEquals(first, before.merging(first, more = false, hasLivePage = false))
        assertEquals(before, before.merging(first, more = false, hasLivePage = true))
        assertEquals(before, first.merging(before, more = true, hasLivePage = true))
        val empty = AgentDirectoryPage(emptyList(), null)
        assertEquals(empty, before.merging(empty, more = false, hasLivePage = true))
        val saved = requireNotNull(SavedAgentDirectory.encode("team", "mac", empty.rows))
        assertEquals(0, saved.getJSONArray("rows").length())
    }

    @Test
    fun olderWatchNotificationCannotRestorePreviouslyChangedDirectoryEntry() {
        val current = AgentListing("a", "Current", "codex", "", "idle", archived = true, updatedAt = 9)
        val notification = JSONObject().put("session", summary("a").put("title", "Old").put("updatedAt", 8))
        assertEquals(listOf(current), applyAgentUpdate(listOf(current), notification))
        val newer = JSONObject().put("session", summary("a").put("title", "New").put("updatedAt", 10))
        val result = applyAgentUpdate(listOf(current), newer)
        assertEquals("New", result.single().title)
        val purge = JSONObject().put("kind", "purged").put("sessionId", "a")
        val saved = requireNotNull(SavedAgentDirectory.encode("team", "mac", applyAgentUpdate(result, purge)))
        assertTrue(SavedAgentDirectory.decode("team", "mac", saved).isEmpty())
    }

    @Test
    fun excludesPeerSideAndSubagentChats() {
        for (key in listOf("peer", "spawnedBy", "startedBy")) {
            assertNull(agentListing(summary("s").put(key, "other")))
        }
        assertNull(agentListing(summary("s").put("tags", JSONObject().put("side", "1"))))
        assertNull(agentListing(summary("s").put("harness", "")))
        assertNull(agentListing(summary("")))
        assertEquals("New chat", agentListing(summary("s").put("title", " "))?.displayTitle)
    }

    @Test
    fun scopesArchiveAndMatchesEveryWordAcrossFields() {
        val item = requireNotNull(agentListing(summary("s")
            .put("title", "Fix Café")
            .put("cwd", "/Users/user/Work/cmux")
            .put("lastPrompt", "Check the render pass")
            .put("status", "waiting")))
        val copy = item.copy(id = "t", archived = true)
        val rows = listOf(item, copy)
        assertEquals("Needs you · ~/Work/cmux", item.subtitle)
        assertEquals(listOf(item), filterAgentListings(rows, false, " CAFE   cmux CODEX Render "))
        assertEquals(listOf(copy), filterAgentListings(rows, true, "café"))
        assertTrue(filterAgentListings(rows, false, "Render Update").isEmpty())
        assertTrue(requireNotNull(agentListing(summary("s").put("tags", JSONObject().put("archived", "1")))).archived)
    }

    @Test
    fun changedSessionUpdatesInPlaceCreationPrependsAndPurgeRemoves() {
        val before = listOf("a", "b").map { requireNotNull(agentListing(summary(it))) }
        val patch = JSONObject().put("session", summary("b").put("status", "running"))
        val after = applyAgentUpdate(before, patch)
        assertEquals(listOf("a", "b"), after.map { it.id })
        assertTrue(after.last().active)
        assertFalse(before.last().active)
        val created = applyAgentUpdate(after, JSONObject().put("session", summary("c")))
        assertEquals(listOf("c", "a", "b"), created.map { it.id })
        assertEquals(after, applyAgentUpdate(created, JSONObject().put("kind", "purged").put("sessionId", "c")))
    }

    @Test
    fun macReportedChoicesControlVisibilityEffortAndConfiguration() {
        val harnesses = JSONObject("""
            {"defaultHarness":"codex","harnesses":{
              "shell":{"kind":"terminal"},
              "router":{"pickerHidden":true},
              "broken":{"unavailable":{"reason":"not installed"}},
              "codex":{"family":"codex","start":{"model":"fast","effort":"high"},
                "reported":{"modes":[{"id":"ask","name":"Ask"}],"configOptions":[
                  {"id":"reasoning_effort","category":"thought_level","options":[{"value":"high","name":"High"}]},
                  {"id":"fast_mode","options":[{"group":"enabled","options":[{"value":"on"},{"value":"off"}]}]}
                ]}}
            }}
        """)
        val models = JSONObject("""
            {"harnesses":[{"harness":"codex","topModels":["v2","fast","lite"],"models":[
                {"id":"fast"},{"id":"v2","aliases":["fast"],"efforts":["medium","high"]},
                {"id":"v1"},{"id":"lite","efforts":["low"],"defaultEffort":"low"}
            ]}]}
        """)
        val menu = agentMenus(harnesses, models)
        assertEquals(listOf("codex", "broken"), menu.map { it.choice.id })
        assertTrue(menu.last().choice.unavailable)
        assertEquals("not installed", menu.last().choice.unavailableReason)
        val options = menu.first()
        assertEquals(listOf("v2", "lite"), options.visibleModels("fast").map { it.choice.id })
        assertEquals(listOf("v2", "v1", "lite"), options.visibleModels("v1").map { it.choice.id })
        val initial = options.normalize(AgentConfig())
        assertEquals("v2", initial.model)
        assertEquals("high", initial.effort)
        assertEquals("reasoning_effort", initial.effortOptionId)
        val picked = options.normalize(initial.copy(model = "lite", mode = "ask", options = mapOf("fast_mode" to "on")))
        assertEquals("low", picked.effort)
        assertEquals("ask", picked.mode)
        assertEquals(mapOf("fast_mode" to "on"), picked.options)
        val replaced = options.normalize(picked.copy(harness = "other"))
        assertEquals(initial, replaced)
    }
}
