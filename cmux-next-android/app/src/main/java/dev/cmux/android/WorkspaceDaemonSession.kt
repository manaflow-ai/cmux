package dev.cmux.android

import org.json.JSONObject

/** _acpmux/info also accepts aliases and prefixes. Only bind a tab when the
 * chosen Mac returns the exact session selected from its chat directory. */
internal fun workspaceSessionHarness(info: JSONObject, sessionId: String): String {
    val session = agentListing(info)
    if (session == null || session.id != sessionId) throw LiveError("missing_session")
    return session.harness
}

internal suspend fun createSessionWorkspace(
    live: LiveSession,
    daemon: LiveDaemon,
    macId: String,
    sessionId: String,
    creationKey: String,
): WsItem {
    if (sessionId.isBlank()) throw LiveError("missing_session")
    val info = live.agentRequest(
        "_acpmux/info", JSONObject().put("sessionId", sessionId).put("waitLogs", false), macId,
    )
    val harness = workspaceSessionHarness(info, sessionId)
    // Replay the same ledger keys as a new chat without starting another
    // session, sending a prompt or inheriting this phone's folder selection.
    val workspace = daemon.createAgent(macId, creationKey, "", harness, sessionId)
    val tab = workspace.tabs.firstOrNull { it.kind == "agent" && it.agentSession == sessionId }
        ?: throw LiveError("missing_session")
    return workspace.copy(active = tab.id)
}
