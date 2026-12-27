package dev.cmux.android

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import org.json.JSONObject
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlin.random.Random

/** Layout geometry for the diagram. A live workspace only displays the Mac's tree. */
internal sealed interface PaneNode {
    /** A stack displays its expanded pane while resize labels and menus include every member. */
    data class Leaf(val id: String, val members: List<String> = listOf(id)) : PaneNode
    data class Split(
        val vertical: Boolean,
        val first: PaneNode,
        val second: PaneNode,
        val percent: Int = 50,
        val split: Long? = null,
        val ratio: Double = percent / 100.0,
    ) : PaneNode {
        fun stepped(steps: Int): Split {
            val next = (ratio * 20 + steps).roundToInt().coerceIn(2, 18) * 5
            return copy(percent = next, ratio = next / 100.0)
        }

        fun canStep(steps: Int): Boolean = abs(stepped(steps).ratio - ratio) >= .001

        fun equalShare(): Double = first.span(vertical).toDouble() / span(vertical)
    }

    fun ids(): List<String> = when (this) {
        is Leaf -> members
        is Split -> first.ids() + second.ids()
    }

    fun swapsFor(id: String): Set<String> {
        if (this !is Split) return emptySet()
        return when (id) {
            in first.ids() -> first.swapsFor(id) + if (vertical) "down" else "right"
            in second.ids() -> second.swapsFor(id) + if (vertical) "up" else "left"
            else -> emptySet()
        }
    }

    fun splits(): List<Split> = when (this) {
        is Leaf -> emptyList()
        is Split -> listOf(this) + first.splits() + second.splits()
    }

    fun keep(ids: Set<String>): PaneNode? = when (this) {
        is Leaf -> members.filter { it in ids }.takeIf { it.isNotEmpty() }?.let {
            Leaf(if (id in it) id else it.first(), it)
        }
        is Split -> {
            val a = first.keep(ids)
            val b = second.keep(ids)
            if (a == null) b else if (b == null) a else copy(first = a, second = b)
        }
    }

    fun replacing(change: (PaneNode) -> PaneNode?): PaneNode = change(this) ?: when (this) {
        is Leaf -> this
        is Split -> copy(first = first.replacing(change), second = second.replacing(change))
    }

    fun span(vertical: Boolean): Int =
        if (this is Split && this.vertical == vertical) first.span(vertical) + second.span(vertical) else 1

    fun equalized(): PaneNode = when (this) {
        is Leaf -> this
        is Split -> copy(
            first = first.equalized(), second = second.equalized(),
            percent = (100 * equalShare()).roundToInt(),
            ratio = equalShare(),
        )
    }
}

internal data class PaneView(
    val root: PaneNode?,
    val focus: String?,
    val names: Map<String, String> = emptyMap(),
    val zoomed: Set<String> = emptySet(),
    val shown: Set<String> = emptySet(),
    val screen: String? = null,
    val screens: Map<String, String> = emptyMap(),
    val customNames: Map<String, String> = names,
    val tabCounts: Map<String, Int> = emptyMap(),
    val screenLayouts: Map<String, PaneNode> = emptyMap(),
    val screenNames: Map<String, String> = emptyMap(),
    val dividers: List<PaneNode.Split> = root?.splits().orEmpty(),
    val autoSplit: Pair<String, String>? = root?.let { listOf(WorkingArea(it, 16.0, 10.0)).largestPane(names.keys) },
) {
    fun swapsFor(id: String): Set<String> = screens[id]?.let { screenLayouts[it] }?.swapsFor(id).orEmpty()

    fun heading(id: String): String {
        val screenName = screens[id]?.let { screenNames[it] }
        return if (screenName == null) title(id) else "$screenName · ${title(id)}"
    }

    fun title(id: String) = names[id]?.takeIf { it.isNotBlank() } ?: "Pane ${names.keys.indexOf(id) + 1}"
}

private const val DEMO_FIRST = "1"
internal fun WsTab.demoPane() = pane ?: DEMO_FIRST

/** Demo geometry and undo belong to the current team, Mac and workspace. Measuring
 * or recomposing neighbouring agent tabs must never persist state or cause invalidation. */
internal class WorkspacePaneMemory {
    private data class Edit(val before: PaneView, val tabs: List<WsTab>, val after: List<WsTab>, val active: String?)
    private var layout by mutableStateOf<PaneView?>(null)
    private var history by mutableStateOf(emptyList<Edit>())

    fun project(ws: WsItem): PaneView {
        val groups = ws.tabs.groupBy { it.demoPane() }
        val last = layout
        var root = last?.root?.keep(groups.keys)
        // The three-pane review scene uses a primary column and two stacked neighbours.
        if (root == null && groups.keys == setOf("1", "2", "3")) {
            root = PaneNode.Split(false, PaneNode.Leaf("1"),
                PaneNode.Split(true, PaneNode.Leaf("2"), PaneNode.Leaf("3")))
        }
        val present = root?.ids().orEmpty().toSet()
        for (id in groups.keys - present) {
            val leaf = PaneNode.Leaf(id)
            root = root?.let { PaneNode.Split(false, it, leaf) } ?: leaf
        }
        val selected = ws.tabs.firstOrNull { it.id == ws.active }?.demoPane()
        val names = root?.ids().orEmpty().associateWith { last?.names?.get(it).orEmpty() }
        val shown = groups.values.map { group -> (group.find { it.id == ws.active } ?: group.first()).id }
        return PaneView(root, selected ?: names.keys.firstOrNull(), names,
            last?.zoomed.orEmpty().intersect(groups.keys), shown.toSet())
    }

    fun edit(ws: WsItem, next: PaneView, changed: WsItem) {
        val before = project(ws)
        if (before == next && ws == changed) return
        val entry = Edit(before, ws.tabs, changed.tabs, ws.active)
        history = (if (canUndo(ws)) history.takeLast(19) else emptyList()) + entry
        layout = next
    }

    fun canUndo(ws: WsItem) = history.lastOrNull()?.after == ws.tabs

    fun undo(ws: WsItem): WsItem? {
        if (!canUndo(ws)) return null
        val entry = history.last()
        history = history.dropLast(1)
        layout = entry.before
        return ws.copy(tabs = entry.tabs, active = entry.active)
    }
}

private fun JSONObject.paneNumber(name: String): String? = when (val value = opt(name)) {
    is Int -> value.takeIf { it >= 0 }?.toString()
    is Long -> value.takeIf { it >= 0 }?.toString()
    else -> null
}

private fun paneTree(json: JSONObject?, ids: Set<String>, depth: Int = 0): PaneNode? {
    if (json == null || depth >= 48) return null
    return when (json.optString("type")) {
        "leaf" -> json.paneNumber("pane")?.takeIf(ids::contains)?.let { PaneNode.Leaf(it) }
        "stack" -> {
            val panes = json.optJSONArray("panes") ?: return null
            val kept = (0 until panes.length()).mapNotNull { (panes.opt(it) as? Number)?.toLong()?.toString() }
                .filter { it in ids }
            (json.paneNumber("expanded")?.takeIf { it in kept } ?: kept.firstOrNull())?.let { PaneNode.Leaf(it, kept) }
        }
        "split" -> {
            if (json.optString("dir") !in listOf("right", "down")) return null
            val a = paneTree(json.optJSONObject("a"), ids, depth + 1)
            val b = paneTree(json.optJSONObject("b"), ids, depth + 1)
            val ratio = json.optDouble("ratio", .5).takeIf { it.isFinite() } ?: .5
            if (a == null) b else if (b == null) a else PaneNode.Split(
                json.optString("dir") == "down", a, b, (100 * ratio).roundToInt().coerceIn(0, 100),
                split = json.paneNumber("split")?.toLongOrNull(), ratio = ratio.coerceIn(0.0, 1.0),
            )
        }
        else -> null
    }
}

internal fun livePaneView(ws: WsItem, rows: List<JSONObject>): PaneView {
    val row = rows.singleOrNull { raw ->
        raw.text("macId") == ws.macId && (raw.text("key") ?: raw.paneNumber("id")?.let { "w$it" }) == ws.id &&
            raw.text("registry_id") == ws.session && raw.text("generation") == ws.generation &&
            raw.text("resource_id") == ws.publicId
    }
    val screens = row?.workspaceEntries("screens").orEmpty()
    val active = screens.firstOrNull { it.optBoolean("active") } ?: screens.firstOrNull()
    val names = linkedMapOf<String, String>()
    val screenIds = mutableMapOf<String, String>()
    val customNames = mutableMapOf<String, String>()
    val tabCounts = mutableMapOf<String, Int>()
    val zoomed = mutableSetOf<String>()
    val shown = mutableSetOf<String>()
    val tabs = ws.tabs.groupBy { it.pane }
    val screenNames = mutableMapOf<String, String>()
    for (screen in screens) {
        if (screens.size > 1) screen.paneNumber("id")?.let { id ->
            screen.text("name")?.let { screenNames[id] = it }
        }
        var index = 0
        for (pane in screen.workspaceEntries("panes")) {
            if (pane.optBoolean("dead")) continue
            val id = pane.paneNumber("id") ?: continue
            screen.paneNumber("id")?.let { screenIds[id] = it }
            customNames[id] = pane.text("name").orEmpty()
            tabCounts[id] = pane.optJSONArray("tabs")?.length() ?: 0
            index++
            names[id] = pane.text("name") ?: "Pane $index"
            if (screen.paneNumber("zoomed_pane") == id) zoomed += id
            val surface = pane.optJSONArray("tabs")?.optJSONObject(pane.optInt("active_tab", -1))
                ?.paneNumber("surface") ?: continue
            tabs[id]?.find { it.surface == surface }?.let { shown += it.id }
        }
    }
    val screen = active?.paneNumber("id")
    val ids = if (screen == null) names.keys else screenIds.filterValues { it == screen }.keys
    val screenLayouts = screens.mapNotNull { target ->
        val id = target.paneNumber("id") ?: return@mapNotNull null
        val tree = paneTree(target.optJSONObject("layout"), screenIds.filterValues { it == id }.keys)
        tree?.let { id to it }
    }.toMap()
    val root = if (screen == null) paneTree(active?.optJSONObject("layout"), ids) else screenLayouts[screen]
    val areas = paneAreas(active, ids, root)
    val focus = active?.takeIf { it.optBoolean("active") }?.paneNumber("active_pane")?.takeIf { it in ids }
    return PaneView(root, focus, names, zoomed, shown, screen, screenIds, customNames, tabCounts, screenLayouts, screenNames,
        dividers = areas.flatMap { it.node.splits() }.filter { it.split != null },
        autoSplit = areas.largestPane(ids),
    )
}

private data class WorkingArea(val node: PaneNode, val width: Double, val height: Double, val docked: Boolean = false)

private fun List<WorkingArea>.largestPane(order: Set<String>): Pair<String, String>? {
    val frames = mutableMapOf<String, Pair<Double, Double>>()
    fun measure(node: PaneNode, width: Double, height: Double) {
        if (width <= 0 || height <= 0) return
        when (node) {
            is PaneNode.Leaf -> frames[node.id] = width to height
            is PaneNode.Split -> {
                val ratio = node.ratio.coerceIn(.05, .95)
                if (node.vertical) {
                    measure(node.first, width, height * ratio)
                    measure(node.second, width, height * (1 - ratio))
                } else {
                    measure(node.first, width * ratio, height)
                    measure(node.second, width * (1 - ratio), height)
                }
            }
        }
    }
    for (area in this) if (!area.docked) measure(area.node, area.width, area.height)
    var best: Pair<String, String>? = null
    var largest = 0.0
    for (id in order) {
        val (w, h) = frames[id] ?: continue
        if (best == null || w * h > largest + .0001) {
            best = id to if (w >= h) "right" else "down"
            largest = w * h
        }
    }
    if (best != null) return best
    val docked = filter { it.docked }.flatMap { it.node.ids() }.toSet()
    return order.firstOrNull { it !in docked }?.let { it to "right" }
}

/** With viewport columns the top-level tree is for display only. The real dividers
 * are the splits of each column's rows. Docks have dividers but are never new-pane targets. */
private fun paneAreas(screen: JSONObject?, ids: Set<String>, root: PaneNode?): List<WorkingArea> {
    val columns = screen?.workspaceEntries("columns").orEmpty()
    if (columns.isEmpty()) return listOfNotNull(root?.let { WorkingArea(it, 16.0, 10.0) })
    fun JSONObject.band() = optString("edge") in setOf("top", "bottom")
    fun JSONObject.share(key: String, default: Double) =
        optDouble(key, default).takeIf { it.isFinite() && it > 0 } ?: 0.0
    val docks = columns.mapNotNull { it.optJSONObject("dock") }
    val bands = docks.count { it.band() }
    var width = 16.0
    var height = 10.0
    for (column in columns) {
        val dock = column.optJSONObject("dock") ?: continue
        val share = column.share("width", 1.0)
        if (dock.band()) {
            height -= 10.0 * minOf(share, if (bands > 1) 1.0 / 3.0 else .5)
        } else if (dock.optString("mode") != "overlay") {
            width -= 16.0 * minOf(share, if (docks.size - bands > 1) .4 else .75)
        }
    }
    return columns.flatMap { column ->
        val docked = column.optJSONObject("dock") != null
        val w = width * column.share("width", 1.0)
        column.workspaceEntries("rows").ifEmpty { listOf(column) }.mapNotNull { row ->
            val node = paneTree(row.optJSONObject("layout"), ids) ?: return@mapNotNull null
            WorkingArea(node, w, height * row.share("height", 1000.0) / 1000.0, docked)
        }
    }
}

internal fun paneRatioEdits(
    before: PaneView, fresh: PaneView, divider: PaneNode.Split?, steps: Int, transaction: Int,
): List<JSONObject> {
    val current = fresh.dividers
    if (before.screen == null || before.screen != fresh.screen || before.dividers != current ||
        current.mapNotNull { it.split }.toSet().size != current.size
    ) throw LiveError("stale_layout")
    if (divider != null && (steps !in listOf(-1, 1) || divider !in current)) throw LiveError("stale_split")
    return current.mapNotNull { item ->
        if (divider != null && item != divider) return@mapNotNull null
        val target = if (divider == null) item.equalShare() else item.stepped(steps).ratio
        if (abs(target - item.ratio) < .001) return@mapNotNull null
        JSONObject().put("split", item.split).put("ratio", target).put("transaction", transaction)
    }
}

/** Refresh and issue on the same daemon connection. One transaction allows the
 * Mac to undo all changed ratios together, including a partially refused edit. */
internal suspend fun LiveSession.resizePanes(
    ws: WsItem, before: PaneView, divider: PaneNode.Split? = null, steps: Int = 0,
): Boolean {
    if (ws.isHome || ws.offline) throw LiveError("offline")
    return withDaemon(ws.macId) { daemon ->
        val raw = daemonRows(daemon, ws.macId)
        if (raw.mapNotNull { daemonWorkspace(it) }.singleOrNull { it.sameDaemonRow(ws) } == null) {
            throw LiveError("stale_workspace")
        }
        val fresh = livePaneView(ws, raw)
        val commands = paneRatioEdits(before, fresh, divider, steps, Random.nextInt(1, Int.MAX_VALUE))
        for (values in commands) daemon.request("set-split-ratio", values)
        commands.isNotEmpty()
    }
}
