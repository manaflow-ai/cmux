package dev.cmux.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject

internal data class WsTabGroupState(
    val name: String? = null,
    val savedId: String? = null,
    val collapsed: Boolean = false,
    val moves: TabGroupMoves? = null,
)

internal data class TabGroupMoves(val left: Int?, val right: Int?)

/** A group moves over the entire neighbouring run, including slots the phone
 * doesn't render. The Mac indexes the remaining slots after removing the group.
 * Scan the pane once even when every other slot is its own group. */
internal fun tabGroupMoves(slots: List<JSONObject>): Map<String, TabGroupMoves> {
    val result = mutableMapOf<String, TabGroupMoves>()
    var start = 0
    var previous = 0
    while (start < slots.size) {
        val name = slots[start].text("group")
        var after = start + 1
        if (name != null) {
            while (after < slots.size && slots[after].text("group") == name) after++
            val left = previous.takeIf { start > 0 && slots[start - 1].opt("pinned") != true }
            val right = if (after == slots.size) null else {
                val next = slots[after].text("group")
                var end = after + 1
                if (next != null) while (end < slots.size && slots[end].text("group") == next) end++
                start + end - after
            }
            // Non-contiguous membership cannot identify a single draggable group.
            result[name] = if (name in result) TabGroupMoves(null, null) else TabGroupMoves(left, right)
        }
        previous = start
        start = after
    }
    return result
}

internal enum class WorkspaceTabOp(val title: String) {
    Restart("Restart Shell Here"),
    Create("New Tab Group"),
    Rename("Rename Tab Group…"),
    Color("Set Tab Group Color…"),
    Icon("Set Tab Group Icon…"),
    RemoveIcon("Remove Tab Group Icon"),
    Collapse("Collapse Tab Group"),
    Expand("Expand Tab Group"),
    NewTab("New Tab in Group"),
    Left("Move Tab Group Left"),
    Right("Move Tab Group Right"),
    Split("Move Tab Group to New Split"),
    Column("Move Tab Group to New Column"),
    Workspace("Move Tab Group to Workspace…"),
    Promote("Move Tab Group to New Workspace"),
    Save("Pin Group"),
    Unsave("Unpin Group"),
    Ungroup("Ungroup Tabs"),
    Close("Close Tab Group"),
}

internal data class WorkspaceTabEdit(
    val action: WorkspaceTabOp,
    val value: String = "",
    val destination: WsItem? = null,
)

internal data class WorkspaceTabTarget(val team: String, val workspace: WsItem, val tab: WsTab) {
    val members get() = workspace.tabs.filter { tab.groupId != null && it.groupId == tab.groupId && it.pane == tab.pane }
}

internal fun List<WsTab>.nextTabGroupColor(pane: String?): String {
    val used = filter { it.pane == pane }.mapNotNull { it.groupColor }.toSet()
    return listOf("red", "green", "yellow", "purple", "cyan", "orange", "pink").firstOrNull { it !in used } ?: "grey"
}

private fun JSONObject.addressNumber(key: String): Long = when (val value = opt(key)) {
    is Long -> value
    is Int -> value.toLong()
    else -> throw LiveError("invalid_reply")
}.takeIf { it >= 0 } ?: throw LiveError("invalid_reply")

private fun JSONObject.chatDocks(): Set<Long> = buildSet {
    fun collect(tree: JSONObject?, depth: Int = 0) {
        if (tree == null) return
        if (depth > 64) throw LiveError("invalid_layout")
        when (tree.text("type")) {
            "leaf" -> add(tree.addressNumber("pane"))
            "split" -> {
                collect(tree.optJSONObject("a"), depth + 1)
                collect(tree.optJSONObject("b"), depth + 1)
            }
            "stack" -> {
                val ids = tree.optJSONArray("panes") ?: throw LiveError("invalid_layout")
                for (i in 0 until ids.length()) add(ids.getLong(i))
            }
            else -> throw LiveError("invalid_layout")
        }
    }
    for (column in workspaceEntries("columns")) {
        if (column.optJSONObject("dock")?.text("role") != "agent_chat") continue
        collect(column.optJSONObject("layout"))
        column.workspaceEntries("rows").forEach { collect(it.optJSONObject("layout")) }
    }
}

private fun WorkspaceTabTarget.destinationPane(destination: WsItem?, rows: List<JSONObject>): JSONObject {
    if (destination == null || destination.offline || destination.isHome || destination.id == workspace.id ||
        destination.macId != workspace.macId) throw LiveError("stale_destination")
    val row = rows.singleOrNull { daemonWorkspace(it)?.sameDaemonRow(destination) == true }
        ?: throw LiveError("stale_destination")
    val screen = row.workspaceEntries("screens").firstOrNull() ?: throw LiveError("missing_destination")
    val docks = screen.chatDocks()
    val panes = screen.workspaceEntries("panes").filter { !it.optBoolean("dead") && it.addressNumber("id") !in docks }
    val preferred = if (screen.isNull("active_pane")) null else screen.addressNumber("active_pane")
    return panes.firstOrNull { it.addressNumber("id") == preferred } ?: panes.firstOrNull()
        ?: throw LiveError("missing_destination")
}

/** Resolve every address from a fresh list on the actual write channel, while
 * keeping the tab, group and workspace identities the person originally saw. */
internal fun WorkspaceTabTarget.command(edit: WorkspaceTabEdit, rows: List<JSONObject>): Pair<String, JSONObject> {
    if (workspace.offline || workspace.isHome) throw LiveError("offline")
    if (tab.surface == null || workspace.tabs.singleOrNull { it.id == tab.id } != tab) throw LiveError("stale_tab")
    val paneId = tab.pane ?: throw LiveError("missing_pane")
    val (screen, pane) = PaneTargets(workspace, rows).pane(paneId)
    val source = pane.addressNumber("id")
    val slots = pane.workspaceEntries("tabs")
    val record = slots.singleOrNull { !it.isNull("surface") && it.addressNumber("surface").toString() == tab.surface }
        ?: throw LiveError("stale_tab")
    val surface = record.addressNumber("surface")
    if (record.text("group") != tab.groupId || record.text("terminal_incarnation") != tab.terminalIncarnation) {
        throw LiveError("stale_tab")
    }
    val action = edit.action
    if (action == WorkspaceTabOp.Restart) {
        if (!tab.shellEnded || tab.kind != "terminal" || record.text("kind") != "pty" ||
            record.opt("dead") != true || record.optJSONObject("relaunch")?.opt("on_show") == true) {
            throw LiveError("shell_changed")
        }
        return "restart-tab" to JSONObject().put("surface", surface)
    }
    if (action == WorkspaceTabOp.Create) {
        if (tab.groupId != null || tab.pinned || record.opt("pinned") == true) throw LiveError("stale_tab")
        return "create-tab-group" to JSONObject().put("surfaces", JSONArray().put(surface))
            .put("color", workspace.tabs.nextTabGroupColor(paneId))
    }
    val id = tab.groupId ?: throw LiveError("missing_group")
    val group = pane.workspaceEntries("tab_groups").singleOrNull { it.text("id") == id }
        ?: throw LiveError("missing_group")
    val current = slots.filter { it.text("group") == id }
    val expected = members
    if (current.size != expected.size) throw LiveError("stale_group")
    for ((index, member) in expected.withIndex()) {
        val fresh = current[index]
        if (fresh.addressNumber("surface").toString() != member.surface ||
            fresh.text("terminal_incarnation") != member.terminalIncarnation) throw LiveError("stale_group")
        if (action == WorkspaceTabOp.Close && member.kind == "terminal") {
            val running = !fresh.optBoolean("dead") && fresh.text("agent_state") in setOf("working", "blocked")
            if (running && member.runningAgent == null) throw LiveError("stale_group")
        }
    }
    if (group.text("saved_id") != tab.groupState?.savedId) throw LiveError("stale_group")
    val params = JSONObject().put("group", id)
    return when (action) {
        WorkspaceTabOp.Restart, WorkspaceTabOp.Create -> error("handled above")
        WorkspaceTabOp.Close -> "close-tab-group" to params
        WorkspaceTabOp.Save, WorkspaceTabOp.Unsave -> {
            val save = action == WorkspaceTabOp.Save
            if (save != (group.text("saved_id") == null)) throw LiveError("stale_group")
            (if (save) "save-tab-group" else "unsave-tab-group") to params
        }
        WorkspaceTabOp.Left, WorkspaceTabOp.Right -> {
            val moves = tabGroupMoves(slots)[id]
            val index = if (action == WorkspaceTabOp.Left) moves?.left else moves?.right
            if (index == null) throw LiveError("group_at_edge")
            "move-tab-group" to params.put("pane", source).put("index", index)
        }
        WorkspaceTabOp.Split -> {
            if (source in screen.chatDocks()) throw LiveError("chat_dock")
            if (edit.value !in listOf("right", "left", "top", "bottom")) throw LiveError("invalid_direction")
            "move-tab-group-to-split" to params.put("pane", source).put("edge", edit.value)
        }
        WorkspaceTabOp.Column -> "move-tab-group-to-column" to params.put("pane", source)
        WorkspaceTabOp.Promote -> "move-tab-group-to-new-workspace" to params
        WorkspaceTabOp.Workspace -> {
            val into = destinationPane(edit.destination, rows)
            "move-tab-group" to params.put("pane", into.addressNumber("id"))
                .put("index", into.optJSONArray("tabs")?.length() ?: 0)
        }
        WorkspaceTabOp.Ungroup -> "ungroup-tab-group" to params
        WorkspaceTabOp.NewTab -> "new-tab" to JSONObject().put("pane", source)
        WorkspaceTabOp.Rename -> {
            if (edit.value.isBlank()) throw LiveError("invalid_name")
            "update-tab-group" to params.put("name", edit.value)
        }
        WorkspaceTabOp.Color -> {
            if (edit.value !in wsSwatches) throw LiveError("invalid_color")
            "update-tab-group" to params.put("color", edit.value)
        }
        WorkspaceTabOp.Icon -> "update-tab-group" to params.put("icon", edit.value)
        WorkspaceTabOp.RemoveIcon -> "update-tab-group" to params.put("icon", JSONObject.NULL)
        WorkspaceTabOp.Collapse, WorkspaceTabOp.Expand ->
            "update-tab-group" to params.put("collapsed", action == WorkspaceTabOp.Collapse)
    }
}

/** Bind each operation, including the second step of New Tab in Group, to
 * the original team, account lease and Mac. Never retry an uncertain write. */
internal fun LiveSession.requireWorkspaceTabLink(team: String, mac: String) {
    if (!linkedForFeed(team, mac) || status.value[mac] != LiveStatus.CONNECTED) throw LiveError("offline")
}

internal suspend fun WorkspaceTabTarget.send(
    edit: WorkspaceTabEdit,
    rows: suspend () -> List<JSONObject>,
    current: () -> Unit,
    request: suspend (String, JSONObject) -> JSONObject,
    resolving: suspend (Map<Long, WorkspaceSlot>, Set<Long>) -> Map<String, String?> = { _, _ -> emptyMap() },
    end: suspend (Map<String, String?>) -> Unit = {},
): String? {
    suspend fun write(method: String, fields: JSONObject): JSONObject {
        currentCoroutineContext().ensureActive()
        current()
        return request(method, fields)
    }
    current()
    val before = rows()
    val (method, fields) = command(edit, before)
    val ended = if (edit.action == WorkspaceTabOp.Close) {
        val closed = members.mapTo(mutableSetOf()) { it.surface?.toLongOrNull() ?: throw LiveError("stale_tab") }
        val slots = workspaceSlots(before)
        val terminals = resolving(slots, closed)
        // A slim row can require a round-trip to look up terminal identity.
        if (closed.any { slots[it]?.record?.let { tab -> tab.text("kind") == "pty" && tab.text("terminal_id") == null } == true }) {
            current()
            command(edit, rows())
        }
        terminals
    } else emptyMap()
    val reply = write(method, fields)
    if (ended.isNotEmpty()) {
        current()
        end(ended)
    }
    if (edit.action != WorkspaceTabOp.NewTab) return null
    val created = reply.addressNumber("surface")
    if (workspaceSlots(before).containsKey(created)) throw LiveError("stale_tab")
    current()
    val fresh = rows()
    val now = fresh.mapNotNull { daemonWorkspace(it) }.singleOrNull { it.sameDaemonRow(workspace) }
        ?: throw LiveError("stale_workspace")
    val newTab = now.tabs.singleOrNull {
        it.surface == created.toString() && it.kind == "terminal" && it.pane == tab.pane &&
            it.panePublicId == tab.panePublicId && (it.groupId == null || it.groupId == tab.groupId)
    } ?: throw LiveError("missing_tab")
    val existing = now.tabs.filter { it.groupId == tab.groupId && it != newTab }
    if (existing.map { it.surface to it.publicId } != members.map { it.surface to it.publicId } ||
        existing.any { it.pane != tab.pane }) throw LiveError("stale_group")
    if (newTab.groupId == null) {
        write("add-tabs-to-tab-group", JSONObject().put("group", tab.groupId).put("surfaces", JSONArray().put(created)))
    }
    return newTab.id
}

internal suspend fun LiveSession.editWorkspaceTab(target: WorkspaceTabTarget, edit: WorkspaceTabEdit): String? {
    val mac = target.workspace.macId
    requireWorkspaceTabLink(target.team, mac)
    return withDaemon(mac) { daemon ->
        target.send(edit,
            rows = { daemonRows(daemon, mac) },
            current = { requireWorkspaceTabLink(target.team, mac) },
            request = { method, fields -> daemon.request(method, fields) },
            resolving = { slots, closed -> resolveClosingTerminals(daemon, slots, closed,
                WorkspaceListCapabilities.TERMINAL_BY_TAB in daemon.capabilities) },
            end = { terminals ->
                for ((id, incarnation) in terminals) {
                    requireWorkspaceTabLink(target.team, mac)
                    endWorkspaceTerminals(daemon, mapOf(id to incarnation))
                }
            },
        )
    }
}

/** The close question uses a process name, never a title, path or argv. */
internal fun tabGroupProgram(reply: JSONObject): String? =
    feedProgram(reply.text("foreground_executable"))?.substringAfterLast('/')?.removePrefix("-")
        ?.takeIf { it.isNotBlank() && it.none(Char::isISOControl) }

internal suspend fun LiveSession.tabGroupPrograms(target: WorkspaceTabTarget): List<String> {
    val mac = target.workspace.macId
    val terminals = target.members.filter { it.kind == "terminal" && !it.shellEnded }
    if (terminals.isEmpty()) return emptyList()
    requireWorkspaceTabLink(target.team, mac)
    return withDaemon(mac) { daemon ->
        target.command(WorkspaceTabEdit(WorkspaceTabOp.Close), daemonRows(daemon, mac))
        requireWorkspaceTabLink(target.team, mac)
        coroutineScope {
            terminals.map { tab ->
                async {
                    try {
                        withTimeoutOrNull(1_000) {
                            tabGroupProgram(daemon.request("process-info", JSONObject().put("surface", tab.surface?.toLong())))
                        }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: LiveError) {
                        // As on iOS, an older host with no process-info leaves this terminal idle.
                        null
                    }
                }
            }.awaitAll().filterNotNull().distinct().sorted()
        }
    }
}

internal fun WorkspaceTabOp.failure(error: Exception): String {
    if (error is CancellationException) throw error
    return when ((error as? LiveError)?.code) {
        "offline", "unpaired" -> "Reconnect to this Mac to change its tabs."
        "stale_workspace", "stale_pane", "stale_tab", "stale_group", "missing_group", "missing_pane" ->
            "These tabs changed on the Mac. Check the group and try again."
        "group_at_edge" -> "The group is already at the edge."
        "chat_dock" -> "The agent chat can't be split."
        "missing_destination" -> "This workspace has no pane to move the group into."
        "stale_destination" -> "That workspace is no longer on this Mac."
        "shell_changed" -> "The shell has already changed on this Mac."
        "closed", "reply_timeout" -> "The Mac didn’t confirm the change. Check Tabs before trying again."
        else -> when (this) {
            WorkspaceTabOp.Restart -> "Couldn’t restart the shell."
            WorkspaceTabOp.NewTab -> "Couldn’t confirm the new tab. Check Tabs before trying again."
            else -> "Couldn’t change the tab group on this Mac."
        }
    }
}
