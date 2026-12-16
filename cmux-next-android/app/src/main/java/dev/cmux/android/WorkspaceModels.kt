package dev.cmux.android

internal data class WsItem(
    val id: String,
    val name: String,
    val macId: String,
    val mac: String,
    val tabs: List<WsTab>,
    val active: String? = null,
    val branch: String = "",
    val task: String = "",
    val status: String = "",
    val age: String = "",
    val waiting: Boolean = false,
    val unread: Boolean = false,
    val busy: Boolean = false,
    val offline: Boolean = false,
    val group: String? = null,
    val pinned: Boolean = false,
    val icon: String = "",
    val color: Long? = null,
    val folder: String = "",
    val publicId: String? = null,
    val generation: String? = null,
    val session: String? = null,
    val lastActivityAt: Long? = null,
    val focusOrder: Long = 0,
    val isHome: Boolean = false,
    val groupId: String? = null,
    val legacyId: Long? = null,
)

internal data class WsTab(
    val id: String,
    val title: String,
    val kind: String,
    val group: String? = null,
    val unread: Boolean = false,
    val pinned: Boolean = false,
    val url: String? = null,
    val pane: String? = null,
    val publicId: String? = null,
    val surface: String? = null,
    val agentSession: String? = null,
    val panePublicId: String? = null,
    val notification: Long? = null,
    val notificationAt: Long? = null,
    val groupId: String? = null,
)

internal data class WsSection(
    val id: String,
    val title: String,
    val rows: List<WsItem>,
    val group: String? = null,
    val macId: String? = rows.firstOrNull()?.macId,
    val folded: Boolean = false,
    val groupId: String? = null,
    val groupColor: String? = null,
    val members: Int = rows.size,
)

internal data class WsMac(
    val id: String, val name: String, val online: Boolean, val offlineReason: String? = null,
    val lastSeen: String? = null,
)

internal val workspaceKinds = listOf(
    "screen-sharing", "terminal-chat", "stream-browser", "agent", "terminal", "simulator", "browser"
)

internal fun workspaceKind(route: String): String? {
    val prefix = route.substringBefore(':')
    return when {
        prefix == "tabs" -> "agent"
        prefix == "screen" -> "screen-sharing"
        else -> workspaceKinds.firstOrNull { prefix == it || prefix.startsWith("$it-") }
    }
}

internal fun findWorkspace(
    rows: List<WsItem>,
    route: String,
    demo: Boolean,
): WsItem? {
    val target = route.substringAfter(':', "")
    val section = route.substringBefore(':')
    if (target.isNotBlank()) {
        if (section == "workspace") {
            return rows.find { it.id == target || it.publicId == target } ?: rows.find { it.name == target }
        }
        val match: (WsTab) -> Boolean = {
            when (section) {
                "group" -> it.group == target || it.groupId == target
                "pane" -> it.pane == target || it.panePublicId == target
                "tab" -> it.id == target || it.publicId == target
                "agent" -> it.kind == section && (it.id == target || it.agentSession == target)
                "terminal" -> it.kind == section && (it.id == target || it.surface == target)
                else -> it.kind == section && it.id == target
            }
        }
        val row = rows.firstOrNull { it.tabs.any(match) } ?: return null
        return row.copy(active = row.tabs.first(match).id)
    }
    val kind = workspaceKind(route)
    if (route !in listOf("overview", "new-tab", "panes", "workspace-empty", "workspace-detail") && kind == null) return null
    if (demo && route == "workspace-empty") {
        return rows.firstOrNull { it.tabs.isEmpty() }
    }
    if (kind == null) return rows.firstOrNull { !it.offline }
    val row = rows.firstOrNull { !it.offline && it.tabs.any { tab -> tab.kind == kind } } ?: return null
    return row.copy(active = row.tabs.first { it.kind == kind }.id)
}

internal fun WsItem.matchesQuery(query: String): Boolean =
    query.trim().split(' ').all { word ->
        name.contains(word, true) || mac.contains(word, true) || branch.contains(word, true) ||
            task.contains(word, true) || status.contains(word, true) || group?.contains(word, true) == true ||
            tabs.any { it.title.contains(word, true) }
    }


/** "Group by Folder" is the phone-only presentation of loose Mac rows after
 * the shared list has planned its Pinned, Needs You and document sections. */
internal fun arrangeWorkspaceSections(
    plan: List<WsSection>,
    byFolder: Boolean,
    emptyGroups: List<String>,
): List<WsSection> = buildList {
    val seen = plan.mapNotNull { it.group }.toMutableSet()
    for (section in plan) {
        if (section.group != null || section.title == "Needs You" || section.title == "Pinned") {
            add(section)
            continue
        }
        val (grouped, loose) = section.rows.partition { it.group != null }
        for ((name, members) in grouped.groupBy { it.group.orEmpty() }) {
            seen += name
            add(WsSection("group/${section.id}/$name", name, members, name))
        }
        if (!byFolder) {
            if (loose.isNotEmpty()) add(section.copy(rows = loose))
            continue
        }
        val byMac = loose.groupBy { it.macId }
        for ((mac, rows) in byMac) {
            val buckets = rows.groupBy { it.folder.trim() }
            for (folder in buckets.keys.sortedBy { it.isEmpty() }) {
                val title = when (folder) {
                    "" -> "No Folder"
                    "/" -> "/"
                    else -> folder.trimEnd('/').substringAfterLast('/')
                }
                add(WsSection("folder/${section.id}/$mac/$folder", title, buckets.getValue(folder)))
            }
        }
    }
    for (name in emptyGroups.distinct()) {
        if (name !in seen) add(WsSection("empty/$name", name, emptyList(), name))
    }
}


/** Reorder indices always refer to the selected Mac's current container. */
internal fun workspaceMoveIndex(members: List<WsItem>, index: Int, value: String): Int {
    if (index !in members.indices) return -1
    val target = value.substringAfter(':', "")
    val other = members.indexOfFirst { it.id == target }
    val to = when (value.substringBefore(':')) {
        "up" -> index - 1
        "down" -> index + 1
        "top" -> 0
        "bottom" -> members.lastIndex
        "above" -> if (other > index) other - 1 else other
        "below" -> if (other in 0 until index) other + 1 else other
        else -> index
    }
    return if (to in members.indices) to else index
}

internal fun workspaceBulkTargets(members: List<WsItem>, index: Int, value: String): List<WsItem> {
    val local = members.getOrNull(index) ?: return emptyList()
    return members.filterIndexed { place, row ->
        !row.isHome && row.macId == local.macId && when (value) {
            "others" -> place != index
            "othersInGroup" -> place != index && when {
                local.groupId != null -> row.groupId == local.groupId
                else -> row.group != null && row.group == local.group
            }
            "above" -> place < index
            "below" -> place > index
            "all" -> true
            else -> false
        }
    }
}

// Match Finder's numeric order for names such as "project 2" and "project 10".
private val numberRun = Regex("[0-9]+")
private fun naturalName(text: String) = numberRun.replace(text.lowercase()) {
    val digits = it.value.trimStart('0')
    digits.length.toString().padStart(10, '0') + digits
}

internal fun sortWorkspaceRows(members: List<WsItem>, value: String): List<WsItem> =
    when (value) {
        "name" -> members.sortedBy { naturalName(it.name) }
        "lastUsed" -> members.sortedWith(
            compareByDescending<WsItem> { it.lastActivityAt }.thenByDescending { it.focusOrder }
        )
        "directory" -> members.sortedWith(
            compareBy<WsItem> { it.folder.isBlank() }
                .thenBy { naturalName(it.folder) }
                .thenBy { naturalName(it.name) }
        )
        else -> members
    }

internal fun WsSection.isFolded(folds: Set<String>) =
    id in folds || (folded && "open/$id" !in folds)

internal fun Set<String>.withWorkspaceFold(id: String, close: Boolean): Set<String> =
    if (close) this - "open/$id" + id else this - id + "open/$id"



internal fun workspaceToolbarDark(tabKind: String?, darkTheme: Boolean): Boolean =
    darkTheme || tabKind in setOf("terminal", "terminal-chat", "simulator", "screen-sharing")
