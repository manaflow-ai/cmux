package dev.cmux.android

import org.json.JSONObject

internal fun JSONObject.workspaceEntries(key: String): List<JSONObject> {
    val data = optJSONArray(key) ?: return emptyList()
    return (0 until data.length()).mapNotNull(data::optJSONObject)
}

private fun JSONObject.numberText(key: String): String? =
    (opt(key) as? Number)?.toLong()?.takeIf { it >= 0L }?.toString()

internal fun workspacePalette(value: String): String? = when {
    value.isEmpty() -> null
    value in wsSwatches -> value
    else -> wsSwatches.entries.firstOrNull { it.value.equals(value, true) }?.key ?: throw LiveError("invalid_color")
}

private fun storedColor(color: String): Long? {
    val hex = wsSwatches[color.lowercase()] ?: color
    return if (hex.startsWith("#") && hex.length in setOf(7, 9)) {
        hex.substring(1, 7).toLongOrNull(16)?.or(0xff000000L)
    } else null
}

private data class ListedTab(
    val tab: WsTab,
    val raw: JSONObject,
    val selected: Boolean,
    val agent: String?,
    val state: String?,
)

/** Decode the list-workspaces view used by DaemonTree.swift. A public workspace
 * resource, its stable key, and an integer surface are distinct address spaces. */
internal fun daemonWorkspace(row: JSONObject, now: Long = System.currentTimeMillis()): WsItem? {
    // The Mac's home workspace and a Mac window's Dock panel (kind `dock`, workspace-kind-dock-v1)
    // are never workspace rows, as on the Mac's sidebar and the iPhone.
    val kind = row.text("kind")
    if (kind == "home" || kind == "dock") return null
    val macId = row.text("macId") ?: return null
    val key = row.text("key")
    val legacy = if (key == null) row.numberText("id")?.toLong() ?: return null else null
    var focusOrder = 0L
    val tabs = mutableListOf<ListedTab>()
    val surfaces = mutableSetOf<String>()
    val ids = mutableSetOf<String>()
    val screens = row.workspaceEntries("screens")
    val multiple = screens.size > 1 && screens.count { it.opt("id") is Number } > 1
    var ordinal = 0
    for (screen in screens) {
        // Only screens with daemon IDs have a place in the Mac's screen bar.
        // Keep tabs on older, unnumbered screens without a screen chip.
        val screenLabel = if (multiple && screen.opt("id") is Number) {
            ordinal++
            screen.text("name")?.trim() ?: "Screen $ordinal"
        } else null
        for (pane in screen.workspaceEntries("panes")) {
            focusOrder = maxOf(focusOrder, pane.optLong("focused_at", 0L))
            val paneId = pane.numberText("id")
            val focused = screen.optBoolean("active") && paneId != null && screen.numberText("active_pane") == paneId
            val groups = pane.workspaceEntries("tab_groups").associateBy { it.text("id") }
            val records = pane.optJSONArray("tabs") ?: continue
            val movement by lazy(LazyThreadSafetyMode.NONE) { tabGroupMoves(pane.workspaceEntries("tabs")) }
            for (i in 0 until records.length()) {
                val raw = records.optJSONObject(i) ?: continue
                val conversation = raw.optJSONObject("conversation")
                val type = raw.text("kind")
                if (i == 0 && type == "conversation" && conversation?.text("page") == "home-dock") return null
                val surface = raw.numberText("surface") ?: continue
                if (raw.optBoolean("dead") && type != "pty") continue
                if (!surfaces.add(surface)) continue
                val binding = conversation?.optJSONObject("agent_session")
                val kind = when (type) {
                    "pty", "remote-terminal" -> "terminal"
                    "browser" -> "browser"
                    "conversation" -> when {
                        conversation?.text("page") == "phone" -> "simulator"
                        binding != null -> "agent"
                        else -> continue
                    }
                    else -> continue
                }
                val session = if (kind == "agent") binding?.text("session") else null
                // Two conversation tabs can point at one session. Give their cards distinct
                // identities while still opening the same transcript from either one.
                val base = session ?: if (kind == "agent") "new-$surface" else surface
                val id = if (ids.add(base)) base else "$base:$surface".also { ids.add(it) }
                val agent = raw.text("agent_name") ?: binding?.text("harness")
                val title = raw.text("name") ?: raw.text("title")?.takeUnless { it == "about:blank" }
                    ?: when (kind) {
                        "agent" -> agent?.replaceFirstChar { it.uppercase() } ?: "Agent"
                        "browser" -> raw.text("url")?.let { runCatching { java.net.URI(it).host }.getOrNull() } ?: "Browser"
                        "simulator" -> "Simulator"
                        else -> "Terminal"
                    }
                val state = raw.text("agent_state")?.takeUnless { raw.optBoolean("dead") }
                val groupId = raw.text("group")
                val group = groupId?.let { groups[it] }
                val groupColor = groupId?.let { group?.text("color") ?: "grey" }
                val groupLabel = group?.text("name") ?: groupColor?.let { color ->
                    val fallback = if (color.startsWith("#")) "Tab" else color.replaceFirstChar { it.uppercase() }
                    "$fallback group"
                }
                val marker = raw.optJSONObject("notification")
                val tab = WsTab(
                    id, title, kind,
                    group = groupLabel,
                    groupColor = groupColor,
                    groupIcon = group?.text("icon"),
                    groupState = if (group == null || groupId == null) null else WsTabGroupState(
                        group.text("name"), group.text("saved_id"), group.opt("collapsed") == true, movement[groupId],
                    ),
                    shellEnded = type == "pty" && raw.opt("dead") == true &&
                        raw.optJSONObject("relaunch")?.opt("on_show") != true,
                    terminalIncarnation = raw.text("terminal_incarnation"),
                    runningAgent = if (kind == "terminal" && state in setOf("working", "blocked")) {
                        agent?.replaceFirstChar { it.uppercase() } ?: "The agent"
                    } else null,
                    screenLabel = screenLabel,
                    unread = marker?.optBoolean("unread") == true || state == "blocked",
                    notification = marker?.takeIf { it.optBoolean("unread") }?.numberText("notification")?.toLong(),
                    notificationAt = marker?.takeIf { it.optBoolean("unread") }?.numberText("created_at_ms")?.toLong(),
                    pinned = raw.optBoolean("pinned"),
                    url = raw.text("url"),
                    pane = paneId,
                    publicId = raw.text("tab_resource_id"),
                    surface = surface,
                    panePublicId = pane.text("resource_id"),
                    groupId = groupId,
                    agentSession = session,
                    harness = if (kind == "agent") binding?.text("harness") else null,
                )
                tabs += ListedTab(tab, raw, focused && pane.optInt("active_tab", -1) == i, agent, state)
            }
        }
    }
    val selected = tabs.firstOrNull { it.selected } ?: tabs.firstOrNull()
    val waiting = tabs.firstOrNull { it.state == "blocked" }
    val working = tabs.firstOrNull { it.state == "working" }
    val prominent = waiting ?: working ?: selected
    val agent = prominent?.agent?.replaceFirstChar { it.uppercase() } ?: "Agent"
    val status = when {
        waiting != null -> "$agent is waiting"
        working != null -> "$agent is working"
        else -> ""
    }
    val updated = tabs.maxOfOrNull { it.raw.optLong("updated_at_ms", 0L) } ?: 0L
    val minutes = (now - updated).coerceAtLeast(0) / 60_000
    val name = row.text("name")
    val extra = row.optJSONObject("extra")
    val chat = selected?.tab?.takeIf { it.kind == "agent" && (name == null || name.matches(Regex("workspace-[0-9]+"))) }
    return WsItem(
        id = key ?: "w$legacy",
        legacyId = legacy,
        macId = macId,
        mac = "",
        // The Mac resolves its display label before falling back to the title or selected chat.
        name = row.text("label") ?: row.text("title") ?: chat?.title ?: name ?: "Workspace",
        tabs = tabs.map { it.tab },
        active = selected?.tab?.id,
        branch = selected?.raw?.text("git_branch").orEmpty(),
        folder = selected?.raw?.text("cwd").orEmpty(),
        task = prominent?.tab?.title?.takeIf { status.isNotEmpty() || prominent.tab.kind == "agent" }.orEmpty(),
        status = status,
        waiting = waiting != null,
        busy = working != null,
        age = when {
            updated <= 0 -> ""
            minutes < 1 -> "now"
            minutes < 60 -> "${minutes}m"
            minutes < 1_440 -> "${minutes / 60}h"
            else -> "${minutes / 1_440}d"
        },
        unread = row.optInt("unread_count", 0) > 0 || row.optBoolean("marked_unread"),
        pinned = row.optBoolean("pinned"),
        archived = row.optBoolean("archived") || extra?.optBoolean("archived") == true,
        pinnedInGroup = row.optBoolean("pinnedInGroup") || extra?.optBoolean("pinnedInGroup") == true,
        icon = row.text("icon").orEmpty(),
        color = row.text("color")?.let(::storedColor),
        publicId = row.text("resource_id"),
        lastActivityAt = updated.takeIf { it > 0L },
        focusOrder = focusOrder,
        generation = row.text("generation"),
        session = row.text("registry_id"),
    )
}

/** The anchor's slot is measured after the moved row is removed. Retain the
 * resulting order for the next step of a sort, including other Macs' rows. */
internal fun <T> workspacePlace(order: MutableList<T>, row: T, anchor: T, after: Boolean): Int {
    if (row == anchor || anchor !in order) throw LiveError("stale_workspace")
    order.remove(row)
    val index = order.indexOf(anchor) + if (after) 1 else 0
    order.add(index, row)
    return index
}

internal fun workspaceAcknowledgments(seen: WsItem, current: WsItem): List<Long> {
    if (!seen.sameDaemonRow(current)) return emptyList()
    val marked = seen.tabs.filter { it.notification != null }
    val candidates = if (marked.isEmpty() && seen.unread) seen.tabs else marked
    val bySurface = current.tabs.associateBy { it.surface }
    return candidates.mapNotNull { tab ->
        val now = bySurface[tab.surface] ?: return@mapNotNull null
        if (tab.publicId != now.publicId) return@mapNotNull null
        val same = when {
            tab.notification == null -> now.notification == null
            now.notification == null -> false
            tab.notificationAt != null && now.notificationAt != null -> now.notificationAt <= tab.notificationAt
            else -> now.notification == tab.notification
        }
        if (same) tab.surface?.toLongOrNull() else null
    }
}
