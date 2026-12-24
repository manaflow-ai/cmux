package dev.cmux.android

import kotlinx.coroutines.CancellationException
import org.json.JSONArray
import org.json.JSONObject

private fun WsTab.number() = surface?.toLongOrNull() ?: throw LiveError("missing_surface")
private fun WsTab.address() = JSONObject().put("surface", number())

/** Project daemon slots, including tabs not drawn by this phone. A visible
 * index cannot address a pane with hidden slots or a second terminal view. */
internal data class WorkspaceSlot(val pane: Long, val index: Int, val record: JSONObject)

internal fun workspaceSlots(raw: List<JSONObject>): Map<Long, WorkspaceSlot> {
    fun JSONObject.children(key: String): List<JSONObject> {
        val values = optJSONArray(key) ?: return emptyList()
        return List(values.length()) { values.getJSONObject(it) }
    }
    val slots = mutableMapOf<Long, WorkspaceSlot>()
    for (row in raw) for (screen in row.children("screens")) for (pane in screen.children("panes")) {
        for ((index, tab) in pane.children("tabs").withIndex()) {
            val surface = (tab.opt("surface") as? Number)?.toLong() ?: continue
            val slot = WorkspaceSlot(pane.getLong("id"), index, tab)
            if (slots.put(surface, slot) != null) throw LiveError("stale_tab")
        }
    }
    return slots
}

/** A move is a rotation by one of a contiguous span. Reject other permutations
 * and moves across panes, which could accidentally close a split on the Mac. */
internal fun workspaceTabMove(
    before: List<WsTab>,
    after: List<WsTab>,
    slots: Map<Long, WorkspaceSlot>,
): Pair<Long, Int>? {
    if (before.size != after.size) throw LiveError("stale_tab")
    val start = before.indices.firstOrNull { before[it].id != after[it].id } ?: return null
    val end = before.indices.last { before[it].id != after[it].id }
    val forward = before[start].id == after[end].id
    val from = if (forward) start else end
    val to = if (forward) end else start
    val moved = before[from]
    if (moved.id != after[to].id) throw LiveError("stale_tab")
    for (i in start until end) {
        val same = if (forward) before[i + 1].id == after[i].id else before[i].id == after[i + 1].id
        if (!same) throw LiveError("stale_tab")
    }
    val pane = moved.pane?.toLongOrNull() ?: throw LiveError("missing_pane")
    if ((start..end).any { slots[before[it].number()]?.pane != pane }) throw LiveError("different_pane")
    val destination = slots.getValue(before[to].number()).index
    // move-tab's insertion point is measured before the source slot is removed.
    return moved.number() to if (forward) destination + 1 else destination
}

/** Match DaemonTree.terminalsEndedByClosing. A terminal can have multiple
 * surfaces across different workspaces, and remote terminals have another owner. */
internal fun closingTerminals(slots: Map<Long, WorkspaceSlot>, closed: Set<Long>): Map<String, String?> {
    val retained = mutableSetOf<String>()
    val ended = mutableMapOf<String, String?>()
    for ((surface, slot) in slots) {
        val tab = slot.record
        val terminal = tab.text("terminal_id") ?: continue
        if (surface !in closed) retained += terminal
        else if (tab.text("kind") == "pty") ended[terminal] = tab.text("terminal_incarnation")
    }
    return ended - retained
}

/** Resolve terminals whose slim-v2 row intentionally omits terminal identity. The
 * daemon returns every tab showing the terminal, so a terminal is ended only when
 * all of those tabs are in the same close operation. Refusals leave daemon reaping
 * unchanged, matching the iOS close path. */
internal suspend fun resolveClosingTerminals(
    daemon: LiveDaemon,
    slots: Map<Long, WorkspaceSlot>,
    closed: Set<Long>,
    supportsTabResolution: Boolean,
): Map<String, String?> {
    val ended = closingTerminals(slots, closed).toMutableMap()
    if (!supportsTabResolution) return ended
    val closingTabs = slots.filterKeys { it in closed }.values.mapNotNull { it.record.text("tab_resource_id") }.toSet()
    if (closingTabs.isEmpty()) return ended
    for (slot in slots.filterKeys { it in closed }.values) {
        val tab = slot.record
        if (tab.text("kind") != "pty" || tab.text("terminal_id") != null) continue
        val resource = tab.text("tab_resource_id") ?: continue
        val reply = try {
            daemon.request("resolve-terminal", JSONObject().put("tab", resource))
        } catch (e: CancellationException) {
            throw e
        } catch (_: LiveError) {
            continue
        }
        val id = reply.text("terminal_id") ?: continue
        if (reply.text("lifecycle") in setOf("exited", "tombstoned")) continue
        val shown = reply.optJSONArray("tabs") ?: continue
        if (shown.length() == 0 || (0 until shown.length()).any { shown.optString(it) !in closingTabs }) continue
        ended.putIfAbsent(id, reply.text("terminal_incarnation"))
    }
    return ended
}

internal suspend fun endWorkspaceTerminals(daemon: LiveDaemon, ended: Map<String, String?>) {
    for ((id, incarnation) in ended) {
        val params = JSONObject().put("terminal_id", id).put("terminal_incarnation", incarnation)
        try {
            daemon.request("close-terminal", params)
        } catch (e: CancellationException) {
            throw e
        } catch (_: LiveError) {
            // The tab already closed. The daemon reaps unattached terminals.
        }
    }
}

private suspend fun LiveDaemon.openTab(
    old: WsItem,
    tab: WsTab,
    slots: Map<Long, WorkspaceSlot>,
): String {
    val duplicate = if (tab.id.startsWith("duplicate-")) {
        old.tabs.singleOrNull { it.surface == tab.surface && it.kind == tab.kind }
            ?: throw LiveError("stale_tab")
    } else null
    val active = old.tabs.find { it.id == old.active } ?: old.tabs.firstOrNull()
    val pane = (duplicate?.pane ?: tab.pane ?: active?.pane)?.toLongOrNull() ?: throw LiveError("missing_pane")
    if (slots.values.none { it.pane == pane } || old.tabs.none { it.pane == pane.toString() }) {
        throw LiveError("missing_pane")
    }
    val params = JSONObject().put("pane", pane)
    val method = when (tab.kind) {
        "terminal" -> "new-tab"
        "browser", "stream-browser" -> {
            params.put("url", tab.url ?: "about:blank")
            "new-browser-tab"
        }
        "agent" -> {
            // A duplicate is another view of this Mac's chat. Never forward
            // the raw binding's host or a session supplied by a launch URL.
            val source = duplicate ?: throw LiveError("unsupported_tab")
            val binding = slots[source.number()]?.record?.optJSONObject("conversation")
                ?.optJSONObject("agent_session") ?: throw LiveError("missing_session")
            val session = binding.text("session") ?: throw LiveError("missing_session")
            if (session != source.agentSession) throw LiveError("stale_tab")
            params.put("agent_session", JSONObject().put("session", session)
                .put("harness", binding.text("harness") ?: "claude"))
            "new-conversation-tab"
        }
        else -> throw LiveError("unsupported_tab")
    }
    val surface = request(method, params).getLong("surface").toString()
    // Two tabs showing one session have distinct IDs in daemonWorkspace.
    return if (tab.kind == "agent") "${duplicate?.agentSession}:$surface" else surface
}

private suspend fun LiveDaemon.changeGroup(old: WsItem, next: WsItem, prior: WsTab, tab: WsTab) {
    val id = prior.groupId
    if (id != null) {
        val members = old.tabs.filter { it.groupId == id && it.pane == prior.pane }.mapTo(hashSetOf()) { it.id }
        val changed = next.tabs.filter { it.id in members }
        if (tab.group != null && tab.groupId == id && changed.all { it.group == tab.group }) {
            request("update-tab-group", JSONObject().put("group", id).put("name", tab.group))
            return
        }
        if (tab.group == null && changed.size > 1 && changed.all { it.group == null }) {
            request("ungroup-tab-group", JSONObject().put("group", id))
            return
        }
    }
    val params = JSONObject().put("surfaces", JSONArray().put(prior.number()))
    when {
        tab.group == null -> request("remove-tabs-from-tab-group", params)
        tab.groupId == null -> request("create-tab-group", params.put("name", tab.group))
        else -> {
            if (old.tabs.none { it.pane == prior.pane && it.groupId == tab.groupId && it.group == tab.group }) {
                throw LiveError("missing_group")
            }
            request("add-tabs-to-tab-group", params.put("group", tab.groupId))
        }
    }
}

/** One UI mutation, issued on the same channel as the validated list.
 * Selecting a tab is phone-local and never moves focus on the Mac. */
internal suspend fun updateWorkspaceTabs(
    daemon: LiveDaemon,
    old: WsItem,
    next: WsItem,
    raw: List<JSONObject>,
): String? {
    val before = old.tabs.associateBy { it.id }
    val after = next.tabs.associateBy { it.id }
    if (before.size != old.tabs.size || after.size != next.tabs.size) throw LiveError("stale_tab")
    val added = next.tabs.filterNot { it.id in before }
    val removed = old.tabs.filterNot { it.id in after }
    val slots = workspaceSlots(raw)
    for (tab in old.tabs) {
        val record = slots[tab.number()] ?: throw LiveError("stale_tab")
        if (record.pane.toString() != tab.pane || record.record.text("group") != tab.groupId) {
            throw LiveError("stale_tab")
        }
    }
    if (added.isNotEmpty()) {
        if (removed.isNotEmpty() || added.size != 1) throw LiveError("stale_tab")
        return daemon.openTab(old, added.single(), slots)
    }
    if (removed.isNotEmpty()) {
        val ended = resolveClosingTerminals(
            daemon, slots, removed.mapTo(hashSetOf()) { it.number() },
            WorkspaceListCapabilities.TERMINAL_BY_TAB in daemon.capabilities,
        )
        for (tab in removed) daemon.request("close-surface", tab.address())
        endWorkspaceTerminals(daemon, ended)
        return null
    }
    val move = workspaceTabMove(old.tabs, next.tabs, slots)
    if (move != null) {
        val (surface, index) = move
        daemon.request("move-tab", JSONObject().put("surface", surface)
            .put("pane", slots.getValue(surface).pane).put("index", index))
        return null
    }
    val tab = next.tabs.firstOrNull { before[it.id] != it } ?: return null
    val prior = before.getValue(tab.id)
    when {
        prior.title != tab.title -> daemon.request("rename-surface", prior.address().put("name", tab.title))
        prior.pinned != tab.pinned -> daemon.request("set-tab-pinned", prior.address().put("pinned", tab.pinned))
        prior.group != tab.group || prior.groupId != tab.groupId -> daemon.changeGroup(old, next, prior, tab)
        else -> throw LiveError("unsupported_tab")
    }
    return null
}
