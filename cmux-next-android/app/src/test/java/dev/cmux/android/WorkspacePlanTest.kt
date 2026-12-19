package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WorkspacePlanTest {
    private val row = WsItem("one", "Alpha", "mac", "Laptop", emptyList(), publicId = "ws_1")

    @Test fun legacyMetadataBecomesDaemonDocumentWithoutConfusingRoomPins() {
        val personal = """
            {"registry_id":"S","pins":[{"session_id":"S","workspace_key":"one","profile":"room"}],
             "workspaces":[{"session_id":"S","workspace_key":"one","index":1,"group":"dev"},
                           {"session_id":"other","workspace_key":"one","index":2,"group":"foreign"}],
             "groups":[{"id":"dev","name":"Project","collapsed":true,"top_index":0}]}
        """.trimIndent().encodeToByteArray()
        val docs = workspacePlanDocument("S", listOf(row), personal)
        val items = JSONObject(docs.decodeToString()).getJSONArray("items")
        val group = items.getJSONObject(0)
        val workspace = items.getJSONObject(1)
        assertEquals("Project", group.getJSONObject("body").getString("name"))
        assertTrue(group.getJSONObject("body").getBoolean("collapsed"))
        assertEquals("itm_g_dev", workspace.getString("parent"))
        assertEquals("sec_m_S", workspace.getString("section"))
        assertEquals("ws_1", workspace.getJSONObject("body").getJSONObject("ref").getString("workspace_id"))
        assertEquals("S", emptyMacSession(docs, null))
    }

    @Test fun demoIdsAndNamesSurviveQuotesAndNonAsciiCharacters() {
        val team = "🚀 \"Android\""
        val rows = listOf(
            row.copy(group = team),
            row.copy(id = "two", group = team, publicId = null),
            row.copy(id = "three", pinned = true, publicId = null),
        )
        val doc = JSONObject(workspacePlanDocument("s", rows, null).decodeToString())
        val items = doc.getJSONArray("items")
        assertEquals(4, items.length())
        assertEquals(team, items.getJSONObject(0).getJSONObject("body").getString("name"))
        assertEquals("itm_g_$team", items.getJSONObject(2).getString("parent"))
        assertEquals("sec_pinned", items.getJSONObject(3).getString("section"))
        assertFalse(items.getJSONObject(3).has("parent"))
    }

    @Test fun archiveAndGroupPinMarksArePersistedInTheSharedSidebarDocument() {
        val marked = row.copy(group = "dev", archived = true, pinnedInGroup = true)
        val doc = JSONObject(workspacePlanDocument("S", listOf(marked), null).decodeToString())
        val item = doc.getJSONArray("items").getJSONObject(1)
        val extra = item.getJSONObject("extra")
        assertTrue(extra.getBoolean("archived"))
        assertTrue(extra.getBoolean("pinned"))
        assertEquals("itm_g_dev", item.getString("parent"))
    }

    @Test fun ambiguousSessionCannotPickSomeoneElsesGroups() {
        val doc = """
            {"sections":[{"kind":{"type":"machine","session_id":"S"}},
                         {"kind":{"type":"machine","session_id":"T"}}]}
        """.trimIndent().encodeToByteArray()
        assertNull(emptyMacSession(doc, null))
        assertEquals("T", emptyMacSession(doc, """{"data":{"registry_id":"T"}}""".encodeToByteArray()))
    }
}
