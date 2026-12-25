package dev.cmux.android

import java.util.UUID

/** Demo edits are local to the review account. They use the same stable group
 * identifiers and never open an authenticated Mac channel. */
internal fun WorkspaceSource.editDemoGroup(target: WorkspaceTabTarget, edit: WorkspaceTabEdit): WsItem {
    check(demo && team == target.team)
    val ws = target.workspace
    val tab = target.tab
    val id = tab.groupId
    val members = target.members
    val state = tab.groupState ?: WsTabGroupState(name = tab.group)
    fun update(change: (WsTab) -> WsTab) = ws.copy(tabs = ws.tabs.map {
        if (it.groupId == id && it.pane == tab.pane) change(it) else it
    })
    fun surviving(): WsItem {
        val rest = ws.tabs.filterNot { it in members }
        return ws.copy(tabs = rest, active = ws.active?.takeIf { prev -> rest.any { it.id == prev } } ?: rest.firstOrNull()?.id)
    }
    return when (edit.action) {
        WorkspaceTabOp.Restart -> ws.editTab(tab.copy(shellEnded = false))
        WorkspaceTabOp.Create -> {
            val color = ws.tabs.nextTabGroupColor(tab.pane)
            ws.editTab(tab.copy(groupId = UUID.randomUUID().toString(), groupColor = color,
                group = color.replaceFirstChar { it.uppercase() } + " group", groupState = WsTabGroupState()))
        }
        WorkspaceTabOp.Rename -> update { it.copy(group = edit.value, groupState = state.copy(name = edit.value)) }
        WorkspaceTabOp.Color -> update {
            it.copy(groupColor = edit.value, groupState = state,
                group = state.name ?: (edit.value.replaceFirstChar { letter -> letter.uppercase() } + " group"))
        }
        WorkspaceTabOp.Icon -> update { it.copy(groupIcon = edit.value) }
        WorkspaceTabOp.RemoveIcon -> update { it.copy(groupIcon = null) }
        WorkspaceTabOp.Collapse, WorkspaceTabOp.Expand ->
            update { it.copy(groupState = state.copy(collapsed = edit.action == WorkspaceTabOp.Collapse)) }
        WorkspaceTabOp.NewTab -> {
            val next = WsTab(UUID.randomUUID().toString(), "zsh", "terminal", pane = tab.pane, groupId = id,
                group = tab.group, groupColor = tab.groupColor, groupIcon = tab.groupIcon,
                screenLabel = tab.screenLabel, groupState = state)
            ws.insertingTab(next, members.last().id)
        }
        WorkspaceTabOp.Save -> {
            val saved = UUID.randomUUID().toString()
            val pinned = update { it.copy(groupState = state.copy(savedId = saved)) }
            tabMemory(ws).savedGroups[saved] = pinned.tabs.filter { it.groupId == id }
            pinned
        }
        WorkspaceTabOp.Unsave -> {
            state.savedId?.let { key -> localTabs.values.forEach { it.savedGroups.remove(key) } }
            update { it.copy(groupState = state.copy(savedId = null)) }
        }
        WorkspaceTabOp.Ungroup -> ws.nameTabGroup(tab, null)
        WorkspaceTabOp.Close -> surviving()
        WorkspaceTabOp.Left, WorkspaceTabOp.Right -> {
            val pane = ws.tabs.filter { it.pane == tab.pane }
            val starts = pane.indexOfFirst { it.groupId == id }
            val remaining = pane.filterNot { it.groupId == id }.toMutableList()
            val left = edit.action == WorkspaceTabOp.Left
            val adjacent = remaining.getOrNull(if (left) starts - 1 else starts)
                ?.takeUnless { it.pinned } ?: throw LiveError("group_at_edge")
            val match: (WsTab) -> Boolean = { it == adjacent || adjacent.groupId != null && it.groupId == adjacent.groupId }
            val index = if (left) remaining.indexOfFirst(match) else remaining.indexOfLast(match) + 1
            remaining.addAll(index, members)
            val next = remaining.iterator()
            ws.copy(tabs = ws.tabs.map { if (it.pane == tab.pane) next.next() else it })
        }
        WorkspaceTabOp.Split, WorkspaceTabOp.Column -> {
            val pane = UUID.randomUUID().toString()
            update { it.copy(pane = pane, panePublicId = null) }
        }
        WorkspaceTabOp.Workspace, WorkspaceTabOp.Promote -> {
            val destination = if (edit.action == WorkspaceTabOp.Promote) {
                WsItem(UUID.randomUUID().toString(), tab.group ?: "New Workspace", ws.macId, ws.mac, emptyList(),
                    folder = ws.folder, age = "now")
            } else ws.moveDestinations(rows).singleOrNull { edit.destination?.sameDaemonRow(it) == true }
                ?: throw LiveError("stale_destination")
            val pane = destination.tabs.firstOrNull { it.id == destination.active }?.pane ?: "1"
            val moved = destination.copy(tabs = destination.tabs + members.map {
                it.copy(pane = pane, panePublicId = null, screenLabel = null)
            }, active = members.first().id)
            rows = if (edit.action == WorkspaceTabOp.Promote) rows + moved else rows.map {
                if (it.sameDaemonRow(destination)) moved else it
            }
            surviving()
        }
    }
}

internal fun WorkspaceSource.demoSavedGroups(mac: String): List<AndroidSavedTabGroup> {
    check(demo)
    val open = rows.filter { it.macId == mac }.flatMap { it.tabs }.mapNotNull { it.groupState?.savedId }.toSet()
    return localTabs.filterKeys { it.first == mac }.values.flatMap { memory ->
        memory.savedGroups.mapNotNull { (id, tabs) ->
            val first = tabs.firstOrNull() ?: return@mapNotNull null
            AndroidSavedTabGroup(id, first.group.orEmpty(), first.groupColor ?: "grey",
                tabs.count { it.kind == "terminal" }, tabs.count { it.kind == "browser" }, id in open)
        }
    }
}

internal fun WorkspaceSource.pickDemoGroup(target: SavedGroupTarget, id: String) {
    check(demo && target.team == team)
    val mac = target.workspace.macId
    val saved = localTabs.filterKeys { it.first == mac }.values.singleOrNull { id in it.savedGroups }
        ?: throw LiveError("missing_group")
    if (target.action == SavedGroupAction.Delete) {
        saved.savedGroups.remove(id)
        rows = rows.map { row ->
            if (row.macId != mac) row else row.copy(tabs = row.tabs.map { tab ->
                if (tab.groupState?.savedId == id) tab.copy(groupState = tab.groupState.copy(savedId = null)) else tab
            })
        }
    } else {
        if (demoSavedGroups(mac).any { it.id == id && it.isOpen }) throw LiveError("already_open")
        val source = target.workspace.requireMoveSource(target.tab, rows)
        val group = UUID.randomUUID().toString()
        val opened = saved.savedGroups.getValue(id).map {
            it.copy(id = UUID.randomUUID().toString(), groupId = group, pane = target.tab.pane)
        }
        rows = rows.map { row -> if (row == source) row.copy(tabs = row.tabs + opened) else row }
    }
}
