package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.roundToInt

private const val VIEWED = "cmuxMobile.diff.viewed"

@Composable
internal fun FeedDiff(
    start: String, back: () -> Unit, changes: List<FeedDiffFile> = emptyList(), initialFile: Int = -1,
) {
    val demo = LocalDemo.current
    val prefs = LocalPrefs.current
    val palette = MaterialTheme.colorScheme
    val files = when {
        !demo || start == "diff" -> changes
        start.endsWith("-empty") -> emptyList()
        else -> remember(start) { feedDemoDiff(start.endsWith("-report")) }
    }
    val direct = demo && start.substringAfterLast('-') in setOf("file", "split", "search", "viewed", "expanded")
    var selected by rememberSaveable(start, initialFile) {
        mutableIntStateOf(if (direct) 0 else initialFile.takeIf { it in files.indices } ?: -1)
    }
    val file = files.getOrNull(selected)
    val backOne: () -> Unit = { if (file != null && !direct) selected = -1 else back() }
    BackHandler { backOne() }
    var wrap by rememberSaveable(start) { mutableStateOf(prefs.getBoolean("wrapCode", false)) }
    var split by rememberSaveable(start) { mutableStateOf(start.endsWith("-split")) }
    var hideWhitespace by rememberSaveable(start) { mutableStateOf(false) }
    var showViewed by rememberSaveable(start) { mutableStateOf(true) }
    var searching by rememberSaveable(start) { mutableStateOf(start.endsWith("-search")) }
    var options by remember { mutableStateOf(false) }
    var preview by remember { mutableStateOf<FeedArtifact?>(null) }
    var viewed by remember(prefs, start) {
        val saved = prefs.getString(VIEWED, "").orEmpty().split(',').filter { it.isNotBlank() }
        val sample = if (demo && start.endsWith("-viewed")) listOfNotNull(file?.mark) else emptyList()
        mutableStateOf((saved + sample).distinct())
    }
    val marked = remember(viewed) { viewed.toHashSet() }
    val toggle: (FeedDiffFile) -> Unit = {
        viewed = updateViewedDiffs(viewed, it.mark)
        prefs.edit().putString(VIEWED, viewed.joinToString(",")).apply()
    }
    val count = if (files.size == 1) "1 file" else "${files.size} files"
    preview?.let {
        FeedArtifactPager(listOf(it), 0) { preview = null }
        return
    }
    BoxWithConstraints(Modifier.fillMaxSize().background(palette.background)) {
        val wide = maxWidth >= 700.dp
        Column(Modifier.fillMaxSize()) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 5.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                IconButton(onClick = backOne, modifier = Modifier.background(palette.surface, CircleShape)) {
                    Icon(Icons.Outlined.ChevronLeft, "Back")
                }
                Column(
                    Modifier.weight(1f).padding(horizontal = 8.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    Text(file?.name ?: "Changes", fontSize = 17.sp, fontWeight = FontWeight.SemiBold,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    if (file == null) Text("This turn · $count", fontSize = 13.sp, color = palette.onSurfaceVariant)
                }
                if (file != null) {
                    IconButton(onClick = { searching = true }, enabled = file.mark !in marked) {
                        Icon(Icons.Outlined.Search, "Search in File")
                    }
                }
                Box {
                    IconButton(
                        onClick = { options = true },
                        modifier = Modifier.background(palette.surface, CircleShape),
                    ) { Icon(Icons.Outlined.MoreHoriz, "Diff options") }
                    DropdownMenu(expanded = options, onDismissRequest = { options = false }) {
                        if (wide) {
                            DiffOption("Unified", !split) { split = false; options = false }
                            DiffOption("Split", split) { split = true; options = false }
                            HorizontalDivider()
                        }
                        DiffOption("Wrap Lines", wrap) { wrap = !wrap; options = false }
                        DiffOption("Hide Whitespace", hideWhitespace) { hideWhitespace = !hideWhitespace; options = false }
                        DiffOption("Show Viewed Files", showViewed) { showViewed = !showViewed; options = false }
                    }
                }
            }
            when {
                files.isEmpty() -> Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    Text("No changes to review", color = palette.onSurfaceVariant)
                }
                file == null -> LazyColumn(Modifier.fillMaxSize()) {
                    item {
                        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text("$count changed", fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                DiffCounts(files.sumOf { it.added }, files.sumOf { it.removed }, true)
                                Spacer(Modifier.weight(1f))
                                Text("${files.count { it.mark in marked }} of ${files.size} viewed",
                                    color = palette.onSurfaceVariant, fontSize = 13.sp)
                            }
                        }
                        HorizontalDivider(Modifier.padding(start = 16.dp))
                    }
                    itemsIndexed(files) { index, item ->
                        val viewedItem = item.mark in marked
                        if (showViewed || !viewedItem) {
                            DiffFileHeader(
                                item, viewedItem, toggle = { toggle(item) },
                                open = { selected = index; searching = false },
                            )
                            HorizontalDivider(Modifier.padding(start = 16.dp))
                        }
                    }
                }
                else -> {
                    val viewedItem = file.mark in marked
                    val mark = { toggle(file); searching = false }
                    DiffFileHeader(file, viewedItem, mark, preview = {
                        // A patch path is a label. Preview only the bytes in this change set.
                        val text = file.lines.filter { it.marker == '+' || it.marker == ' ' }
                            .joinToString("\n") { it.text }
                        preview = FeedArtifact(file.path, feedArtifactKind(file.name), text = text)
                    })
                    key(file.mark) {
                        FeedDiffCode(
                            file, split && wide, wrap, hideWhitespace, viewedItem, searching,
                            expandInitially = demo && start.endsWith("-expanded"),
                            closeSearch = { searching = false },
                            hasPrevious = selected > 0, hasNext = selected < files.lastIndex,
                            move = { selected += it }, toggle = mark,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun DiffOption(text: String, checked: Boolean, choose: () -> Unit) {
    DropdownMenuItem(
        text = { Text(text) }, onClick = choose,
        trailingIcon = { if (checked) Icon(Icons.Outlined.Check, "Selected") },
    )
}

@Composable
internal fun diffInk(marker: Char): Color {
    val dark = MaterialTheme.colorScheme.background.luminance() < .5f
    return when (marker) {
        'A', '+' -> if (dark) Color(0xff31d158) else Color(0xff12783a)
        'D', '-' -> if (dark) Color(0xffff5a52) else Color(0xffc51c2c)
        'M' -> if (dark) Color(0xffffb43d) else Color(0xff945400)
        else -> MaterialTheme.colorScheme.onSurfaceVariant
    }
}

@Composable
internal fun DiffCounts(added: Int, removed: Int, graph: Boolean = false) {
    val plus = diffInk('+')
    val minus = diffInk('-')
    Row(
        Modifier.semantics(mergeDescendants = true) { contentDescription = "$added additions, $removed deletions" },
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text("+$added", fontSize = 13.sp, color = plus, maxLines = 1)
        Text(" −$removed", fontSize = 13.sp, color = minus, maxLines = 1)
        if (graph && LocalDensity.current.fontScale < 1.5f) {
            Spacer(Modifier.width(8.dp))
            val total = (added + removed).coerceAtLeast(1)
            val green = (5f * added / total).roundToInt()
            repeat(5) { n ->
                val color = when {
                    n < green -> plus
                    removed > 0 -> minus
                    else -> MaterialTheme.colorScheme.surfaceVariant
                }
                Spacer(Modifier.padding(end = 2.dp).size(8.dp).background(color, RoundedCornerShape(2.dp)))
            }
        }
    }
}

@Composable
private fun DiffFileHeader(
    file: FeedDiffFile,
    viewed: Boolean,
    toggle: () -> Unit,
    open: (() -> Unit)? = null,
    preview: (() -> Unit)? = null,
) {
    val palette = MaterialTheme.colorScheme
    val clipboard = LocalClipboardManager.current
    val color = diffInk(file.status)
    val large = LocalDensity.current.fontScale >= 1.5f
    val controls = @Composable {
        Row(verticalAlignment = Alignment.CenterVertically) {
            DiffCounts(file.added, file.removed)
            IconButton(toggle) {
                Icon(
                    if (viewed) Icons.Outlined.CheckCircle else Icons.Outlined.RadioButtonUnchecked,
                    if (viewed) "Viewed" else "Mark as viewed",
                    tint = if (viewed) diffInk('+') else palette.onSurfaceVariant,
                )
            }
            if (open != null) Icon(Icons.Outlined.ChevronRight, null, tint = palette.onSurfaceVariant)
            else Box {
                var actions by remember { mutableStateOf(false) }
                IconButton(onClick = { actions = true }) { Icon(Icons.Outlined.MoreHoriz, "File actions") }
                DropdownMenu(expanded = actions, onDismissRequest = { actions = false }) {
                    if (preview != null && file.fullContext && file.status != 'D') {
                        DropdownMenuItem(text = { Text("Open File") }, onClick = {
                            actions = false
                            preview()
                        })
                    }
                    DropdownMenuItem(text = { Text("Copy Path") }, onClick = {
                        clipboard.setText(AnnotatedString(file.path))
                        actions = false
                    })
                }
            }
        }
    }
    Column(
        Modifier.fillMaxWidth().alpha(if (viewed && open != null) .6f else 1f)
            .then(if (open != null) Modifier.clickable(onClick = open) else Modifier)
            .padding(start = 16.dp, end = 6.dp, top = 5.dp, bottom = 5.dp),
    ) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            val status = when (file.status) { 'A' -> "Added"; 'D' -> "Deleted"; 'R' -> "Renamed"; else -> "Modified" }
            Text(file.status.toString(), Modifier.background(color.copy(alpha = .18f), RoundedCornerShape(5.dp))
                .semantics { contentDescription = status }.padding(horizontal = 6.dp, vertical = 2.dp),
                fontFamily = FontFamily.Monospace, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = color)
            Column(Modifier.weight(1f).padding(horizontal = 10.dp)) {
                Text(file.name, maxLines = if (large) 2 else 1, overflow = TextOverflow.Ellipsis,
                    fontSize = if (open != null) 17.sp else 13.sp,
                    fontFamily = if (open != null) FontFamily.Default else FontFamily.Monospace)
                if (file.folder.isNotEmpty()) Text(file.folder, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    fontSize = 13.sp, color = palette.onSurfaceVariant)
            }
            if (!large) controls()
        }
        if (large) Box(Modifier.align(Alignment.End)) { controls() }
    }
}
