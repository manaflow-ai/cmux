package dev.cmux.android

import org.json.JSONObject

/** A raw daemon screen. Screens are intentionally keyed by the Mac's numeric
 * identity because screen names are user-editable and not unique. */
internal data class AndroidWorkspaceScreen(
    val id: Long,
    val name: String?,
    val active: Boolean,
    val activePane: Long?,
    val tabSurfaces: List<Long>,
)

private fun JSONObject.screenNumber(key: String): Long? = when (val raw = opt(key)) {
    is Int -> raw.toLong()
    is Long -> raw
    else -> null
}?.takeIf { it >= 0 }

internal fun workspaceScreens(row: JSONObject): List<AndroidWorkspaceScreen> =
    row.workspaceEntries("screens").mapNotNull { screen ->
        val id = screen.screenNumber("id") ?: return@mapNotNull null
        val panes = screen.workspaceEntries("panes").filterNot { it.optBoolean("dead") }
        val paneIds = panes.mapNotNull { it.screenNumber("id") }
        val active = screen.screenNumber("active_pane") ?: paneIds.firstOrNull()
        AndroidWorkspaceScreen(
            id = id,
            name = screen.text("name")?.trim()?.takeIf { it.isNotEmpty() },
            active = screen.optBoolean("active"),
            activePane = paneIds.singleOrNull { it == active },
            tabSurfaces = panes.flatMap { pane ->
                pane.workspaceEntries("tabs").mapNotNull { it.screenNumber("surface") }
            },
        )
    }

private fun List<JSONObject>.workspaceRow(ws: WsItem): JSONObject =
    mapNotNull { row -> daemonWorkspace(row)?.takeIf { it.sameDaemonRow(ws) }?.let { row } }
        .singleOrNull() ?: throw LiveError("stale_workspace")

/** Read the current screen list on the same authenticated daemon lane used by
 * screen mutations. */
internal suspend fun LiveSession.workspaceScreenRecords(ws: WsItem): List<AndroidWorkspaceScreen> =
    withDaemon(ws.macId) { daemon -> workspaceScreens(daemonRows(daemon, ws.macId).workspaceRow(ws)) }

/** Select a screen by focusing one of its panes. This is the same operation as
 * iOS `selectScreen`, and never guesses from the screen's display name. */
internal suspend fun LiveSession.selectWorkspaceScreen(ws: WsItem, screenId: Long) {
    if (ws.offline || ws.isHome || screenId < 0) throw LiveError("offline")
    withDaemon(ws.macId) { daemon ->
        val rows = daemonRows(daemon, ws.macId)
        val screen = workspaceScreens(rows.workspaceRow(ws)).singleOrNull { it.id == screenId }
            ?: throw LiveError("missing_screen")
        if (screen.active) return@withDaemon
        val pane = screen.activePane ?: throw LiveError("missing_pane")
        val owner = PaneTargets(ws, rows).pane(pane.toString()).first
        if (owner.screenNumber("id") != screenId) throw LiveError("stale_pane")
        daemon.request("focus-pane", JSONObject().put("pane", pane))
    }
}

/** Open a new login-shell screen in the workspace. The Mac chooses the folder
 * and shell. The tab is already created. Never submit the refreshed workspace
 * as an edit, which would turn a completed write into a second tab creation. */
internal suspend fun LiveSession.newWorkspaceScreen(ws: WsItem): WsTab {
    if (ws.offline || ws.isHome) throw LiveError("offline")
    return withDaemon(ws.macId) { daemon ->
        val before = daemonRows(daemon, ws.macId).workspaceRow(ws)
        val workspace = before.screenNumber("id") ?: throw LiveError("missing_workspace")
        val reply = daemon.request("new-screen", JSONObject().put("workspace", workspace))
        val surface = reply.screenNumber("surface") ?: throw LiveError("invalid_reply")
        val after = daemonRows(daemon, ws.macId).workspaceRow(ws)
        newlyListedScreenTab(before, after, surface)
    }
}

internal fun newlyListedScreenTab(before: JSONObject, after: JSONObject, surface: Long): WsTab {
    val original = daemonWorkspace(before) ?: throw LiveError("stale_workspace")
    val current = daemonWorkspace(after)?.takeIf { it.sameDaemonRow(original) } ?: throw LiveError("stale_workspace")
    val existing = workspaceScreens(before)
    val added = workspaceScreens(after).singleOrNull { surface in it.tabSurfaces } ?: throw LiveError("missing_screen")
    if (existing.any { it.id == added.id || surface in it.tabSurfaces }) throw LiveError("stale_tab")
    return current.tabs.singleOrNull { it.surface == surface.toString() && it.kind == "terminal" }
        ?: throw LiveError("missing_tab")
}

internal suspend fun LiveSession.renameWorkspaceScreen(ws: WsItem, screenId: Long, name: String) {
    if (ws.offline || ws.isHome || screenId < 0) throw LiveError("offline")
    val clean = name.trim()
    if (clean.isEmpty() || clean.length > 160 || clean.any { it.isISOControl() }) throw LiveError("invalid_name")
    withDaemon(ws.macId) { daemon ->
        val row = daemonRows(daemon, ws.macId).workspaceRow(ws)
        workspaceScreens(row).singleOrNull { it.id == screenId } ?: throw LiveError("missing_screen")
        daemon.request("rename-screen", JSONObject().put("screen", screenId).put("name", clean))
    }
}

internal suspend fun LiveSession.closeWorkspaceScreen(ws: WsItem, screenId: Long) {
    if (ws.offline || ws.isHome || screenId < 0) throw LiveError("offline")
    withDaemon(ws.macId) { daemon ->
        val row = daemonRows(daemon, ws.macId).workspaceRow(ws)
        val screens = workspaceScreens(row)
        if (screens.size <= 1) throw LiveError("only_screen")
        screens.singleOrNull { it.id == screenId } ?: throw LiveError("missing_screen")
        daemon.request("close-screen", JSONObject().put("screen", screenId).put("end_terminals", true))
    }
}

internal data class AndroidSavedTabGroup(
    val id: String,
    val name: String,
    val color: String,
    val terminals: Int,
    val browsers: Int,
    val isOpen: Boolean,
) {
    val displayName: String get() = name.ifBlank {
        val label = if (color.startsWith("#")) "Tab" else color.replaceFirstChar { it.uppercase() }
        "$label group"
    }
    val summary: String get() = buildList {
        if (terminals > 0) add(if (terminals == 1) "1 terminal" else "$terminals terminals")
        if (browsers > 0) add(if (browsers == 1) "1 browser tab" else "$browsers browser tabs")
    }.joinToString(", ").ifEmpty { "No tabs" }
}

/** Parse the two daemon replies used by iOS Reopen/Delete Saved Tab Group.
 * Accepts both resource-wrapped and bare data objects. */
internal fun parseSavedTabGroups(savedReply: JSONObject, openReply: JSONObject): List<AndroidSavedTabGroup> {
    fun data(reply: JSONObject): JSONObject = reply.optJSONObject("data") ?: reply
    val linked = openReply.let(::data).optJSONArray("groups")?.let { groups ->
        (0 until groups.length()).mapNotNull { groups.optJSONObject(it)?.text("saved_id") }.toSet()
    }.orEmpty()
    val saved = data(savedReply).optJSONArray("saved_groups") ?: return emptyList()
    return (0 until saved.length()).mapNotNull { index ->
        val record = saved.optJSONObject(index) ?: return@mapNotNull null
        val id = record.text("id")?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
        val members = record.optJSONArray("members")
        var terminals = 0
        var browsers = 0
        if (members != null) for (i in 0 until members.length()) when (members.optJSONObject(i)?.text("kind")) {
            "terminal" -> terminals++
            "browser" -> browsers++
        }
        AndroidSavedTabGroup(id, record.text("name").orEmpty(), record.text("color") ?: "grey",
            terminals, browsers, id in linked)
    }
}

internal enum class SavedGroupAction(val tag: String, val title: String) {
    Reopen("reopen", "Reopen Saved Tab Group"),
    Delete("delete", "Delete Saved Tab Group");

    val menuTitle get() = "$title…"
    fun enabled(group: AndroidSavedTabGroup) = this == Delete || !group.isOpen
}

internal data class SavedGroupTarget(
    val action: SavedGroupAction, val workspace: WsItem, val tab: WsTab, val team: String,
)

private suspend fun LiveDaemon.readSavedGroups(): List<AndroidSavedTabGroup> {
    val saved = request("list-saved-tab-groups")
    val open = request("list-tab-groups")
    // An unreadable list is neither an empty chooser nor permission to reopen.
    if (saved.optJSONArray("saved_groups") == null || open.optJSONArray("groups") == null) {
        throw LiveError("invalid_reply")
    }
    val groups = parseSavedTabGroups(saved, open)
    if (groups.distinctBy { it.id }.size != groups.size) throw LiveError("invalid_reply")
    return groups
}

internal suspend fun LiveSession.savedWorkspaceTabGroups(team: String, macId: String): List<AndroidSavedTabGroup> {
    requireWorkspaceTabLink(team, macId)
    return withDaemon(macId) { it.readSavedGroups().also { requireWorkspaceTabLink(team, macId) } }
}

/** The chooser may have stayed open over a Mac reconnect, pane move or deletion.
 * Only the daemon which supplied these fresh addresses may receive the write. */
internal fun SavedGroupTarget.request(
    savedId: String,
    listed: List<AndroidSavedTabGroup>,
    rows: List<JSONObject>,
): Pair<String, JSONObject> {
    if (workspace.offline || workspace.isHome) throw LiveError("offline")
    val group = listed.singleOrNull { it.id == savedId && it.id.isNotBlank() } ?: throw LiveError("missing_group")
    if (!action.enabled(group)) throw LiveError("already_open")
    val params = JSONObject().put("saved", savedId)
    if (action == SavedGroupAction.Delete) return "delete-saved-tab-group" to params
    if (tab.surface == null || workspace.tabs.singleOrNull { it.id == tab.id } != tab) throw LiveError("stale_tab")
    val pane = tab.pane ?: throw LiveError("missing_pane")
    val target = PaneTargets(workspace, rows).pane(pane).second
    return "reopen-saved-tab-group" to params.put("pane", target.getLong("id"))
}

internal suspend fun LiveSession.applySavedWorkspaceTabGroup(target: SavedGroupTarget, savedId: String) {
    val macId = target.workspace.macId
    requireWorkspaceTabLink(target.team, macId)
    withDaemon(macId) { daemon ->
        val listed = daemon.readSavedGroups()
        val rows = if (target.action == SavedGroupAction.Reopen) daemonRows(daemon, macId) else emptyList()
        val (method, params) = target.request(savedId, listed, rows)
        requireWorkspaceTabLink(target.team, macId)
        daemon.request(method, params)
    }
}
