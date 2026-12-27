package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamDialogsTest {
    private fun item(type: String, id: Long = 0, label: String = type, children: JSONArray? = null) =
        JSONObject().put("type", type).put("id", id).put("label", label).apply {
            if (children != null) put("items", children)
        }

    @Test
    fun contextRowsRemoveMacOnlyCommandsAndTrimSeparators() {
        val source = JSONArray()
            .put(item("separator"))
            .put(item("command", 50150, "Copy"))
            .put(item("separator"))
            .put(item("command", 9001, "Open Link"))
            .put(item("separator"))
            .put(item("command", 50162, "Inspect"))
            .put(item("separator"))

        val rows = streamPhoneMenuRows(source)
        assertEquals(1, rows.length())
        assertEquals("command", rows.getJSONObject(0).getString("type"))
        assertEquals(9001L, rows.getJSONObject(0).getLong("id"))
    }

    @Test
    fun contextRowsFilterSubmenusRecursivelyAndKeepNestedCommands() {
        val children = JSONArray()
            .put(item("command", 50152, "Paste"))
            .put(item("separator"))
            .put(item("command", 7001, "Open in new tab"))
        val source = JSONArray().put(item("submenu", 300, "Open", children))

        val rows = streamPhoneMenuRows(source)
        assertEquals(1, rows.length())
        val nested = rows.getJSONObject(0).getJSONArray("items")
        assertEquals(1, nested.length())
        assertEquals(7001L, nested.getJSONObject(0).getLong("id"))
        assertEquals(setOf(7001L), streamPhoneCommandIds(source))
    }

    @Test
    fun emptySubmenusAndMacOnlyIdsCannotBeSelected() {
        val source = JSONArray().put(item("submenu", 1, "Mac", JSONArray().put(item("command", 50153))))
        val menu = JSONObject().put("kind", "context").put("items", source)
        assertEquals(0, streamContextMenuRows(menu).length())
        assertFalse(streamContextCommandIds(menu).contains(50153L))
        assertTrue(streamContextCommandIds(menu).isEmpty())
    }

    @Test
    fun selectMenusPreserveOptionIndices() {
        val source = JSONArray().put(item("option", 50150, "Copy")).put(item("option", 12, "One"))
        val menu = JSONObject().put("kind", "select").put("items", source)
        val rows = streamContextMenuRows(menu)
        assertEquals(2, rows.length())
        assertEquals(50150L, rows.getJSONObject(0).getLong("id"))
        assertEquals(12L, rows.getJSONObject(1).getLong("id"))
    }

    @Test fun macSpeechSubmenusAndDisabledItemsNeverReturnACommand() {
        val speech = JSONArray().put(item("command", 101)).put(item("command", 102))
        val rows = JSONArray().put(item("submenu", 100, "Speech", speech))
            .put(item("command", 9000, "Open &Tab && Search").put("enabled", false))
        val shown = streamPhoneMenuRows(rows)
        assertEquals(1, shown.length())
        assertEquals("Open Tab & Search", shown.getJSONObject(0).getString("label"))
        assertTrue(streamPhoneCommandIds(rows).isEmpty())
    }
}
