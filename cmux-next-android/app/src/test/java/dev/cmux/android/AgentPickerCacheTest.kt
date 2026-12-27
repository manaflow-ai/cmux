package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentPickerCacheTest {
    private fun catalog(): List<AgentHarnessMenu> {
        val effort = listOf(AgentMenuItem("low", "Low"), AgentMenuItem("high", "High"))
        val mode = listOf(AgentMenuItem("ask", "Ask"), AgentMenuItem("plan", "Plan"))
        val extra = AgentSettingMenu("speed", "Speed", listOf(AgentMenuItem("fast", "Fast"), AgentMenuItem("safe", "Safe")))
        return listOf(
            AgentHarnessMenu(
                AgentMenuItem("codex", "Codex"),
                listOf(AgentModelMenu(AgentMenuItem("gpt", "GPT", "temporarily unavailable"), effort, "high", listOf("default"), false)),
                preferredModel = "gpt", modes = mode, extras = listOf(extra), effortChoices = effort,
                preferredEffort = "high", effortOptionId = "reasoning_effort",
            ),
            AgentHarnessMenu(AgentMenuItem("claude", "Claude Code", "not installed"), emptyList(), "", emptyList()),
        )
    }

    @Test fun cacheRoundTripIsPresentationOnlyAndPreservesPickerValues() {
        val value = requireNotNull(AgentCatalogCache.encode("team-1", "mac-1", catalog()))
        val rows = value.getJSONArray("harnesses")
        assertEquals(2, rows.length())
        assertFalse(value.toString().contains("command"))
        assertFalse(value.toString().contains("environment"))
        assertEquals(catalog(), AgentCatalogCache.decode("team-1", "mac-1", JSONObject(value.toString())))
        assertTrue(AgentCatalogCache.decode("team-2", "mac-1", value).isEmpty())
        assertTrue(AgentCatalogCache.decode("team-1", "mac-2", value).isEmpty())
        assertTrue(AgentCatalogCache.decode("team-1", "mac-1", value.put("version", 2)).isEmpty())
    }

    @Test fun partialCatalogKeepsCurrentModelModeEffortAndExtraValues() {
        val picks = AgentConfig("codex", "gpt", "high", "ask", mapOf("speed" to "fast"), "reasoning_effort")
        val sparse = AgentHarnessMenu(AgentMenuItem("codex", "Codex"), emptyList(), "", emptyList())
        assertEquals(picks, sparse.normalize(picks))
        val roundTrip = AgentCatalogCache.decode("team", "mac", AgentCatalogCache.encode("team", "mac", catalog())).first()
        // The restored model was marked unavailable. Do not silently select it.
        assertEquals(picks.copy(model = ""), roundTrip.normalize(picks))
    }

    @Test fun cacheArchiveIsScopedBoundedAndLatestTargetWins() {
        val first = requireNotNull(AgentCatalogCache.encode("team", "mac-1", catalog()))
        val second = requireNotNull(AgentCatalogCache.encode("team", "mac-2", catalog()))
        var archive: JSONObject? = null
        repeat(20) { index ->
            val mac = "mac-$index"
            archive = AgentCatalogCache.archive(archive, "team", mac, first)
        }
        archive = AgentCatalogCache.archive(archive, "team", "mac-2", second)
        val latestKey = requireNotNull(AgentCatalogCache.scope("team", "mac-2"))
        assertNotNull(archive?.optJSONObject(latestKey))
        assertTrue(requireNotNull(archive).length() <= 8)
        assertTrue(archive.toString().toByteArray().size <= 256 * 1024)
        assertNull(AgentCatalogCache.scope("", "mac"))
        assertNull(AgentCatalogCache.scope("team", ""))
    }

    @Test fun appTabPicksAndDraftRemainBoundToTheUnboundSurface() {
        val picks = AgentConfig("codex", "gpt", "high", "ask")
        assertEquals(picks, mergedAppTabConfig(picks, "claude"))
        assertEquals("claude", mergedAppTabConfig(AgentConfig(), "claude").harness)
        val first = AppTabFirstMessage("p-1", "Review this", listOf("/tmp/a.txt"))
        assertEquals("start-p-1", first.turnId)
    }
}
