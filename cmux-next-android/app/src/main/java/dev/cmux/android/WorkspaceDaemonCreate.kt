package dev.cmux.android

import java.util.UUID
import kotlinx.coroutines.CancellationException
import org.json.JSONObject

// The phone hands the selected folder to the agent's first prompt. It must never
// supply a working directory in a create-workspace or new-conversation-tab request.
private data class PendingAgentStart(
    val key: String,
    val resource: String?,
    val folder: String?,
    val harness: String?,
)

// One record per new workspace, addressable by either daemon key or resource ID.
// Keep the cache bounded if the person closes many tabs before the first message.
private val pendingStarts = linkedMapOf<Pair<String, String>, PendingAgentStart>()

private fun pendingStart(macId: String, workspaceId: String): PendingAgentStart? =
    pendingStarts[macId to workspaceId] ?: pendingStarts.entries.firstOrNull {
        it.key.first == macId && it.value.resource == workspaceId
    }?.value

internal fun pendingWorkspaceStart(macId: String, workspaceId: String): Pair<String?, String?>? =
    synchronized(pendingStarts) { pendingStart(macId, workspaceId)?.let { it.folder to it.harness } }

internal fun clearPendingWorkspaceStart(macId: String, workspaceId: String) {
    synchronized(pendingStarts) {
        pendingStart(macId, workspaceId)?.let { pendingStarts.remove(macId to it.key) }
    }
}

internal fun agentWorkspaceDirectory(path: String, known: List<String>): String? {
    if (path.isEmpty()) return null
    if ('\u0000' in path || ".." in path.split('/')) throw LiveError("invalid_directory")
    if (path.startsWith("/")) return path
    if (path != "~" && !path.startsWith("~/")) throw LiveError("invalid_directory")
    val homes = known.distinct().mapNotNull {
        val parts = it.split('/', limit = 4)
        if (parts.size >= 3 && parts[0].isEmpty() && parts[1] in setOf("Users", "home") &&
            parts[2] !in setOf("", "Shared", ".", "..")) "/${parts[1]}/${parts[2]}" else null
    }
    val home = homes.groupingBy { it }.eachCount().entries
        .sortedWith(compareByDescending<Map.Entry<String, Int>> { it.value }.thenBy { it.key })
        .firstOrNull()?.key ?: throw LiveError("invalid_directory")
    val suffix = path.drop(1).trim('/')
    return if (suffix.isEmpty()) home else "$home/$suffix"
}

internal fun workspaceDirectoryLine(path: String): String? {
    if (path.isEmpty() || path == "~" || path == "~/") return null
    if ((!path.startsWith("/") && !path.startsWith("~/")) || path.split('/').contains("..") ||
        path.codePoints().anyMatch {
            it == '\\'.code || it == '!'.code || when (Character.getType(it)) {
                Character.CONTROL.toInt(), Character.FORMAT.toInt(),
                Character.LINE_SEPARATOR.toInt(), Character.PARAGRAPH_SEPARATOR.toInt() -> true
                else -> false
            }
        }
    ) throw LiveError("invalid_directory")
    val prefix = if (path.startsWith("~/")) "~/" else ""
    val literal = path.removePrefix(prefix).replace("'", "'\\''")
    return "cd $prefix'$literal' && clear\n"
}

internal fun JSONObject.createdSurface(): Long =
    (opt("surface") as? Number)?.toLong()?.takeIf { it >= 0 } ?: throw LiveError("invalid_reply")

internal suspend fun LiveDaemon.createdRow(macId: String, surface: Long): WsItem =
    listDaemonWorkspaces(this, macId).singleOrNull { row -> row.tabs.any { it.surface == surface.toString() } }
        ?: throw LiveError("missing_workspace")

// An older Mac may create the terminal but lack a browser runtime. A lost
// response is ambiguous and must never cause another workspace to be made.
internal fun LiveError.browserUnavailable(): Boolean = code in setOf(
    "unsupported", "unknown_command", "unknown_cmd", "no_browser_host", "no_browser_runtime",
    "browser_unavailable", "browser_unsupported",
)

internal suspend fun LiveDaemon.createAgent(
    macId: String, key: String, directory: String, harness: String?, sessionId: String? = null,
): WsItem {
    val known = if (directory.startsWith("~")) {
        listDaemonWorkspaces(this, macId).map { it.folder }
    } else emptyList()
    val cwd = agentWorkspaceDirectory(directory, known)
    val origin = "android-new-workspace"
    val made = request("create-workspace", JSONObject().put("name", "New Chat").put("key", key)
        .put("origin", origin).put("mutation_id", key))
    val number = (made.opt("workspace") as? Number)?.toLong() ?: throw LiveError("invalid_reply")
    if (made.text("key") != key) throw LiveError("invalid_reply")
    if (made.optBoolean("replayed")) {
        // A closed workspace may leave a ledger receipt. Never apply that
        // receipt's numeric id to a later workspace.
        val listed = daemonRows(this, macId)
        if (listed.none { it.text("key") == key && it.optLong("id", -1) == number }) {
            throw LiveError("stale_workspace")
        }
    }
    val session = JSONObject()
    if (!harness.isNullOrBlank()) session.put("harness", harness)
    if (sessionId != null) session.put("session", sessionId)
    val tab = try {
        request("new-conversation-tab", JSONObject().put("workspace", number).put("agent_session", session)
            .put("origin", origin).put("mutation_id", "$key-tab"))
    } catch (error: LiveError) {
        if (error.code in setOf("forbidden", "refused", "unsupported", "invalid_params")) {
            // A lost answer can be replayed with the same key. Only undo a
            // refused tab if this is still the empty workspace just made.
            try {
                val row = daemonRows(this, macId).singleOrNull {
                    it.text("key") == key && it.optLong("id", -1) == number
                }
                if (row != null && row.workspaceEntries("screens").all { screen ->
                        screen.workspaceEntries("panes").all { it.workspaceEntries("tabs").isEmpty() }
                    }) {
                    request("close-workspace", JSONObject().put("key", key))
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Preserve the tab refusal when the link also failed during cleanup.
            }
        }
        throw error
    }
    val row = listDaemonWorkspaces(this, macId).singleOrNull { it.id == key }
        ?: throw LiveError("missing_workspace")
    val surface = tab.createdSurface().toString()
    val agent = row.tabs.singleOrNull { it.surface == surface && it.kind == "agent" }
        ?: throw LiveError("missing_tab")
    if (sessionId == null && agent.agentSession == null && (cwd != null || harness != null)) {
        synchronized(pendingStarts) {
            pendingStarts[macId to key] = PendingAgentStart(key, row.publicId, cwd, harness)
            if (pendingStarts.size > 256) pendingStarts.remove(pendingStarts.keys.first())
        }
    }
    return row.copy(active = agent.id)
}

internal suspend fun createWorkspace(
    daemon: LiveDaemon,
    macId: String,
    kind: String,
    directory: String = "",
    duplicate: WsItem? = null,
    harness: String? = null,
    creationKey: String = UUID.randomUUID().toString(),
): WsItem {
    if (kind == "agent") return daemon.createAgent(macId, creationKey, directory, harness)
    val copying = kind == "duplicate" || kind == "duplicate-terminals"
    if (copying != (duplicate != null) || (!copying && kind !in setOf("terminal", "browser", "stream-browser"))) {
        throw LiveError("unsupported_workspace_action")
    }
    if (duplicate != null) {
        if (duplicate.isHome || duplicate.macId != macId) throw LiveError("stale_workspace")
        return duplicateWorkspace(daemon, duplicate, browsers = kind == "duplicate")
    }
    val line = workspaceDirectoryLine(directory)
    val name = directory.trimEnd('/').substringAfterLast('/').takeUnless { it.isEmpty() || it == "~" }
        ?: "New Workspace"
    val first = daemon.request("new-workspace", JSONObject().put("name", name)).createdSurface()
    if (line != null) daemon.request("send", JSONObject().put("surface", first).put("text", line))
    val created = daemon.createdRow(macId, first)
    if (kind == "terminal") return created
    val pane = created.tabs.single { it.surface == first.toString() }.pane?.toLongOrNull()
        ?: throw LiveError("invalid_reply")
    val page = try {
        daemon.request("new-browser-tab", JSONObject().put("pane", pane).put("url", "about:blank")).createdSurface()
    } catch (error: LiveError) {
        if (error.browserUnavailable()) return created
        throw error
    }
    val refreshed = daemon.createdRow(macId, page)
    if (!created.sameDaemonRow(refreshed)) throw LiveError("stale_workspace")
    val tab = refreshed.tabs.singleOrNull { it.surface == page.toString() && it.kind == "browser" }
        ?: throw LiveError("missing_tab")
    return refreshed.copy(active = tab.id)
}
