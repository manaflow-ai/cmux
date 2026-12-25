package dev.cmux.android

import java.util.UUID

/** The offline review account. Its objects never cross into a live session. */
internal object WorkspaceDemo {
    val macs = listOf(WsMac("studio", "Mac Studio", true), WsMac("book", "MacBook Pro", false))
    val items = listOf(
        project("cmux", "cmux", "Refactor transport layer", "Claude is waiting", "1m", "terminal", waiting = true),
        project("ghostty", "ghostty", "Resolve merge conflicts", "Codex is waiting", "25m", waiting = true,
            group = "Development", archived = true),
        project("web", "cmux.com", "Fix pricing page layout", "Codex is working", "3m", "globe", busy = true),
        project("ios", "cmux-next-ios", "Redesign the workspaces list", "Claude is working", "6m", "phone", busy = true),
        project("fleet", "fleet", "Claude: Audit runner labels", "Done", "12m", "server", unread = true),
        project("design", "design system", "tokens-v2", "", "2h"),
        project("blog", "blog", "main", "", "1d"),
        project("release", "release 0.64", "release/0.64", "", "3d", group = "Development", pinnedInGroup = true),
        project("docs", "docs", "main", "", "4d", offline = true),
        project("archive", "archive", "archive", "", "1w", offline = true),
        project("tools", "tools", "main", "", "1w", offline = true),
    )

    // The overview fixture uses the same three tabs as the iOS demo. Other
    // fixtures retain the simulator, sharing and terminal chat for their tests.
    fun overviewItem(row: WsItem): WsItem {
        if (row.id != "cmux") return row
        val tabs = row.tabs.filter { it.kind in setOf("agent", "terminal", "browser") }
            .map { tab ->
                if (tab.kind == "browser") tab.copy(
                    title = "SwiftUI | Apple Developer Documentation",
                    url = "https://developer.apple.com/documentation/swiftui",
                ) else tab
            }
        return row.copy(mac = "Aziz’s Mac Studio", tabs = tabs, active = tabs.firstOrNull()?.id)
    }

    fun withTabGroup(rows: List<WsItem>): List<WsItem> = rows.map { row ->
        if (row.id != "cmux") row else row.copy(tabs = row.tabs.mapIndexed { i, tab ->
            if (i < 3) tab.copy(group = "Development", groupId = "demo-group", groupColor = "blue",
                groupIcon = "terminal", screenLabel = "Main")
            else tab.copy(screenLabel = "Preview")
        })
    }

    private fun project(
        id: String, title: String, task: String, status: String, age: String, icon: String = "",
        waiting: Boolean = false, unread: Boolean = false, busy: Boolean = false, offline: Boolean = false,
        group: String? = null, archived: Boolean = false, pinnedInGroup: Boolean = false,
    ): WsItem {
        val mac = macs.first { it.online != offline }
        val tabs = buildList {
            if (status.isNotEmpty()) add(WsTab("$id-agent", task, "agent", unread = waiting))
            add(WsTab("$id-terminal", "zsh", "terminal"))
            if (id == "cmux") {
                add(WsTab("$id-browser", "Preview", "browser"))
                add(WsTab("$id-stream-browser", "On Mac", "stream-browser"))
                add(WsTab("$id-simulator", "iPhone 17", "simulator"))
                add(WsTab("$id-screen-sharing", "Demo desktop", "screen-sharing"))
                add(WsTab("$id-terminal-chat", "Terminal chat", "terminal-chat"))
            }
        }.map { tab ->
            if (id != "cmux") tab else tab.copy(pane = when (tab.kind) {
                "agent", "terminal", "browser" -> "1"
                "stream-browser", "simulator" -> "2"
                else -> "3"
            })
        }
        return WsItem(
            id, title, mac.id, mac.name, tabs, tabs.first().id, branch = if (status.isEmpty()) task else "main",
            task = task, status = status, age = age, waiting = waiting, unread = unread, busy = busy,
            offline = offline, group = group, archived = archived, pinnedInGroup = pinnedInGroup,
            icon = icon, folder = "~/code/$id",
            lastActivityAt = -(age.dropLast(1).toLong() * when (age.last()) {
                'h' -> 60L
                'd' -> 1440L
                'w' -> 10080L
                else -> 1L
            }),
        )
    }

    fun create(mac: WsMac, kind: String, directory: String = ""): WsItem {
        val id = UUID.randomUUID().toString()
        val title = when (kind) {
            "agent" -> "New Agent Chat"
            "browser" -> "New Tab"
            else -> "zsh"
        }
        val tab = WsTab("$id-$kind", title, kind)
        return WsItem(
            id, directory.substringAfterLast('/').ifEmpty { "New Workspace" },
            mac.id, mac.name, listOf(tab), tab.id, age = "now", folder = directory, lastActivityAt = 0L,
        )
    }

    fun duplicate(row: WsItem, terminalsOnly: Boolean): WsItem {
        val id = UUID.randomUUID().toString()
        val tabs = row.tabs.filter { !terminalsOnly || it.kind !in setOf("browser", "stream-browser") }
            .mapIndexed { i, tab -> tab.copy(id = "$id-$i") }
        return row.copy(
            id = id, name = row.name + " copy", age = "now", lastActivityAt = 0L, waiting = false, unread = false,
            tabs = tabs, active = tabs.firstOrNull()?.id,
        )
    }
}

internal fun WorkspaceSource.applyDemoAction(
    action: String,
    value: String,
    row: WsItem?,
    mac: WsMac,
    group: String?,
): WsItem? {
    check(demo)
    val members = rows.filter { it.macId == mac.id }
    val local = row?.let { target -> members.firstOrNull { it.id == target.id } }
    fun update(fields: (WsItem) -> WsItem) {
        rows = rows.map { if (it == local) fields(it) else it }
    }
    fun add(new: WsItem, index: Int = 0): WsItem {
        rows = rows.toMutableList().apply { add(index.coerceIn(0, size), new) }
        return new
    }
    fun arrange(order: List<WsItem>) {
        val next = order.iterator()
        rows = rows.map { if (it.macId == mac.id) next.next() else it }
    }
    fun remove(close: Collection<WsItem>) {
        val removals = close.toSet()
        rows = rows.filterNot { it in removals }
        forgetWorkspaces(close)
    }
    when (action) {
        "create", "directory", "agent-directory", "agent-harness" -> {
            val directory = if (action.endsWith("directory")) value else ""
            val kind = when {
                action.startsWith("agent-") -> "agent"
                value in workspaceKinds && action == "create" -> value
                else -> "terminal"
            }
            return add(WorkspaceDemo.create(mac, kind, directory))
        }
        "agent-session" -> {
            val created = WorkspaceDemo.create(mac, "agent")
            return add(created.copy(tabs = created.tabs.map { it.copy(agentSession = value) }))
        }
        "placement" -> {
            val anchor = requireNotNull(local)
            val position = when (value) {
                "above" -> rows.indexOf(anchor)
                "below" -> rows.indexOf(anchor) + 1
                "top" -> rows.indexOf(members.first())
                "bottom" -> rows.indexOf(members.last()) + 1
                else -> error("Unknown placement")
            }
            val beside = value == "above" || value == "below"
            return add(WorkspaceDemo.create(mac, "terminal").copy(
                group = anchor.group.takeIf { beside }, groupId = anchor.groupId.takeIf { beside },
                pinned = beside && anchor.pinned,
            ), position)
        }
        "duplicate", "duplicate-terminals" -> return add(
            WorkspaceDemo.duplicate(requireNotNull(local), action == "duplicate-terminals"),
            rows.indexOf(local) + 1,
        )
        "close" -> remove(listOf(requireNotNull(local)))
        "rename" -> update { it.copy(name = value) }
        "clear-name" -> update { it.copy(name = it.folder.substringAfterLast('/').ifBlank { "Workspace" }) }
        "pin", "unpin" -> update {
            val pin = action == "pin"
            it.copy(pinned = pin && it.group == null, pinnedInGroup = pin && it.group != null,
                archived = it.archived && !pin)
        }
        "archive" -> update { it.copy(archived = !it.archived, pinnedInGroup = false) }
        "unread", "read" -> update { it.copy(unread = action == "unread") }
        "color" -> update { it.copy(color = demoSwatch(value)) }
        "icon" -> update { it.copy(icon = value) }
        "clear-colors" -> rows = rows.map { if (it.macId == mac.id) it.copy(color = null) else it }
        "move" -> {
            val target = requireNotNull(local)
            val container = workspaceContainer(members, target)
            val order = if (value == "up" || value == "down") container.stepRows() else container
            val from = order.indexOf(target)
            val to = workspaceMoveIndex(order, from, value)
            if (from == to) return null
            val next = order.toMutableList().apply { add(to, removeAt(from)) }.iterator()
            val keys = order.mapTo(mutableSetOf()) { it.id }
            arrange(members.map { if (it.id in keys) next.next() else it })
        }
        "sort" -> {
            val containers = members.filterNot { it.isHome || it.pinned }.groupBy { it.containerKey() }
                .mapValues { (_, siblings) -> sortWorkspaceRows(siblings, value).iterator() }
            arrange(members.map { if (it.isHome || it.pinned) it else containers.getValue(it.containerKey()).next() })
        }
        "merge" -> {
            val from = requireNotNull(local)
            val into = members.first { it.id == value && it != from }
            remove(listOf(from))
            rows = rows.map { if (it == into) it.copy(tabs = it.tabs + from.tabs) else it }
        }
        "bulk" -> {
            val confirmed = members.workspaceMenuOrder()
            remove(workspaceBulkTargets(confirmed, confirmed.indexOf(requireNotNull(local)), value))
        }
        "group-create", "group-move" -> {
            if (value.isNotEmpty() && value !in groups) groups += value
            update { it.copy(group = value.takeIf { it.isNotBlank() }, groupId = null,
                pinnedInGroup = false, pinned = false) }
        }
        "group-rename" -> {
            groups = groups.map { if (it == group) value else it }
            rows = rows.map { if (it.macId == mac.id && it.group == group) it.copy(group = value) else it }
        }
        "group-new" -> return add(WorkspaceDemo.create(mac, "terminal").copy(group = group))
        "group-delete", "group-ungroup" -> {
            require(group != null)
            groups -= group
            rows = rows.map { if (it.macId == mac.id && it.group == group)
                it.copy(group = null, groupId = null, pinnedInGroup = false) else it }
        }
        "group-close" -> remove(members.filter { it.group == group })
        "group-close-others" -> remove(members.filter { it.group != null && it.group != group })
        "group-duplicate" -> {
            val copy = "$group copy"
            groups += copy
            rows += members.filter { it.group == group }.map { WorkspaceDemo.duplicate(it, false).copy(group = copy) }
        }
        "group-color" -> rows = rows.map {
            if (it.macId == mac.id && it.group == group) it.copy(color = demoSwatch(value)) else it
        }
        else -> error("This action is unavailable in the demo.")
    }
    return null
}

private fun demoSwatch(value: String): Long? = value.removePrefix("#").toLongOrNull(16)?.or(0xff000000L)
