package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.json.JSONObject
import java.net.URI
import java.util.UUID
import kotlin.math.roundToInt

/** Layout geometry for the diagram. A live workspace only displays the Mac's tree. */
internal sealed interface PaneNode {
    data class Leaf(val id: String) : PaneNode
    data class Split(
        val vertical: Boolean,
        val first: PaneNode,
        val second: PaneNode,
        val percent: Int = 50,
    ) : PaneNode {
        fun stepped(steps: Int) = copy(percent = (percent + 5 * steps).coerceIn(10, 90))
    }

    fun ids(): List<String> = when (this) {
        is Leaf -> listOf(id)
        is Split -> first.ids() + second.ids()
    }

    fun splits(): List<Split> = when (this) {
        is Leaf -> emptyList()
        is Split -> listOf(this) + first.splits() + second.splits()
    }

    fun keep(ids: Set<String>): PaneNode? = when (this) {
        is Leaf -> takeIf { id in ids }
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
            percent = (100f * first.span(vertical) / span(vertical)).roundToInt().coerceIn(10, 90),
        )
    }
}

internal data class PaneView(
    val root: PaneNode?,
    val focus: String?,
    val names: Map<String, String> = emptyMap(),
    val zoomed: Set<String> = emptySet(),
    val shown: Set<String> = emptySet(),
) {
    fun title(id: String) = names[id]?.takeIf { it.isNotBlank() } ?: "Pane ${names.keys.indexOf(id) + 1}"
}

private const val DEMO_FIRST = "1"
private fun WsTab.demoPane() = pane ?: DEMO_FIRST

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

private fun JSONObject.paneNumber(name: String) = (opt(name) as? Number)?.toLong()?.toString()

private fun JSONObject.paneObjects(name: String): List<JSONObject> {
    val values = optJSONArray(name) ?: return emptyList()
    return (0 until values.length()).mapNotNull(values::optJSONObject)
}

private fun paneTree(json: JSONObject?, ids: Set<String>, depth: Int = 0): PaneNode? {
    if (json == null || depth >= 48) return null
    return when (json.optString("type")) {
        "leaf" -> json.paneNumber("pane")?.takeIf(ids::contains)?.let { PaneNode.Leaf(it) }
        "stack" -> {
            val panes = json.optJSONArray("panes") ?: return null
            val kept = (0 until panes.length()).mapNotNull { (panes.opt(it) as? Number)?.toLong()?.toString() }
                .filter { it in ids }
            (json.paneNumber("expanded")?.takeIf { it in kept } ?: kept.firstOrNull())?.let { PaneNode.Leaf(it) }
        }
        "split" -> {
            val a = paneTree(json.optJSONObject("a"), ids, depth + 1)
            val b = paneTree(json.optJSONObject("b"), ids, depth + 1)
            val ratio = json.optDouble("ratio", .5).takeIf { it.isFinite() } ?: .5
            if (a == null) b else if (b == null) a else PaneNode.Split(
                json.optString("dir") == "down", a, b, (100 * ratio).roundToInt().coerceIn(5, 95),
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
    val screens = row?.paneObjects("screens").orEmpty()
    val active = screens.firstOrNull { it.optBoolean("active") }
    val names = linkedMapOf<String, String>()
    val zoomed = mutableSetOf<String>()
    val shown = mutableSetOf<String>()
    val tabs = ws.tabs.groupBy { it.pane }
    for (screen in screens) {
        val prefix = screen.text("name")?.takeIf { screens.size > 1 && it.isNotBlank() }?.let { "$it · " }.orEmpty()
        for (pane in screen.paneObjects("panes")) {
            if (pane.optBoolean("dead")) continue
            val id = pane.paneNumber("id") ?: continue
            names[id] = prefix + (pane.text("name")?.takeIf(String::isNotBlank) ?: "Pane ${names.size + 1}")
            if (screen.paneNumber("zoomed_pane") == id) zoomed += id
            val surface = pane.optJSONArray("tabs")?.optJSONObject(pane.optInt("active_tab", -1))
                ?.paneNumber("surface") ?: continue
            tabs[id]?.find { it.surface == surface }?.let { shown += it.id }
        }
    }
    return PaneView(paneTree(active?.optJSONObject("layout"), names.keys),
        active?.paneNumber("active_pane"), names, zoomed, shown)
}

@Composable
internal fun WorkspacePanePage(
    workspace: WsItem,
    onSelect: (WsTab) -> Unit,
    onClose: (WsTab) -> Unit,
    onMenu: (WsTab) -> Unit,
    onNew: () -> Unit,
    onBack: () -> Unit,
    content: @Composable (kind: String, tabId: String) -> Unit,
    onChange: (WsItem) -> Unit,
) {
    val source = workspaceSource()
    val demo = LocalDemo.current
    val editable = demo && !workspace.offline
    val prefs = LocalPrefs.current
    val memory = source.localTabs.getValue(workspace.macId to workspace.id).panes
    val view = if (demo) memory.project(workspace) else {
        val rows by LocalLive.current.workspaces.collectAsState()
        remember(workspace, rows) { livePaneView(workspace, rows) }
    }
    val ink = MaterialTheme.colorScheme
    var editing by remember { mutableStateOf<String?>(null) }
    var name by remember { mutableStateOf("") }
    var question by remember { mutableStateOf<String?>(null) }
    val groups = workspace.tabs.groupBy { if (demo) it.demoPane() else it.pane }
    val root = view.root
    val focused = view.focus
    val ids = view.names.keys.toList()
    val canClose = settingsMenuShown(prefs, "tab.Close")
    val canMove = settingsMenuShown(prefs, "tab.Move")
    val depthLimit = ids.size >= 32
    val zoom = if (demo) view.zoomed.singleOrNull() else null
    val preview = zoom?.let { groups[it]?.find { tab -> tab.id in view.shown } }

    fun commit(next: PaneView, changed: WsItem = workspace) {
        if (!editable) return
        memory.edit(workspace, next, changed)
        if (workspace != changed) onChange(changed)
    }
    fun focus(id: String) {
        val shown = groups[id]?.firstOrNull { it.id in view.shown } ?: return
        if (editable && workspace.active != shown.id) onChange(workspace.copy(active = shown.id))
        if (!demo) onSelect(shown)
    }
    fun split(id: String, side: String, moved: WsTab? = null) {
        if (root == null || depthLimit) return
        val newId = generateSequence(1) { it + 1 }.first { it.toString() !in ids }.toString()
        val newPane = PaneNode.Leaf(newId)
        val next = root.replacing { node ->
            if (node !is PaneNode.Leaf || node.id != id) null else {
                val before = side == "Left" || side == "Up"
                PaneNode.Split(side == "Up" || side == "Down",
                    if (before) newPane else node, if (before) node else newPane)
            }
        }
        val tab = moved?.copy(pane = newId)
            ?: WsTab("new-" + UUID.randomUUID(), "zsh", "terminal", pane = newId)
        val updated = if (moved != null) workspace.editTab(tab).copy(active = tab.id)
            else workspace.insertingTab(tab, groups[id]?.lastOrNull()?.id)
        commit(view.copy(root = next, zoomed = emptySet()), updated)
    }
    fun swap(id: String, other: String) {
        val next = root?.replacing { node ->
            when (node) {
                PaneNode.Leaf(id) -> PaneNode.Leaf(other)
                PaneNode.Leaf(other) -> PaneNode.Leaf(id)
                else -> null
            }
        }
        commit(view.copy(root = next))
    }
    fun changeZoom(id: String) {
        val next = if (zoom == id) emptySet() else setOf(id)
        val active = groups[id]?.firstOrNull { it.id in view.shown }?.id
        commit(view.copy(zoomed = next), workspace.copy(active = active ?: workspace.active))
    }
    if (preview != null && zoom != null && editable) {
        BackHandler { changeZoom(zoom) }
        Column(Modifier.fillMaxSize()) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = { changeZoom(zoom) }) { Icon(Icons.Default.ZoomInMap, "Unzoom Pane") }
                Text(view.title(zoom), Modifier.weight(1f), fontWeight = FontWeight.SemiBold)
                TextButton(onClick = { onSelect(preview) }) { Text("Open Tab") }
            }
            Box(Modifier.fillMaxSize()) { content(preview.kind, preview.id) }
        }
        return
    }
    val directions = listOf("Right", "Down", "Left", "Up")
    Column(Modifier.fillMaxSize().testTag("panes.screen")) {
        Row(Modifier.fillMaxWidth().padding(8.dp), verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = onBack) { Icon(Icons.Default.ChevronLeft, "Back") }
            Text("Panes", Modifier.weight(1f), color = ink.onBackground,
                style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
            if (editable) {
                PaneMenu("Layout", "panes.layout") { done ->
                    DropdownMenuItem({ Text("Undo Layout Change") }, enabled = memory.canUndo(workspace),
                        onClick = { done(); question = "undo" })
                    if (root is PaneNode.Split) {
                        DropdownMenuItem({ Text("Equalize Splits") },
                            onClick = { done(); commit(view.copy(root = root.equalized())) })
                    }
                }
                PaneMenu("Add Pane", "panes.add", Icons.Default.Add) { done ->
                    if (focused != null && !depthLimit) {
                        for (side in directions) {
                            DropdownMenuItem({ Text("Split $side") }, onClick = { done(); split(focused, side) })
                        }
                        DropdownMenuItem({ Text("New Pane") }, onClick = { done(); split(focused, "Down") })
                        DropdownMenuItem({ Text("New Column") }, onClick = { done(); split(focused, "Right") })
                    }
                    DropdownMenuItem({ Text("New Tab") }, onClick = { done(); onNew() })
                }
            }
        }
        if (ids.isEmpty()) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.padding(24.dp)) {
                    if (source.loading && !demo) {
                        CircularProgressIndicator(Modifier.testTag("panes.loading"))
                        Text("Loading panes from ${workspace.mac}…", Modifier.padding(top = 12.dp))
                    } else {
                        Icon(Icons.Default.Splitscreen, null, Modifier.size(42.dp), tint = ink.onSurfaceVariant)
                        Text("No Panes Yet", Modifier.padding(vertical = 10.dp), fontWeight = FontWeight.Bold)
                        Text("${workspace.mac} hasn’t listed this workspace’s panes.", color = ink.onSurfaceVariant)
                    }
                }
            }
            return@Column
        }
        LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(horizontal = 16.dp, vertical = 10.dp)) {
            if (root is PaneNode.Split) {
                item {
                    Surface(Modifier.fillMaxWidth().height(174.dp), shape = RoundedCornerShape(16.dp), color = ink.surface) {
                        PaneDiagram(root, view, Modifier.padding(12.dp).fillMaxSize(), ::focus)
                    }
                }
                if (editable) {
                    item { Text("Resize Pane", Modifier.padding(top = 20.dp, bottom = 8.dp), color = ink.onSurfaceVariant) }
                    items(root.splits()) { divider ->
                        PaneResize(divider, view) { steps ->
                            commit(view.copy(root = root.replacing { if (it === divider) divider.stepped(steps) else null }))
                        }
                    }
                    item { Text("Each step moves the divider by 5%.", Modifier.padding(top = 6.dp),
                        fontSize = 12.sp, color = ink.onSurfaceVariant) }
                }
            }
            items(ids, key = { it }) { id ->
                val tabs = groups[id].orEmpty()
                val title = view.title(id)
                Row(Modifier.heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(title, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis,
                        color = ink.onSurfaceVariant)
                    if (id in view.zoomed) PaneBadge("Zoomed")
                    if (id == focused) PaneBadge("Focused")
                    if (editable) {
                        PaneMenu("$title Actions", "panes.menu.$id") { done ->
                            if (!depthLimit) for (side in directions) {
                                DropdownMenuItem({ Text("Split $side") }, onClick = { done(); split(id, side) })
                            }
                            if (id != focused) DropdownMenuItem({ Text("Focus Pane") },
                                onClick = { done(); focus(id) })
                            if (ids.size > 1) {
                                DropdownMenuItem({ Text("Zoom Pane") }, onClick = { done(); changeZoom(id) })
                                for (other in ids - id) {
                                    DropdownMenuItem({ Text("Swap with ${view.title(other)}") },
                                        onClick = { done(); swap(id, other) })
                                }
                            }
                            DropdownMenuItem({ Text("Rename Pane…") },
                                onClick = { done(); name = view.names[id].orEmpty(); editing = id })
                            if (ids.size > 1 && canClose) DropdownMenuItem({ Text("Close Pane", color = ink.error) },
                                onClick = { done(); question = id })
                        }
                    }
                }
                Surface(Modifier.fillMaxWidth(), shape = RoundedCornerShape(16.dp), color = ink.surface) {
                    Column {
                        if (tabs.isEmpty()) Text("No tabs this phone shows", Modifier.padding(16.dp),
                            color = ink.onSurfaceVariant)
                        for (tab in tabs) key(tab.id) {
                            PaneTabRow(tab, tab.id in view.shown, onSelect, onMenu, editable) { done ->
                                if (canMove && tabs.size > 1 && !depthLimit) {
                                    for (side in directions) DropdownMenuItem({ Text("Move to New Split $side") },
                                        onClick = { done(); split(id, side, tab) })
                                }
                                if (canMove) for (other in ids - id) {
                                    DropdownMenuItem({ Text("Move to ${view.title(other)}") }, onClick = {
                                        done()
                                        val moved = workspace.editTab(tab.copy(pane = other))
                                        commit(view, moved)
                                    })
                                }
                                if (canClose) DropdownMenuItem({ Text("Close Tab", color = ink.error) },
                                    onClick = { done(); onClose(tab) })
                            }
                        }
                    }
                }
            }
        }
    }
    editing?.let { id ->
        AlertDialog(onDismissRequest = { editing = null }, title = { Text("Rename Pane") }, text = {
            Column {
                Text("Leave the name empty to clear it.")
                OutlinedTextField(name, { name = it }, singleLine = true,
                    modifier = Modifier.testTag("panes.rename.field"),
                    keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
            }
        }, confirmButton = {
            TextButton(onClick = {
                commit(view.copy(names = view.names + (id to name.trim())))
                editing = null
            }) { Text("Rename") }
        }, dismissButton = { TextButton(onClick = { editing = null }) { Text("Cancel") } })
    }
    question?.let { id ->
        val undo = id == "undo"
        AlertDialog(onDismissRequest = { question = null },
            title = { Text(if (undo) "Undo Layout Change?" else "Close ${view.title(id)}?") },
            text = { Text(if (undo) "This restores the previous layout and its tabs."
                else "This closes every tab in this pane, including running programs and agent sessions.") },
            confirmButton = {
                TextButton(onClick = {
                    question = null
                    if (undo) memory.undo(workspace)?.let(onChange) else {
                        val survivors = workspace.tabs.filterNot { it.demoPane() == id }
                        val active = survivors.find { it.id == workspace.active } ?: survivors.firstOrNull()
                        val kept = root?.keep((ids - id).toSet())
                        commit(view.copy(root = kept), workspace.copy(active = active?.id, tabs = survivors))
                    }
                }) { Text(if (undo) "Undo" else "Close", color = ink.error) }
            },
            dismissButton = { TextButton(onClick = { question = null }) { Text("Cancel") } })
    }
}

@Composable
private fun PaneMenu(
    title: String,
    tag: String,
    icon: ImageVector = Icons.Default.MoreHoriz,
    actions: @Composable (() -> Unit) -> Unit,
) {
    var open by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { open = true }, modifier = Modifier.testTag(tag)) { Icon(icon, title) }
        DropdownMenu(open, onDismissRequest = { open = false }) { actions { open = false } }
    }
}

@Composable
private fun PaneBadge(title: String) {
    val ink = MaterialTheme.colorScheme
    Text(title, Modifier.background(ink.onBackground.copy(alpha = .08f), RoundedCornerShape(10.dp))
        .padding(horizontal = 6.dp, vertical = 2.dp), fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
}

@Composable
private fun PaneResize(split: PaneNode.Split, layout: PaneView, change: (Int) -> Unit) {
    fun side(node: PaneNode): String {
        val ids = node.ids()
        return if (ids.size <= 2) ids.joinToString(", ", transform = layout::title)
        else "${layout.title(ids.first())} and ${ids.size - 1} more"
    }
    val title = side(split.first) + (if (split.vertical) " / " else " | ") + side(split.second)
    val label = if (split.vertical) "Top side" else "Left side"
    Surface(Modifier.fillMaxWidth().padding(vertical = 2.dp), shape = RoundedCornerShape(12.dp)) {
        Row(Modifier.padding(start = 14.dp, end = 6.dp, top = 6.dp, bottom = 6.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f).semantics { stateDescription = "${split.percent} percent" }) {
                Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text("$label ${split.percent}%", color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp)
            }
            IconButton(enabled = split.percent >= 15, onClick = { change(-1) }) {
                Icon(Icons.Default.Remove, "Decrease $label by 5%")
            }
            IconButton(enabled = split.percent <= 85, onClick = { change(1) }) {
                Icon(Icons.Default.Add, "Increase $label by 5%")
            }
        }
    }
}

@Composable
private fun PaneDiagram(node: PaneNode, layout: PaneView, modifier: Modifier, focus: (String) -> Unit) {
    val ink = MaterialTheme.colorScheme.onBackground
    when (node) {
        is PaneNode.Leaf -> {
            val focused = layout.focus == node.id
            val shape = RoundedCornerShape(6.dp)
            Box(modifier.clip(shape).background(ink.copy(alpha = if (focused) .16f else .07f))
                .border(if (focused) 2.dp else 1.dp, ink.copy(alpha = if (focused) .70f else .15f), shape)
                .clickable(role = Role.Button) { focus(node.id) }, contentAlignment = Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(layout.title(node.id), Modifier.padding(4.dp), fontSize = 13.sp,
                        maxLines = 1, overflow = TextOverflow.Ellipsis, color = ink)
                    if (node.id in layout.zoomed) Icon(Icons.Default.ZoomOutMap, "Zoomed", Modifier.size(14.dp))
                }
            }
        }
        is PaneNode.Split -> {
            val share = node.percent.coerceIn(5, 95) / 100f
            if (node.vertical) Column(modifier, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                PaneDiagram(node.first, layout, Modifier.weight(share).fillMaxWidth(), focus)
                PaneDiagram(node.second, layout, Modifier.weight(1f - share).fillMaxWidth(), focus)
            } else Row(modifier, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                PaneDiagram(node.first, layout, Modifier.weight(share).fillMaxHeight(), focus)
                PaneDiagram(node.second, layout, Modifier.weight(1f - share).fillMaxHeight(), focus)
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun PaneTabRow(
    tab: WsTab,
    shown: Boolean,
    open: (WsTab) -> Unit,
    menu: (WsTab) -> Unit,
    editable: Boolean,
    actions: @Composable (() -> Unit) -> Unit,
) {
    val ink = MaterialTheme.colorScheme
    var expanded by remember { mutableStateOf(false) }
    Box {
        Row(Modifier.fillMaxWidth().testTag("panes.tab.${tab.id}")
            .combinedClickable(onClick = { open(tab) }, role = Role.Button,
                onLongClick = { expanded = true }, onLongClickLabel = "Tab actions")
            .heightIn(min = 52.dp).padding(start = 16.dp, end = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(workspaceTabIcon(tab.kind), null, Modifier.size(21.dp), tint = ink.onSurfaceVariant)
            Column(Modifier.weight(1f)) {
                Text(tab.title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                tab.url?.let { runCatching { URI(it).host }.getOrNull() }?.let { host ->
                    Text(host, color = ink.onSurfaceVariant, fontSize = 12.sp, maxLines = 1,
                        overflow = TextOverflow.Ellipsis)
                }
            }
            if (shown) Text("Shown", fontSize = 12.sp, color = ink.onSurfaceVariant)
            IconButton(onClick = { expanded = true }) { Icon(Icons.Default.MoreHoriz, "Actions for ${tab.title}") }
        }
        DropdownMenu(expanded, onDismissRequest = { expanded = false }) {
            DropdownMenuItem({ Text("Open Tab") }, onClick = { expanded = false; open(tab) })
            if (editable) {
                actions { expanded = false }
                DropdownMenuItem({ Text("More Actions…") }, onClick = { expanded = false; menu(tab) })
            }
        }
    }
}
