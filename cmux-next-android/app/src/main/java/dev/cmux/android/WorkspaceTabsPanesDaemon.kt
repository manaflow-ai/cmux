package dev.cmux.android

import kotlinx.coroutines.CancellationException
import org.json.JSONObject

/** Scope the Mac's Undo confirmation to the exact workspace, screen and revision it describes. */
internal data class PendingLayoutUndo(
    val pane: String,
    val screen: Long,
    val revision: Long,
    val closing: Int,
    internal val workspace: WsItem,
)

internal data class PaneMutationResult(val pending: PendingLayoutUndo? = null, val opened: String? = null)

private fun Any?.paneId(): Long = when (this) {
    is Int -> toLong()
    is Long -> this
    else -> throw LiveError("invalid_reply")
}.takeIf { it >= 0L } ?: throw LiveError("invalid_reply")

internal fun paneUndoReply(ws: WsItem, pane: String, screen: Long, data: JSONObject): PaneMutationResult {
    if (data.opt("screen").paneId() != screen) throw LiveError("stale_pane")
    val revision = data.opt("revision").paneId()
    val required = data.opt("confirmation_required")
    if (data.opt("undone") == true && (required == null || required == false)) return PaneMutationResult()
    if (data.opt("undone") != false || required != true) throw LiveError("invalid_reply")
    val closed = data.optJSONArray("closes_panes") ?: throw LiveError("invalid_reply")
    if (closed.length() == 0) throw LiveError("invalid_reply")
    for (i in 0 until closed.length()) closed.opt(i).paneId()
    return PaneMutationResult(pending = PendingLayoutUndo(pane, screen, revision, closed.length(), ws))
}

private val splitDirections = setOf("left", "right", "up", "down")

private fun WsTab.sameSurface(other: WsTab) =
    surface != null && pane != null && surface == other.surface && pane == other.pane &&
        publicId == other.publicId && panePublicId == other.panePublicId && agentSession == other.agentSession

/** Resolve numeric addresses only from the fresh list on the channel doing the write.
 * A local chat draft has no daemon surface and cannot be a remote mutation target. */
internal class PaneTargets(private val ws: WsItem, rows: List<JSONObject>) {
    private val row = rows.singleOrNull { daemonWorkspace(it)?.sameDaemonRow(ws) == true }
        ?: throw LiveError("stale_workspace")
    private val current = daemonWorkspace(row) ?: throw LiveError("stale_workspace")
    private val screens = row.workspaceEntries("screens")
    private val entries = screens.flatMap { screen ->
        screen.workspaceEntries("panes").filterNot { it.optBoolean("dead") }.map { screen to it }
    }

    fun pane(id: String): Pair<JSONObject, JSONObject> {
        val target = entries.singleOrNull { (_, pane) -> pane.opt("id").paneId().toString() == id }
            ?: throw LiveError("missing_pane")
        val expected = ws.tabs.filter { it.pane == id && it.surface != null }
        val now = current.tabs.filter { it.pane == id }
        if (expected.size != now.size || expected.indices.any { !expected[it].sameSurface(now[it]) }) {
            throw LiveError("stale_pane")
        }
        return target
    }

    fun undoParams(id: String, confirming: PendingLayoutUndo?): JSONObject {
        val screen = pane(id).first
        val params = JSONObject().put("pane", id.toLong())
        if (confirming != null) {
            if (!confirming.workspace.sameDaemonRow(ws) || confirming.pane != id ||
                screen.opt("id").paneId() != confirming.screen) throw LiveError("layout-undo-stale")
            params.put("revision", confirming.revision).put("confirm_close", true)
        } else if (!screen.optBoolean("active")) {
            throw LiveError("layout-undo-stale")
        }
        return params
    }

    fun swapParams(id: String, value: String): JSONObject {
        val screen = pane(id).first
        val params = JSONObject().put("pane", id.toLong())
        if (value in splitDirections) return params.put("dir", value)
        if (id == value || pane(value).first !== screen) throw LiveError("different_pane")
        return params.put("target", value.toLong())
    }

    /** Move only listed tabs, leaving Mac-only slots in place. Closing the
     * whole pane would remove those slots too, so require an exact match. */
    fun wholePane(id: String, closing: Boolean): List<Long> {
        val (screen, target) = pane(id)
        if (entries.size < 2 || (closing && entries.count { it.first === screen } < 2)) {
            throw LiveError("only_pane")
        }
        val visible = current.tabs.filter { it.pane == id }.map {
            it.surface?.toLongOrNull() ?: throw LiveError("stale_tab")
        }
        if (visible.isEmpty()) throw LiveError("stale_tab")
        if (closing) {
            val slots = target.optJSONArray("tabs") ?: throw LiveError("stale_tab")
            if (slots.length() != visible.size || visible.indices.any {
                    slots.optJSONObject(it)?.opt("surface").paneId() != visible[it]
                }) throw LiveError("stale_tab")
        }
        return visible
    }

    /** Resolve both ends of a split again before swapping left or up. The
     * returned surface must belong to a new pane beside the original one. */
    fun openedPane(id: String, surface: String, rows: List<JSONObject>): WsTab {
        val (screen, source) = pane(id)
        val fresh = PaneTargets(ws, rows)
        val (now, original) = fresh.pane(id)
        if (screen.opt("id").paneId() != now.opt("id").paneId() ||
            source.text("resource_id") != original.text("resource_id") ||
            current.tabs.any { it.surface == surface }) throw LiveError("stale_pane")
        val opened = fresh.current.tabs.singleOrNull { it.surface == surface && it.kind == "terminal" }
            ?: throw LiveError("missing_tab")
        val created = opened.pane ?: throw LiveError("missing_pane")
        if (entries.any { it.second.opt("id").paneId().toString() == created } ||
            fresh.entries.singleOrNull { it.second.opt("id").paneId().toString() == created }?.first !== now) {
            throw LiveError("stale_pane")
        }
        return opened
    }

    fun tabMove(action: String, pane: String, value: String, tab: WsTab): Pair<String, JSONObject> {
        val source = tab.pane ?: throw LiveError("missing_pane")
        val before = this.pane(source)
        val destination = this.pane(pane)
        if (before.first !== destination.first || current.tabs.none { it.sameSurface(tab) }) {
            throw LiveError("stale_tab")
        }
        val params = JSONObject().put("surface", tab.surface?.toLong()).put("pane", pane.toLong())
        if (action == "move") {
            if (pane == source) throw LiveError("same_pane")
            // Count all physical slots, including those the mobile app doesn't draw.
            return "move-tab" to params.put("index", destination.second.optJSONArray("tabs")?.length() ?: 0)
        }
        if (pane != source) throw LiveError("stale_tab")
        return when (action) {
            "move-split" -> {
                if ((before.second.optJSONArray("tabs")?.length() ?: 0) < 2) throw LiveError("only_tab")
                val edge = when (value) {
                    "left", "right" -> value
                    "up" -> "top"
                    "down" -> "bottom"
                    else -> throw LiveError("invalid_direction")
                }
                "move-tab-to-split" to params.put("edge", edge)
            }
            "move-column" -> "move-tab-to-column" to params
            "move-dock" -> {
                if (value !in setOf("top", "bottom", "left", "right")) throw LiveError("invalid_direction")
                params.put("width", if (value == "left") .5 else .3)
                "move-tab-to-column" to params.put("dock", JSONObject().put("edge", value).put("mode", "docked"))
            }
            else -> throw LiveError("unsupported_pane_action")
        }
    }
}

/** Moving a pane uses several commands. Re-list on the original channel
 * between writes so a stale tab or a replaced destination cannot be selected.
 * A refused operation leaves earlier moves intact, as on iOS. */
internal suspend fun transferPane(
    ws: WsItem,
    pane: String,
    before: List<JSONObject>,
    rows: suspend () -> List<JSONObject>,
    request: suspend (String, JSONObject) -> JSONObject,
): WsItem {
    val surfaces = PaneTargets(ws, before).wholePane(pane, closing = false)
    val tabs = ws.tabs.filter { it.pane == pane && it.surface != null }
    val first = JSONObject().put("surface", surfaces.first())
    ws.promotedName(tabs.first())?.let { first.put("name", it) }
    val reply = request("move-tab-to-new-workspace", first)
    val number = reply.opt("workspace").paneId()
    val key = reply.text("key") ?: throw LiveError("invalid_reply")
    if (reply.opt("surface").paneId() != surfaces.first() ||
        before.any { it.opt("id").paneId() == number || it.text("key") == key }) {
        throw LiveError("stale_workspace")
    }
    var created: WsItem? = null
    for (index in 1..surfaces.size) {
        val fresh = rows()
        val destination = fresh.singleOrNull { it.opt("id").paneId() == number && it.text("key") == key }
            ?.let { daemonWorkspace(it) } ?: throw LiveError("stale_workspace")
        if (destination.macId != ws.macId || destination.generation != ws.generation ||
            destination.session != ws.session || created?.sameDaemonRow(destination) == false) {
            throw LiveError("stale_workspace")
        }
        if (!destination.tabs.map { it.surface }.toSet().containsAll(tabs.take(index).map { it.surface })) {
            throw LiveError("stale_tab")
        }
        if (index == surfaces.size) return destination
        created = destination
        val remaining = ws.copy(tabs = tabs.drop(index))
        PaneTargets(remaining, fresh).pane(pane)
        val moved = request("move-tab-to-workspace",
            JSONObject().put("surface", surfaces[index]).put("workspace", number))
        if (moved.opt("surface").paneId() != surfaces[index] || moved.opt("workspace").paneId() != number) {
            throw LiveError("stale_tab")
        }
    }
    throw LiveError("stale_workspace")
}

internal class WorkspacePaneDaemon(private val live: LiveSession) {
    suspend fun perform(
        ws: WsItem, action: String, pane: String, value: String = "", tab: WsTab? = null,
        confirming: PendingLayoutUndo? = null,
    ): PaneMutationResult {
        if (ws.offline || ws.isHome) throw LiveError("offline")
        if (confirming != null && action != "undo") throw LiveError("invalid_confirmation")
        return live.withDaemon(ws.macId) { daemon ->
            val rows = daemonRows(daemon, ws.macId)
            val targets = PaneTargets(ws, rows)
            val screen = targets.pane(pane).first
            val params = JSONObject().put("pane", pane.toLong())
            when (action) {
                "zoom" -> daemon.request("zoom-pane", params.put("mode", "toggle"))
                "rename" -> daemon.request("rename-pane", params.put("name", value.trim()))
                "swap" -> daemon.request("swap-pane", targets.swapParams(pane, value))
                "undo" -> {
                    val screenId = screen.opt("id").paneId()
                    val response = daemon.request("undo-layout", targets.undoParams(pane, confirming))
                    return@withDaemon paneUndoReply(ws, pane, screenId, response)
                }
                "close" -> {
                    val surfaces = targets.wholePane(pane, closing = true).toSet()
                    val ended = resolveClosingTerminals(
                        daemon, workspaceSlots(rows), surfaces,
                        WorkspaceListCapabilities.TERMINAL_BY_TAB in daemon.capabilities,
                    )
                    daemon.request("close-pane", params)
                    endWorkspaceTerminals(daemon, ended)
                }
                "split", "new-column" -> {
                    val method = if (action == "new-column") "new-pane-right" else {
                        if (value !in splitDirections) throw LiveError("invalid_direction")
                        params.put("dir", if (value == "left" || value == "right") "right" else "down")
                        "split"
                    }
                    val surface = daemon.request(method, params).opt("surface").paneId().toString()
                    val opened = targets.openedPane(pane, surface, daemonRows(daemon, ws.macId))
                    // The daemon makes a right/down split. Left/up swaps only
                    // the two panes named by this request and its fresh reply.
                    if (action == "split" && (value == "left" || value == "up")) {
                        val created = opened.pane?.toLongOrNull() ?: throw LiveError("missing_pane")
                        daemon.request("swap-pane", JSONObject().put("pane", pane.toLong()).put("target", created))
                    }
                    return@withDaemon PaneMutationResult(opened = opened.id)
                }
                "move", "move-column", "move-dock", "move-split" -> {
                    val (method, fields) = targets.tabMove(action, pane, value, tab ?: throw LiveError("missing_tab"))
                    daemon.request(method, fields)
                }
                "move-pane-to-workspace" -> {
                    val landed = transferPane(ws, pane, rows, { daemonRows(daemon, ws.macId) }) { command, fields ->
                        daemon.request(command, fields)
                    }
                    // iOS places the new workspace directly below its source. The Mac's
                    // default is usually the top, so explicitly move the landed row after
                    // the source using the fresh sidebar order returned after all tab moves.
                    val currentRows = daemonRows(daemon, ws.macId).mapNotNull(::daemonWorkspace)
                    val source = currentRows.singleOrNull { it.sameDaemonRow(ws) }
                        ?: throw LiveError("stale_workspace")
                    val created = currentRows.singleOrNull { it.sameDaemonRow(landed) }
                        ?: throw LiveError("stale_workspace")
                    val order = currentRows.map { it.id }.toMutableList()
                    val index = workspacePlace(order, created.id, source.id, after = true)
                    try {
                        daemon.request("move-workspace", created.address().put("index", index))
                    } catch (error: CancellationException) {
                        throw error
                    } catch (_: Exception) {
                        // The pane move already succeeded. iOS treats this best-effort
                        // sidebar placement as non-fatal when an older Mac refuses it.
                    }
                }
                else -> throw LiveError("unsupported_pane_action")
            }
            PaneMutationResult()
        }
    }
}
