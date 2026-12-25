package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** DaemonTree's sidebar label precedence must match iOS for every tab kind. */
class AndroidWorkspaceTitleParityTest {
    private fun row(label: String? = null, title: String? = null, tabKind: String = "pty", tabName: String? = null,
                    agent: String? = null): JSONObject = JSONObject().apply {
        put("key", "workspace-17").put("macId", "mac-1")
        if (label != null) put("label", label)
        if (title != null) put("title", title)
        put("screens", JSONArray().put(JSONObject().put("active", true).put("panes", JSONArray().put(
            JSONObject().put("id", 1).put("active_tab", 0).put("tabs", JSONArray().put(JSONObject().apply {
                put("surface", 1).put("kind", tabKind)
                if (tabName != null) put("name", tabName)
                if (agent != null) put("agent_name", agent)
                if (tabKind == "conversation") put("conversation", JSONObject().put("agent_session", JSONObject().put("session", "s1")))
            }))
        ))))
    }

    @Test fun explicitAndMacLabelsWinBeforeTheFrontTabFallback() {
        assertEquals("Mac sidebar", daemonWorkspace(row(label = "Mac sidebar"))?.name)
        assertEquals("Named workspace", daemonWorkspace(row(title = "Named workspace"))?.name)
        assertEquals("Build task", daemonWorkspace(row(tabKind = "conversation", tabName = "Build task", agent = "Claude"))?.name)
        // DaemonTree.workspaceTitle reads terminal titles only from a published
        // Mac label. Without a label it falls back to the name, then Workspace.
        assertEquals("Shell", daemonWorkspace(row(label = "Shell", tabKind = "pty"))?.name)
        assertEquals("workspace-17", daemonWorkspace(row(tabName = "shell").put("name", "workspace-17"))?.name)
        assertEquals("Workspace", daemonWorkspace(row(tabKind = "pty"))?.name)
    }

    @Test fun homeDockIsExcludedFromTheWorkspaceList() {
        val home = row(tabKind = "conversation").apply {
            getJSONArray("screens").getJSONObject(0).getJSONArray("panes").getJSONObject(0)
                .getJSONArray("tabs").getJSONObject(0).getJSONObject("conversation").put("page", "home-dock")
        }
        assertNull(daemonWorkspace(home))
    }
}
