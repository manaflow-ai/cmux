package dev.cmux.android

import org.json.JSONObject

/** The Mac chooses the folder for a new chat in an existing workspace. Android
 * must ask the daemon instead of deriving a path from the phone's rows. */
internal fun workspaceAgentStartFolder(response: JSONObject): String? {
    // Accept a daemon result or a reply envelope, never a mixture. A malformed
    // envelope must not authorize an unrelated outer folder.
    if (response.has("error") || response.has("result") && response.has("cwd")) return null
    val row = if (response.has("result")) response.optJSONObject("result") ?: return null else response
    val value = row.opt("cwd") as? String
    if (value == null || value.trim() != value || !value.startsWith("/") || value.startsWith("//") ||
        '\u0000' in value || value.split('/').any { it == "." || it == ".." }) return null
    return value
}


/** Resolve a stable workspace resource from the daemon list. Local keys are
 * scoped to a Mac and may be recycled after a restart, so ambiguity is refused. */
internal fun workspaceResourceForStart(rows: List<JSONObject>, macId: String, workspaceId: String): String? =
    rows.mapNotNull { row ->
        runCatching { daemonWorkspace(row) }.getOrNull()
            ?.takeIf { it.macId == macId && it.id == workspaceId }?.publicId
    }.distinct().singleOrNull()

/** Read `workspace.agent_start.get` on the daemon's resource lane. A refusal
 * means this Mac predates the resource. A lost answer is retried once, as on
 * iOS, while malformed paths are ignored rather than trusted. */
internal suspend fun LiveDaemon.workspaceAgentStartFolder(resourceId: String, attempts: Int = 2): String? {
    if (!resourceId.matches(Regex("ws_[A-Za-z0-9_-]{1,160}"))) return null
    repeat(attempts.coerceIn(1, 2)) { attempt ->
        try {
            val reply = resource("workspace.agent_start.get", JSONObject().put("workspace", resourceId))
            return workspaceAgentStartFolder(reply)
        } catch (error: LiveError) {
            // Older daemons refuse this operation. Transport failures get one
            // retry, then the caller uses its existing safe fallback.
            if (error.code in setOf("forbidden", "unsupported", "unknown_command", "unknown_cmd",
                    "invalid_operation", "not_found")) return null
            if (attempt + 1 >= attempts.coerceIn(1, 2)) return null
        }
    }
    return null
}
