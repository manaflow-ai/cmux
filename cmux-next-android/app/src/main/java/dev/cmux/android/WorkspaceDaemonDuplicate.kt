package dev.cmux.android

import kotlinx.coroutines.CancellationException
import org.json.JSONObject
import kotlin.math.abs

/** Copy folder changes and URLs, never a live process or agent session. */
internal data class CopyTab(val line: String? = null, val url: String? = null)

internal sealed class CopyNode {
    data class Pane(val tabs: List<CopyTab>) : CopyNode()
    data class Split(val dir: String, val ratio: Double, val a: CopyNode, val b: CopyNode) : CopyNode()
}

internal data class CopyColumn(val width: Double?, val root: CopyNode)

private fun JSONObject.objects(key: String): List<JSONObject> {
    val items = optJSONArray(key) ?: return emptyList()
    return List(items.length()) { items.getJSONObject(it) }
}

private fun stacked(panes: List<CopyNode>): CopyNode? {
    if (panes.size > 64) throw LiveError("invalid_layout")
    var tree = panes.lastOrNull() ?: return null
    for (i in panes.lastIndex - 1 downTo 0) {
        tree = CopyNode.Split("down", 1.0 / (panes.size - i), panes[i], tree)
    }
    return tree
}

private fun capture(
    node: JSONObject,
    panes: Map<Long, CopyNode>,
    depth: Int = 0,
): CopyNode? {
    if (depth > 64) throw LiveError("invalid_layout")
    return when (node.text("type")) {
        "leaf" -> panes[node.getLong("pane")]
        "stack" -> {
            val slots = node.getJSONArray("panes")
            stacked((0 until slots.length()).mapNotNull { panes[slots.getLong(it)] })
        }
        "split" -> {
            val left = capture(node.getJSONObject("a"), panes, depth + 1)
            val right = capture(node.getJSONObject("b"), panes, depth + 1)
            val dir = node.text("dir")?.takeIf { it == "down" || it == "right" }
                ?: throw LiveError("invalid_layout")
            val ratio = node.optDouble("ratio", 0.5).takeIf { it > 0.0 && it < 1.0 } ?: 0.5
            if (left == null || right == null) left ?: right else CopyNode.Split(dir, ratio, left, right)
        }
        else -> throw LiveError("invalid_layout")
    }
}

/** LiveWorkspaceDuplicate on iOS reads each screen's scrolling columns, or
 * its single split tree. Discarded tabs collapse only their own empty branches. */
internal fun workspaceCopyPlan(workspace: JSONObject, browsers: Boolean): List<List<CopyColumn>> {
    var firstFolder: String? = null
    val screens = workspace.objects("screens").mapNotNull { screen ->
        val panes = mutableMapOf<Long, CopyNode>()
        for (pane in screen.objects("panes")) {
            if (pane.optBoolean("dead")) continue
            val tabs = pane.objects("tabs").mapNotNull { tab ->
                val cwd = tab.text("cwd")
                if (firstFolder == null && cwd?.startsWith("/") == true) firstFolder = cwd
                when (tab.text("kind")) {
                    "pty", "remote-terminal" -> CopyTab(line = workspaceDirectoryLine(cwd.orEmpty()))
                    "browser" -> if (browsers && !tab.optBoolean("dead")) {
                        tab.text("url")?.let { CopyTab(url = it) }
                    } else null
                    else -> null
                }
            }
            if (tabs.isNotEmpty()) panes[pane.getLong("id")] = CopyNode.Pane(tabs)
        }
        val columns = screen.objects("columns")
        val roots = if (columns.isEmpty()) {
            val layout = screen.optJSONObject("layout")
            val tree = if (layout == null) stacked(panes.values.toList()) else capture(layout, panes)
            listOfNotNull(tree?.let { CopyColumn(null, it) })
        } else columns.mapNotNull kept@{ column ->
            if (!column.isNull("dock")) return@kept null
            val tree = column.optJSONObject("layout")?.let { capture(it, panes) }
                ?: return@kept null
            CopyColumn(column.optDouble("width").takeIf { it.isFinite() && it > 0 }, tree)
        }
        roots.takeIf { it.isNotEmpty() }
    }
    if (screens.isNotEmpty()) return screens
    val terminal = CopyTab(line = workspaceDirectoryLine(firstFolder.orEmpty()))
    return listOf(listOf(CopyColumn(null, CopyNode.Pane(listOf(terminal)))))
}

private fun JSONObject.copyAddress(): JSONObject = text("key")?.let { JSONObject().put("key", it) }
    ?: JSONObject().put("workspace", getLong("id"))

private suspend fun LiveDaemon.currentCopy(ws: WsItem): JSONObject =
    daemonRows(this, ws.macId).singleOrNull { daemonWorkspace(it)?.sameDaemonRow(ws) == true }
        ?: throw LiveError("stale_workspace")

private class WorkspaceBuilder(
    private val daemon: LiveDaemon,
    private val created: WsItem,
) {
    private val ownedSurfaces = mutableSetOf<Long>()

    private suspend fun open(method: String, params: JSONObject): Long =
        daemon.request(method, params).createdSurface().also { ownedSurfaces.add(it) }

    private suspend fun paneFor(surface: Long): Long {
        val item = daemonWorkspace(daemon.currentCopy(created)) ?: throw LiveError("stale_workspace")
        return item.tabs.singleOrNull { it.surface == surface.toString() }?.pane?.toLongOrNull()
            ?: throw LiveError("missing_pane")
    }

    suspend fun fill(plan: List<List<CopyColumn>>, initial: Long) {
        ownedSurfaces.add(initial)
        for ((screen, columns) in plan.withIndex()) {
            var previous: Long? = null
            for (column in columns) {
                val surface = when {
                    previous != null -> {
                        val placement = JSONObject().put("pane", previous)
                        column.width?.let { placement.put("width", it) }
                        open("new-pane-right", placement)
                    }
                    screen > 0 -> {
                        val id = daemon.currentCopy(created).getLong("id")
                        open("new-screen", JSONObject().put("workspace", id))
                    }
                    else -> initial
                }
                val pane = paneFor(surface)
                fillPane(column.root, pane, surface)
                previous = pane
            }
        }
        val screens = daemon.currentCopy(created).objects("screens")
        for ((screen, columns) in screens.zip(plan)) {
            val built = screen.objects("columns").filter { it.isNull("dock") }.ifEmpty { listOf(screen) }
            for ((column, source) in built.zip(columns)) {
                column.optJSONObject("layout")?.let { applyRatios(source.root, it) }
            }
        }
    }

    private suspend fun fillPane(node: CopyNode, pane: Long, initial: Long) {
        when (node) {
            is CopyNode.Split -> {
                val surface = open("split", JSONObject().put("pane", pane).put("dir", node.dir))
                val second = paneFor(surface)
                fillPane(node.a, pane, initial)
                fillPane(node.b, second, surface)
            }
            is CopyNode.Pane -> {
                for ((index, tab) in node.tabs.withIndex()) {
                    val placement = JSONObject().put("pane", pane)
                    if (tab.url != null) {
                        open("new-browser-tab", placement.put("url", tab.url))
                    } else {
                        val surface = if (index == 0) initial else open("new-tab", placement)
                        if (tab.line != null) {
                            daemon.request("send", JSONObject().put("surface", surface).put("text", tab.line))
                        }
                    }
                }
                // The pane must retain a tab throughout the replacement.
                if (node.tabs.first().url != null) {
                    daemon.request("close-surface", JSONObject().put("surface", initial))
                    ownedSurfaces.remove(initial)
                }
            }
        }
    }

    private suspend fun applyRatios(source: CopyNode, layout: JSONObject) {
        if (source !is CopyNode.Split || layout.text("type") != "split" || layout.text("dir") != source.dir) return
        if (abs(source.ratio - layout.optDouble("ratio", 0.5)) > 0.001) {
            daemon.request("set-split-ratio", JSONObject().put("split", layout.getLong("split")).put("ratio", source.ratio))
        }
        applyRatios(source.a, layout.getJSONObject("a"))
        applyRatios(source.b, layout.getJSONObject("b"))
    }

    suspend fun discardPartial() {
        val row = daemon.currentCopy(created)
        // A concurrent edit on the Mac must not be destroyed on rollback.
        val tabs = row.objects("screens").flatMap { it.objects("panes") }.flatMap { it.objects("tabs") }
        if (tabs.all { it.getLong("surface") in ownedSurfaces }) {
            daemon.request("close-workspace", row.copyAddress())
        }
    }
}

internal suspend fun duplicateWorkspace(daemon: LiveDaemon, source: WsItem, browsers: Boolean): WsItem {
    val original = daemon.currentCopy(source)
    val features = daemonCapabilities(daemon.request("identify"))
    val pages = browsers && ("browser-stream-v1" in features || "removal-v1" !in features)
    val plan = workspaceCopyPlan(original, pages)
    val first = daemon.request("new-workspace", JSONObject().put("name", source.name)).createdSurface()
    val created = daemon.createdRow(source.macId, first)
    if (created.id == source.id || created.generation != source.generation || created.session != source.session) {
        throw LiveError("stale_workspace")
    }
    val builder = WorkspaceBuilder(daemon, created)
    try {
        builder.fill(plan, first)
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        try {
            builder.discardPartial()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // The original failure still describes why the duplicate did not finish.
        }
        throw error
    }
    val metadata = daemon.currentCopy(created).copyAddress()
    original.text("color")?.let { metadata.put("color", it) }
    original.text("icon")?.let { metadata.put("icon", it) }
    if (metadata.has("color") || metadata.has("icon")) {
        daemon.request("set-workspace-metadata", metadata)
    }
    return daemonWorkspace(daemon.currentCopy(created)) ?: throw LiveError("stale_workspace")
}
