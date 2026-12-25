package dev.cmux.android

import org.json.JSONObject

/** A fork changes two services. Keep the daemon channel pinned across the agent
 * request, and never replay a mutation if a reply is lost. */
internal suspend fun LiveSession.forkToPane(ws: WsItem, tab: WsTab, destination: String): String? =
    withDaemon(ws.macId) { daemon ->
        forkPaneConversation(
            ws, tab, destination,
            rows = { daemonRows(daemon, ws.macId) },
            fork = { session ->
                agentRequest("session/fork", JSONObject().put("sessionId", session), ws.macId).text("sessionId")
            },
            request = { method, fields -> daemon.request(method, fields) },
        )
    }

private fun forkHarness(ws: WsItem, tab: WsTab, rows: List<JSONObject>): String {
    val pane = tab.pane ?: throw LiveError("missing_pane")
    val surface = tab.surface ?: throw LiveError("missing_surface")
    val record = PaneTargets(ws, rows).pane(pane).second.workspaceEntries("tabs")
        .singleOrNull { it.opt("surface")?.toString() == surface } ?: throw LiveError("stale_tab")
    val binding = record.optJSONObject("conversation")?.optJSONObject("agent_session")
        ?: throw LiveError("missing_session")
    if (record.text("kind") != "conversation" || record.optBoolean("dead") ||
        binding.text("session") != tab.agentSession || record.text("tab_resource_id") != tab.publicId) {
        throw LiveError("stale_tab")
    }
    return binding.text("harness") ?: "claude"
}

internal suspend fun forkPaneConversation(
    ws: WsItem,
    tab: WsTab,
    destination: String,
    rows: suspend () -> List<JSONObject>,
    fork: suspend (String) -> String?,
    request: suspend (String, JSONObject) -> JSONObject,
): String? {
    val action = when (destination) {
        "left", "right", "up", "down" -> "move-split"
        "column" -> "move-column"
        "tab", "workspace" -> null
        else -> throw LiveError("invalid_destination")
    }
    if (ws.offline || ws.isHome) throw LiveError("offline")
    if (tab.kind != "agent" || tab !in ws.tabs) throw LiveError("stale_tab")
    val source = tab.agentSession?.takeIf { it.isNotBlank() } ?: throw LiveError("missing_session")
    val pane = tab.pane ?: throw LiveError("missing_pane")
    val harness = forkHarness(ws, tab, rows())
    val copy = fork(source)?.takeUnless { id -> id.isBlank() || ws.tabs.any { it.agentSession == id } }
        ?: throw LiveError("invalid_reply")

    // The original pane can disappear while the agent makes its copy.
    if (forkHarness(ws, tab, rows()) != harness) throw LiveError("stale_tab")
    val binding = JSONObject().put("session", copy).put("harness", harness)
    val reply = request("new-conversation-tab", JSONObject().put("pane", pane.toLong()).put("agent_session", binding))
    val surface = reply.createdSurface()
    val returnedSurface = (reply.opt("surface") as? Number)?.toLong()
        ?: throw LiveError("invalid_reply")
    if (returnedSurface != surface || ws.tabs.any { it.surface == surface.toString() }) {
        throw LiveError("invalid_reply")
    }

    // Move only the copy named by both the fresh list and the daemon reply.
    val listed = rows()
    val current = listed.mapNotNull { daemonWorkspace(it) }.singleOrNull { it.sameDaemonRow(ws) }
        ?: throw LiveError("stale_workspace")
    val opened = current.tabs.singleOrNull {
        it.surface == surface.toString() && it.pane == pane && it.agentSession == copy
    } ?: throw LiveError("stale_tab")
    if (destination == "workspace") {
        val params = JSONObject().put("surface", surface)
        current.promotedName(opened)?.let { params.put("name", it) }
        request("move-tab-to-new-workspace", params)
        return null
    }
    if (action != null) {
        val (method, params) = PaneTargets(current, listed).tabMove(action, pane, destination, opened)
        request(method, params)
    }
    return opened.id
}
