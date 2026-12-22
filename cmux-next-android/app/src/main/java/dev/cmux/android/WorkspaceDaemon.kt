package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/** Bind addresses to the same daemon generation, even for the legacy numeric keys. */
internal fun WsItem.sameDaemonRow(other: WsItem): Boolean =
    !isHome && !other.isHome && macId == other.macId && id == other.id &&
        generation == other.generation && session == other.session && publicId == other.publicId && legacyId == other.legacyId

private class WorkspaceSnapshot(val raw: List<JSONObject>, val sidebar: WorkspaceSidebar) {
    val rows = raw.mapNotNull { daemonWorkspace(it)?.let(sidebar::decorate) }
    val session = sidebar.session
    private val byKey = rows.associateBy { it.id }.also {
        if (it.size != rows.size) throw LiveError("stale_workspace")
    }

    fun current(old: WsItem): WsItem =
        byKey[old.id]?.takeIf { it.sameDaemonRow(old) } ?: throw LiveError("stale_workspace")

    fun number(row: WsItem): Long = raw.single {
        (it.text("key") ?: "w${it.getLong("id")}") == row.id
    }.getLong("id")
}

internal suspend fun daemonRows(daemon: LiveDaemon, macId: String): List<JSONObject> {
    val capabilities = daemon.request("identify").optJSONArray("capabilities")
    val features = buildSet {
        if (capabilities != null) for (i in 0 until capabilities.length()) add(capabilities.optString(i))
    }
    return LiveTree(macId, features).refresh { daemon.request("list-workspaces", it) }
}

internal suspend fun listDaemonWorkspaces(daemon: LiveDaemon, macId: String): List<WsItem> =
    daemonRows(daemon, macId).mapNotNull { daemonWorkspace(it) }

internal class WorkspaceDaemon(private val live: LiveSession) {
    // List parsing runs serially on the provider's background coroutine. Index each
    // immutable sidebar reply once rather than scanning the whole document for every row.
    private val documents = mutableMapOf<String, WorkspaceSidebar>()

    fun parse(row: JSONObject): WsItem? {
        val data = daemonWorkspace(row) ?: return null
        val doc = live.sidebar.value[data.macId]
        val personal = live.personal.value[data.macId]
        val layout = live.sidebarLayouts.value[data.macId]
        if (doc == null && personal == null && layout == null) return data
        val previous = documents[data.macId]
        val index = if (previous != null && previous.document === doc && previous.personal === personal &&
            previous.layout === layout &&
            previous.session == data.session && previous.generation == data.generation) previous
        else WorkspaceSidebar(doc, personal, data.session, layout, data.generation).also { documents[data.macId] = it }
        return index.decorate(data)
    }

    private suspend fun snapshot(daemon: LiveDaemon, mac: String): WorkspaceSnapshot {
        val raw = daemonRows(daemon, mac)
        val sidebar = if (mac in live.sidebar.value || mac in live.sidebarLayouts.value) {
            try { daemon.resource("sidebar.get") } catch (_: LiveError) { null }
        } else null
        val doc = sidebar?.takeIf { it.isSidebarDocument() }
        val layout = if (doc == null && mac in live.sidebarLayouts.value) {
            (try { daemon.resource("sidebar_layout.get") } catch (_: LiveError) { null })
                ?.takeIf { it.isSidebarLayout() }
        } else null
        val personal = if (mac in live.personal.value) daemon.request("list-personal") else null
        return WorkspaceSnapshot(raw, WorkspaceSidebar(
            doc, personal, raw.firstOrNull()?.text("registry_id"), layout, raw.firstOrNull()?.text("generation"),
        ))
    }

    suspend fun details(ws: WsItem): WsItem = live.withDaemon(ws.macId) { daemon ->
        snapshot(daemon, ws.macId).current(ws).copy(mac = ws.mac)
    }

    suspend fun update(old: WsItem, next: WsItem): String? {
        if (!old.sameDaemonRow(next)) throw LiveError("stale_workspace")
        if (old.tabs == next.tabs) return null
        return live.withDaemon(old.macId) { daemon ->
            val raw = daemonRows(daemon, old.macId)
            val current = raw.mapNotNull { daemonWorkspace(it) }.singleOrNull { it.sameDaemonRow(old) }
                ?: throw LiveError("stale_workspace")
            // A tab in the same position may now be a different terminal.
            if (current.tabs.map { it.surface to it.publicId } != old.tabs.map { it.surface to it.publicId }) {
                throw LiveError("stale_tab")
            }
            updateWorkspaceTabs(daemon, old, next, raw)
        }
    }

    /** Mutations stay on the channel which supplied their target. Only a keyed
     * agent workspace can replay a lost answer on a replacement channel. */
    suspend fun perform(
        action: String,
        ws: WsItem?,
        value: String = "",
        macId: String? = ws?.macId,
        group: String? = null,
        groupId: String? = null,
        creationKey: String? = null,
        confirmed: List<WsItem>? = null,
        onClosed: (WsItem) -> Unit = {},
    ): String? {
        val mac = macId ?: throw LiveError("unpaired")
        if (ws != null && (ws.macId != mac || ws.offline || ws.isHome)) throw LiveError("offline")
        if (action == "unread" || action == "read") {
            val row = ws ?: throw LiveError("missing_workspace")
            markWorkspaceRead(live, row, action == "unread")
            return null
        }
        val kind = when (action) {
            "create" -> value.ifBlank { "terminal" }
            "directory" -> "terminal"
            "agent-directory", "agent-harness", "agent-session" -> "agent"
            else -> null
        }
        if (kind != null) {
            val folder = when (action) {
                "directory" -> value
                "agent-directory" -> if (value == "~" || value.startsWith("~/")) {
                    agentWorkspaceDirectory(value, live.workspaceHome(mac)).orEmpty()
                } else value
                else -> ""
            }
            val harness = value.takeIf { action == "agent-harness" }
            return createWithRecovery(kind == "agent", creationKey) { key ->
                live.withDaemon(mac) { daemon ->
                    if (action == "agent-session") createSessionWorkspace(live, daemon, mac, value, key)
                    else createWorkspace(daemon, mac, kind, folder, harness = harness, creationKey = key)
                }
            }.id
        }
        return live.withDaemon(mac) { daemon ->
            val cached = confirmed?.filter { it.macId == mac && !it.isHome }
                ?: live.workspaces.value.filter { it.text("macId") == mac }.mapNotNull(::parse)
            val state = snapshot(daemon, mac)
            val subject = ws?.let(state::current)
            val edits = WorkspaceEdits(daemon, mac, state, cached, onClosed)
            if (action.startsWith("group-")) {
                return@withDaemon edits.group(action, subject, value, group, groupId)
            }
            if (action == "clear-colors") {
                edits.clearColors()
                return@withDaemon null
            }
            val row = subject ?: throw LiveError("missing_workspace")
            when (action) {
                "rename" -> daemon.request("rename-workspace", row.address().put("name", value))
                "close" -> edits.close(row)
                "clear-name" -> edits.metadata(row, "title", JSONObject.NULL)
                "icon" -> edits.metadata(row, "icon", value.takeIf { it.isNotBlank() } ?: JSONObject.NULL)
                "color" -> edits.metadata(row, "color", workspacePalette(value) ?: JSONObject.NULL)
                "pin", "unpin" -> edits.pin(row, action == "pin")
                "archive", "unarchive" -> edits.archive(row, action == "archive" && ws?.archived != true)
                "move" -> edits.move(row, value)
                "sort" -> edits.sort(value)
                "merge" -> edits.merge(row, value)
                "bulk" -> edits.bulk(row, value)
                "duplicate", "duplicate-terminals" ->
                    return@withDaemon createWorkspace(daemon, mac, action, duplicate = row).id
                "placement" -> {
                    val created = createWorkspace(daemon, mac, "terminal")
                    val initial = snapshot(daemon, mac)
                    val first = WorkspaceEdits(daemon, mac, initial, cached)
                    val changed = first.preparePlacement(created, row, value)
                    val after = if (changed) snapshot(daemon, mac) else initial
                    WorkspaceEdits(daemon, mac, after, cached).finishPlacement(created, row, value)
                    return@withDaemon created.id
                }
                else -> throw LiveError("unsupported_workspace_action")
            }
            null
        }
    }
}

// A daemon key may itself be "w17". Only a keyless row from an older
// daemon is addressed by its numeric id.
internal fun WsItem.address(): JSONObject =
    if (legacyId != null) JSONObject().put("workspace", legacyId) else JSONObject().put("key", id)

private class WorkspaceEdits(
    val daemon: LiveDaemon,
    val mac: String,
    val state: WorkspaceSnapshot,
    val cached: List<WsItem>,
    private val onClosed: (WsItem) -> Unit = {},
) {
    private val personalOrder = state.sidebar.personalOrder.toMutableList()
    private val daemonOrder = state.rows.map { it.id }.toMutableList()
    private val visible = cached.associateBy { it.id }

    private suspend fun write(operation: String, fields: JSONObject) =
        daemon.resource(operation, fields, "android-${UUID.randomUUID()}")

    suspend fun close(row: WsItem) {
        daemon.request("close-workspace", row.address())
        onClosed(row)
    }

    suspend fun metadata(row: WsItem, key: String, value: Any) {
        daemon.request("set-workspace-metadata", row.address().put(key, value))
    }

    suspend fun clearColors() {
        val colored = cached.filter { it.color != null }.map(state::current)
        val groups = cached.mapNotNull { it.groupId }.distinct().filter(state.sidebar::groupColored)
        for (row in colored) if (row.color != null) metadata(row, "color", JSONObject.NULL)
        for (group in groups) {
            write("workspace_group.update", JSONObject().put("workspace_group", group).put("color", "none"))
        }
    }

    suspend fun pin(row: WsItem, pinned: Boolean) {
        val item = state.sidebar.item(row)?.text("id")
        when {
            item == null -> metadata(row, "pinned", pinned)
            state.sidebar.document != null ->
                write(if (pinned) "sidebar.pin" else "sidebar.unpin", JSONObject().put("items", JSONArray().put(item)))
            !pinned -> {
                write("sidebar_layout.update", JSONObject().put("op", JSONObject()
                    .put("kind", "item.remove").put("id", item)))
                // Legacy pin migration may have left the row flag set. Clear
                // it after removing the tile so the Mac cannot recreate it.
                if (row.pinned) metadata(row, "pinned", false)
            }
            else -> metadata(row, "pinned", true)
        }
    }

    suspend fun archive(row: WsItem, archived: Boolean) {
        if (state.sidebar.document == null) throw LiveError("unsupported_workspace_action")
        val item = state.sidebar.item(row)?.text("id")
            ?: throw LiveError("This Mac can't archive workspaces.")
        write("sidebar.apply", JSONObject().put("ops", JSONArray().put(
            JSONObject().put("op", if (archived) "archive" else "unarchive")
                .put("items", JSONArray().put(item))
        )))
    }

    suspend fun merge(row: WsItem, destination: String) {
        val target = cached.singleOrNull { it.id == destination && it.id != row.id } ?: throw LiveError("missing_workspace")
        val number = state.number(state.current(target))
        if (row.tabs.isEmpty()) throw LiveError("empty_workspace")
        val old = visible[row.id] ?: throw LiveError("stale_workspace")
        if (old.tabs.map { it.surface to it.publicId } != row.tabs.map { it.surface to it.publicId }) {
            throw LiveError("stale_tab")
        }
        for (tab in row.tabs) {
            val surface = tab.surface?.toLongOrNull() ?: throw LiveError("missing_tab")
            daemon.request("move-tab-to-workspace", JSONObject().put("surface", surface).put("workspace", number))
        }
        // The Mac closes an empty source. Don't close it ourselves; hidden tabs or
        // concurrently created panes may still be there.
    }

    suspend fun bulk(row: WsItem, range: String) {
        // Never include rows that arrived after confirmation.
        val index = cached.indexOfFirst { it.sameDaemonRow(row) }
        val targets = workspaceBulkTargets(cached, index, range)
            .filter { range != "othersInGroup" || (row.groupId != null && it.groupId == row.groupId) }
            .map { old ->
                val target = state.current(old)
                if (range == "othersInGroup" && old.groupId != target.groupId) throw LiveError("stale_workspace")
                target
            }
        if (targets.isEmpty()) throw LiveError("stale_workspace")
        for (target in targets) close(target)
    }

    // A new row beside a pin or group first joins that container. Its new
    // document item and position are read back before choosing an anchor.
    suspend fun preparePlacement(created: WsItem, beside: WsItem, value: String): Boolean {
        if (value != "above" && value != "below") return false
        val row = state.current(created)
        val anchor = state.current(beside)
        if (anchor.pinned != beside.pinned || anchor.groupId != beside.groupId) throw LiveError("stale_workspace")
        when {
            anchor.pinned -> pin(row, true)
            anchor.groupId != null -> putInGroup(row, anchor.groupId)
            else -> return false
        }
        return true
    }

    suspend fun finishPlacement(created: WsItem, beside: WsItem, value: String) {
        val row = state.current(created)
        when (value) {
            "above", "below" -> {
                val anchor = state.current(beside)
                if (anchor.pinned != beside.pinned || anchor.groupId != beside.groupId ||
                    row.pinned != anchor.pinned || row.groupId != anchor.groupId) throw LiveError("stale_workspace")
                place(row, anchor, value == "below")
            }
            "top", "bottom" -> {
                val order = state.sidebar.order(state.rows.filter { !it.pinned && it.id != created.id })
                if (order.isEmpty()) return
                val anchor = if (value == "top") order.firstOrNull { it.groupId == null } ?: order.first() else order.last()
                place(row, anchor, value == "bottom")
            }
            else -> throw LiveError("unsupported_workspace_action")
        }
    }

    suspend fun move(row: WsItem, value: String) {
        val old = visible[row.id] ?: throw LiveError("stale_workspace")
        if (old.containerKey() != row.containerKey()) throw LiveError("stale_workspace")
        val container = workspaceContainer(cached, old)
        val members = if (value == "up" || value == "down") container.stepRows() else container
        val index = members.indexOf(old)
        if (index < 0) throw LiveError("stale_workspace")
        val to = workspaceMoveIndex(members, index, value)
        if (index == to) return
        // A list change while the menu was open must not silently move this
        // workspace to another group or anchor it to a different neighbour.
        val anchor = state.current(members[to])
        if (anchor.containerKey() != row.containerKey()) throw LiveError("stale_workspace")
        place(row, anchor, to > index)
    }

    suspend fun sort(value: String) {
        val members = state.rows.map { row ->
            visible[row.id]?.takeIf { it.sameDaemonRow(row) }?.let { row.copy(lastActivityAt = it.lastActivityAt) } ?: row
        }
        for (siblings in members.filterNot { it.pinned }.groupBy { it.groupId }.values) {
            val part = state.sidebar.order(siblings)
            val current = part.toMutableList()
            sortWorkspaceRows(part, value).forEachIndexed { i, row ->
                if (current[i] != row) {
                    place(row, current[i], false)
                    current.add(i, current.removeAt(current.indexOf(row)))
                }
            }
        }
    }

    private suspend fun place(row: WsItem, anchor: WsItem, after: Boolean) {
        val source = state.sidebar.item(row)
        val target = state.sidebar.item(anchor)
        val section = target?.text("section")
        if (anchor.pinned) {
            if (target == null || section != "sec_pinned" || source == null || source.text("section") != section) {
                throw LiveError("missing_pin")
            }
            if (state.sidebar.document != null) {
                val to = JSONObject().put("section", section).put(if (after) "after" else "before", target.getString("id"))
                write("sidebar.move", JSONObject().put("items", JSONArray().put(source.getString("id"))).put("to", to))
            } else {
                val index = state.sidebar.legacyPinMoveIndex(row, anchor, after) ?: throw LiveError("stale_workspace")
                write("sidebar_layout.update", JSONObject().put("op", JSONObject()
                    .put("kind", "item.move").put("id", source.getString("id"))
                    .put("section", section).put("index", index)))
            }
            return
        }
        val session = state.session
        if (session != null && state.sidebar.personal?.has("workspaces") == true) {
            val index = workspacePlace(personalOrder, session to row.id, session to anchor.id, after)
            daemon.request("set-personal-workspace", JSONObject().put("session_id", session)
                .put("workspace_key", row.id).put("index", index))
        } else {
            val index = workspacePlace(daemonOrder, row.id, anchor.id, after)
            daemon.request("move-workspace", row.address().put("index", index))
        }
    }

    private suspend fun makeGroup(name: String, row: WsItem? = null, color: String? = null): String {
        val tint = color?.takeIf { it in wsSwatches } ?: state.sidebar.nextColor()
        val result = write("workspace_group.create", JSONObject().put("name", name.trim().ifBlank { "New Group" })
            .put("color", tint).put("room", state.sidebar.room(row?.id)))
        return (result.optJSONObject("value") ?: result).text("id") ?: throw LiveError("invalid_reply")
    }

    private suspend fun putInGroup(row: WsItem, id: String?) {
        val resource = row.publicId ?: throw LiveError("missing_workspace")
        write("workspace.place", JSONObject().put("workspace", resource).put("group", id ?: JSONObject.NULL))
    }

    suspend fun group(action: String, row: WsItem?, value: String, title: String?, groupId: String?): String? {
        val doc = state.sidebar
        val session = state.session
        if (action == "group-create") {
            if (row != null && row.publicId == null) throw LiveError("missing_workspace")
            val id = makeGroup(value, row)
            if (row != null) {
                try {
                    putInGroup(row, id)
                } catch (error: LiveError) {
                    if (error.code !in setOf("closed", "reply_timeout")) {
                        runCatching { write("workspace_group.delete", JSONObject().put("workspace_group", id)) }
                    }
                    throw error
                }
            }
            return null
        }
        if (action == "group-move") {
            if (row == null) throw LiveError("missing_workspace")
            val old = visible[row.id] ?: throw LiveError("stale_workspace")
            if (row.groupId != old.groupId) throw LiveError("stale_workspace")
            val destination = when {
                value.isBlank() -> null
                groupId != null -> doc.requireGroup(session, groupId, value)
                else -> doc.groupId(session, value)
            }
            if (row.groupId != destination) putInGroup(row, destination)
            return null
        }
        val name = title ?: throw LiveError("missing_group")
        val id = groupId?.let { doc.requireGroup(session, it, name) } ?: doc.groupId(session, name)
        val reference = JSONObject().put("workspace_group", id)
        when (action) {
            "group-rename" -> write("workspace_group.update", reference.put("name", value))
            "group-color" -> write("workspace_group.update", reference.put("color", workspacePalette(value) ?: "none"))
            "group-ungroup", "group-delete" -> write("workspace_group.delete", reference)
            "group-new" -> {
                val fresh = createWorkspace(daemon, mac, "terminal")
                putInGroup(fresh, id)
                return fresh.id
            }
            "group-close", "group-close-others" -> {
                val groups = confirmedWorkspaceGroups(cached, state.rows, id, name, action == "group-close-others")
                for ((target, members) in groups) {
                    val ref = JSONObject().put("workspace_group", target)
                    if (doc.groupPinned(target)) write("workspace_group.update", ref.put("collapsed", true))
                    else write("workspace_group.delete", ref)
                    for (member in members) close(member)
                }
            }
            "group-duplicate" -> {
                val members = cached.filter { it.groupId == id }.map(state::current)
                if (members.any { !doc.belongs(it, id) }) throw LiveError("stale_workspace")
                val copy = makeGroup(name, color = doc.groupColor(id))
                for (member in doc.order(members)) {
                    putInGroup(createWorkspace(daemon, mac, "duplicate", duplicate = member), copy)
                }
            }
            else -> throw LiveError("unsupported_workspace_action")
        }
        return null
    }
}
