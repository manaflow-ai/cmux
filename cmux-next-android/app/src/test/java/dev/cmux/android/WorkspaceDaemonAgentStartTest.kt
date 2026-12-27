package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class WorkspaceDaemonAgentStartTest {
    @Test fun acceptsOnlyAbsoluteNormalizedMacFolders() {
        assertEquals("/Users/aziz/Projects/cmux", workspaceAgentStartFolder(JSONObject("""{"result":{"cwd":"/Users/aziz/Projects/cmux"}}""")))
        assertEquals("/tmp/chat", workspaceAgentStartFolder(JSONObject("""{"cwd":"/tmp/chat"}""")))
        assertEquals("/", workspaceAgentStartFolder(JSONObject("""{"cwd":"/"}""")))
        for (path in listOf("", "//tmp/chat", " /tmp/chat", "/tmp/../chat", "/tmp/./chat", "/tmp/a\u0000b", "~/chat")) {
            assertNull(path, workspaceAgentStartFolder(JSONObject().put("result", JSONObject().put("cwd", path))))
        }
    }

    @Test fun resourceResolutionIsScopedToMacAndRefusesAmbiguousKeys() {
        fun row(mac: String, key: String, resource: String) = JSONObject().apply {
            put("macId", mac).put("key", key).put("resource_id", resource)
            put("screens", org.json.JSONArray().put(JSONObject().put("panes", org.json.JSONArray()))).put("name", key)
        }
        val rows = listOf(row("mac-a", "w1", "ws_a"), row("mac-b", "w1", "ws_b"))
        assertEquals("ws_a", workspaceResourceForStart(rows, "mac-a", "w1"))
        assertNull(workspaceResourceForStart(rows, "mac-c", "w1"))
        assertNull(workspaceResourceForStart(rows + row("mac-a", "w1", "ws_other"), "mac-a", "w1"))
    }

    @Test fun malformedOrMissingResourceIsNeverTrusted() {
        assertNull(workspaceAgentStartFolder(JSONObject("""{"result":{"cwd":3}}""")))
        assertNull(workspaceAgentStartFolder(JSONObject("""{"result":{}}""")))
        assertNull(workspaceAgentStartFolder(JSONObject("""{"result":{"cwd":"/tmp/a/b"},"cwd":"/tmp/other"}""")))
        assertNull(workspaceAgentStartFolder(JSONObject("""{"result":null,"cwd":"/tmp/other"}""")))
        assertNull(workspaceAgentStartFolder(JSONObject("""{"error":{},"cwd":"/tmp/other"}""")))
        assertNull(workspaceAgentStartFolder(JSONObject("""{"cwd":" /tmp/other "}""")))
    }
}
