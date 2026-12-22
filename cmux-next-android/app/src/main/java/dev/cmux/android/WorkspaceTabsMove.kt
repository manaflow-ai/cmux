package dev.cmux.android

import org.json.JSONObject
import java.net.URI
import java.util.UUID

internal fun WsItem.moveDestinations(rows: List<WsItem>): List<WsItem> =
    rows.filter { it.id != id && it.macId == macId && !it.isHome && !it.offline }

internal fun WsItem.promotedName(tab: WsTab): String? {
    fun clean(value: String?) = value?.lineSequence()?.firstOrNull()?.trim()?.take(80)?.ifBlank { null }
    if (tabs.size == 1) clean(name)?.takeUnless { it.matches(Regex("workspace-[0-9]+")) }?.let { return it }
    val title = clean(tab.title)
    return when (tab.kind) {
        "browser", "stream-browser" -> title?.takeUnless { it == "Browser" || it == tab.url }
            ?: clean(runCatching { URI(tab.url.orEmpty()).host?.removePrefix("www.") }.getOrNull())
        "terminal" -> {
            val shells = setOf("zsh", "bash", "fish", "sh", "nu", "dash", "ksh", "tcsh", "pwsh", "login", "Terminal")
            title?.takeUnless { it.removePrefix("-") in shells }
                ?: clean(folder.trimEnd('/').substringAfterLast('/'))?.takeUnless { it == "~" }
        }
        else -> title
    }
}

/** A stale picker must never select another workspace with the same name or
 * address a reused daemon surface. Both identities come from one fresh list. */
internal fun WsItem.requireMoveSource(tab: WsTab, rows: List<WsItem>): WsItem {
    val current = rows.singleOrNull { it.sameDaemonRow(this) } ?: throw LiveError("stale_workspace")
    if (current.offline || current.tabs.none {
            it.id == tab.id && it.surface == tab.surface && it.publicId == tab.publicId &&
                it.pane == tab.pane && it.kind == tab.kind && it.agentSession == tab.agentSession
        }) throw LiveError("stale_tab")
    return current
}

internal suspend fun LiveSession.moveWorkspaceTab(source: WsItem, tab: WsTab, destination: WsItem?) {
    if (source.offline || source.isHome) throw LiveError("offline")
    val surface = tab.surface?.toLongOrNull() ?: throw LiveError("missing_surface")
    withDaemon(source.macId) { daemon ->
        val records = daemonRows(daemon, source.macId).mapNotNull { raw ->
            daemonWorkspace(raw)?.let { it to raw }
        }
        val rows = records.map { it.first }
        val current = source.requireMoveSource(tab, rows)
        val params = JSONObject().put("surface", surface)
        if (destination == null) {
            current.promotedName(tab)?.let { params.put("name", it) }
            daemon.request("move-tab-to-new-workspace", params)
        } else {
            val target = current.moveDestinations(rows).singleOrNull { it.sameDaemonRow(destination) }
                ?: throw LiveError("stale_workspace")
            val number = records.single { it.first == target }.second.getLong("id")
            daemon.request("move-tab-to-workspace", params.put("workspace", number))
        }
    }
}

/** Keep the review account independent of any authenticated daemon connection. */
internal fun WorkspaceSource.moveDemoTab(source: WsItem, tab: WsTab, destination: WsItem?): WsItem {
    check(demo)
    val original = source.requireMoveSource(tab, rows)
    val target = if (destination == null) {
        WsItem(UUID.randomUUID().toString(), original.promotedName(tab) ?: "New Workspace",
            original.macId, original.mac, emptyList(), folder = original.folder, age = "now")
    } else original.moveDestinations(rows).singleOrNull { it.sameDaemonRow(destination) }
        ?: throw LiveError("stale_workspace")
    if (target.tabs.any { it.id == tab.id }) throw LiveError("stale_tab")
    val anchor = target.tabs.firstOrNull { it.id == target.active } ?: target.tabs.firstOrNull()
    val landed = target.insertingTab(tab.copy(pane = anchor?.pane, panePublicId = anchor?.panePublicId,
        screenLabel = anchor?.screenLabel, group = null, groupId = null, groupColor = null, groupIcon = null, groupState = null))
    val remaining = original.tabs.filterNot { it.id == tab.id }
    val surviving = original.copy(tabs = remaining,
        active = source.active?.takeIf { id -> remaining.any { it.id == id } })
    rows = buildList {
        for (row in this@moveDemoTab.rows) {
            when (row) {
                original -> {
                    if (remaining.isNotEmpty()) add(surviving)
                    if (destination == null) add(landed)
                }
                target -> add(landed)
                else -> add(row)
            }
        }
    }
    val from = localTabs[original.macId to original.id]
    from?.agents?.remove(tab.id)?.let { config ->
        localTabs.getOrPut(landed.macId to landed.id) { WorkspaceLocalTabs() }.agents[tab.id] = config
    }
    rememberTab(surviving)
    rememberTab(landed)
    return landed
}
