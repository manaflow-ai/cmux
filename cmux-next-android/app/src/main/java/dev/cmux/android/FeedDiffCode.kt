package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.rememberScrollableState
import androidx.compose.foundation.gestures.scrollable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextIndent
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.roundToInt

@Composable
internal fun ColumnScope.FeedDiffCode(
    file: FeedDiffFile,
    split: Boolean,
    wrap: Boolean,
    hideWhitespace: Boolean,
    viewed: Boolean,
    searching: Boolean,
    expandInitially: Boolean,
    closeSearch: () -> Unit,
    hasPrevious: Boolean,
    hasNext: Boolean,
    move: (Int) -> Unit,
    toggle: () -> Unit,
) {
    val palette = MaterialTheme.colorScheme
    val lazyState = rememberLazyListState()
    val visible = remember(file, hideWhitespace) { file.visibleDiffIndices(hideWhitespace) }
    val starts = remember(visible) { file.hunkStarts(visible) }
    var current by rememberSaveable { mutableIntStateOf(-1) }
    var expanded by remember(file) { mutableStateOf(if (expandInitially) visible.toSet() else emptySet()) }
    var target by remember { mutableStateOf<Int?>(null) }
    var query by rememberSaveable { mutableStateOf("") }
    val matches = remember(query, visible) { file.diffMatches(visible, query) }
    var match by rememberSaveable { mutableIntStateOf(0) }
    val rows = remember(visible, split, expanded) { file.diffRows(visible, split, expanded) }
    val pairedLines = remember(visible) {
        buildMap<Int, Int> {
            file.diffRows(visible, true, emptySet()).forEach {
                if (it is FeedDiffRow.Code && it.left != null && it.right != null && it.left != it.right) {
                    put(it.left, it.right)
                    put(it.right, it.left)
                }
            }
        }
    }
    fun jump(line: Int) {
        if (file.fullContext) expanded = expanded + (maxOf(0, line - 3)..minOf(file.lines.lastIndex, line + 3))
        target = line
    }
    LaunchedEffect(target, rows, viewed) {
        if (viewed) return@LaunchedEffect
        val line = target ?: return@LaunchedEffect
        val position = rows.indexOfFirst { it is FeedDiffRow.Code && (line == it.left || line == it.right) }
        if (position >= 0) lazyState.requestScrollToItem(position)
        target = null
    }
    LaunchedEffect(matches) {
        match = 0
        matches.firstOrNull()?.let { jump(it) }
    }
    fun nextMatch(delta: Int) {
        if (matches.isNotEmpty()) {
            match = (match + delta + matches.size) % matches.size
            jump(matches[match])
        }
    }
    if (searching && !viewed) {
        val close = { query = ""; closeSearch() }
        BackHandler { close() }
        val focus = remember { FocusRequester() }
        LaunchedEffect(focus) { focus.requestFocus() }
        Row(
            Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(Icons.Outlined.Search, null, Modifier.size(18.dp), tint = palette.onSurfaceVariant)
            BasicTextField(
                value = query, onValueChange = { query = it },
                modifier = Modifier.weight(1f).padding(horizontal = 6.dp).focusRequester(focus).testTag("diff.search.field"),
                textStyle = MaterialTheme.typography.bodyMedium.copy(color = palette.onBackground),
                cursorBrush = SolidColor(palette.primary),
                singleLine = true,
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                keyboardActions = KeyboardActions(onSearch = { nextMatch(1) }),
                decorationBox = { field ->
                    Box {
                        if (query.isEmpty()) Text("Search in this file", fontSize = 14.sp, maxLines = 1,
                            color = palette.onSurfaceVariant, overflow = TextOverflow.Ellipsis)
                        field()
                    }
                },
            )
            if (query.isNotEmpty()) {
                Text(if (matches.isEmpty()) "No matches" else "${match + 1} of ${matches.size}",
                    Modifier.testTag("diff.search.count"), color = palette.onSurfaceVariant, fontSize = 12.sp)
            }
            IconButton({ nextMatch(-1) }, enabled = matches.isNotEmpty()) { Icon(Icons.Outlined.ExpandLess, "Previous match") }
            IconButton({ nextMatch(1) }, enabled = matches.isNotEmpty()) { Icon(Icons.Outlined.ExpandMore, "Next match") }
            TextButton(onClick = close) { Text("Done") }
        }
    }
    BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
        val width = constraints.maxWidth / if (split) 2 else 1
        val columns = remember(visible) { visible.maxOfOrNull { file.lines[it].display.length } ?: 0 }
        val maxOffset = with(LocalDensity.current) {
            (columns * 8.sp.toPx() + (if (split) 70.dp else 110.dp).toPx() - width).coerceAtLeast(0f)
        }
        var offset by rememberSaveable { mutableFloatStateOf(0f) }
        val scroll = rememberScrollableState { delta ->
            val old = offset
            offset = (old - delta).coerceIn(0f, maxOffset)
            old - offset
        }
        if (viewed || rows.isEmpty()) {
            Text(
                if (viewed) "Viewed. Tap Viewed to show the diff again."
                else if (file.status == 'R') "File renamed." else "No changes to display.",
                Modifier.padding(20.dp), fontSize = 13.sp, color = palette.onSurfaceVariant,
            )
        } else LazyColumn(
            Modifier.fillMaxSize().scrollable(scroll, Orientation.Horizontal, enabled = !wrap && maxOffset > 0),
            state = lazyState,
        ) {
            items(rows) { row ->
                when (row) {
                    is FeedDiffRow.Header -> Text(
                        row.text,
                        Modifier.fillMaxWidth().background(palette.surface).padding(horizontal = 12.dp, vertical = 7.dp),
                        fontFamily = FontFamily.Monospace, fontSize = 12.sp, color = palette.onSurfaceVariant,
                    )
                    is FeedDiffRow.Fold -> Row(
                        Modifier.fillMaxWidth().background(palette.primary.copy(.09f)).clickable {
                            expanded = expanded + if (row.count > 40) row.range.take(20) else row.range.toList()
                        }.padding(horizontal = 12.dp, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(Icons.Outlined.UnfoldMore, null, Modifier.size(18.dp), tint = palette.primary)
                        Text("Expand ${row.count} lines", Modifier.padding(start = 8.dp), fontSize = 13.sp, color = palette.primary)
                    }
                    is FeedDiffRow.Code -> Row(Modifier.fillMaxWidth()) {
                        fun line(index: Int?) = index?.let { file.lines[it] }
                        val shift = { if (wrap) 0 else -offset.coerceAtMost(maxOffset).roundToInt() }
                        val selected = matches.getOrNull(match)
                        DiffSourceLine(
                            line(row.left), line(row.left?.let { pairedLines[it] }), split, false, wrap, shift,
                            query, selected != null && selected == row.left, Modifier.weight(1f),
                        )
                        if (split) DiffSourceLine(
                            line(row.right), line(row.right?.let { pairedLines[it] }), true, true, wrap, shift,
                            query, selected != null && selected == row.right, Modifier.weight(1f),
                        )
                    }
                }
            }
        }
    }
    val previous = starts.lastOrNull { it < current }
    val next = starts.firstOrNull { it > current }
    HorizontalDivider(color = palette.outlineVariant)
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton({ move(-1) }, enabled = hasPrevious) { Icon(Icons.Outlined.ExpandLess, "Previous file") }
        IconButton({ move(1) }, enabled = hasNext) { Icon(Icons.Outlined.ExpandMore, "Next file") }
        IconButton({ previous?.let { current = it; jump(it) } }, enabled = previous != null && !viewed) {
            Icon(Icons.Outlined.KeyboardDoubleArrowUp, "Previous Hunk")
        }
        IconButton({ next?.let { current = it; jump(it) } }, enabled = next != null && !viewed) {
            Icon(Icons.Outlined.KeyboardDoubleArrowDown, "Next Hunk")
        }
        TextButton(onClick = toggle) {
            Icon(if (viewed) Icons.Outlined.CheckCircle else Icons.Outlined.RadioButtonUnchecked,
                null, Modifier.size(18.dp))
            Text(if (viewed) "Viewed" else "Mark Viewed", Modifier.padding(start = 5.dp))
        }
    }
}

@Composable
private fun DiffSourceLine(
    line: FeedDiffLine?,
    pair: FeedDiffLine?,
    split: Boolean,
    right: Boolean,
    wrap: Boolean,
    shift: () -> Int,
    query: String,
    selected: Boolean,
    modifier: Modifier,
) {
    val palette = MaterialTheme.colorScheme
    if (line == null) {
        Spacer(modifier)
        return
    }
    val color = diffInk(line.marker)
    val highlight = Color(0xffffbd0a)
    val tint = when {
        selected -> highlight.copy(alpha = .3f)
        line.changed -> color.copy(alpha = .13f)
        else -> Color.Transparent
    }
    val source = line.display
    val rendered = remember(line, pair, query, color) {
        buildAnnotatedString {
            append(source)
            if (pair != null) {
                val other = pair.display
                val prefix = source.commonPrefixWith(other).length
                val suffix = source.drop(prefix).commonSuffixWith(other.drop(prefix)).length
                if (prefix + suffix >= maxOf(source.length, other.length) / 2 && prefix + suffix < source.length) {
                    addStyle(SpanStyle(background = color.copy(alpha = .32f)), prefix, source.length - suffix)
                }
            }
            val needle = query.trim()
            if (needle.isNotEmpty()) {
                var from = source.indexOf(needle, ignoreCase = true)
                while (from >= 0) {
                    val end = from + needle.length
                    addStyle(SpanStyle(background = highlight.copy(.45f)), from, end)
                    from = source.indexOf(needle, end, true)
                }
            }
        }
    }
    Row(modifier.background(tint).padding(vertical = 2.dp).clearAndSetSemantics {
        val kind = when (line.marker) { '+' -> "Added line"; '-' -> "Removed line"; else -> "Line" }
        val number = line.new ?: line.old
        contentDescription = kind + (number?.let { " $it" } ?: "") + ": " + line.text
    }) {
        if (!split || !right) DiffNumber(line.old)
        if (!split || right) DiffNumber(line.new)
        Text(if (line.marker == '-') "−" else line.marker.toString(), Modifier.width(14.dp),
            fontFamily = FontFamily.Monospace, color = color, fontWeight = FontWeight.SemiBold, fontSize = 13.sp)
        val indent = source.takeWhile { it == ' ' }.length.coerceAtMost(14)
        Box(Modifier.weight(1f).clipToBounds()) {
            Text(
                rendered,
                Modifier.offset { IntOffset(shift(), 0) }.then(
                    if (wrap) Modifier else Modifier.wrapContentWidth(Alignment.Start, unbounded = true),
                ),
                style = MaterialTheme.typography.bodySmall.copy(
                    textIndent = TextIndent(restLine = (indent * 8).sp),
                ),
                softWrap = wrap, fontSize = 13.sp, lineHeight = 18.sp, fontFamily = FontFamily.Monospace,
                color = palette.onBackground,
            )
        }
    }
}

@Composable
private fun DiffNumber(number: Int?) {
    Text(
        number?.toString().orEmpty(), Modifier.width(40.dp).padding(end = 4.dp), textAlign = TextAlign.End,
        color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 12.sp,
        fontFamily = FontFamily.Monospace, maxLines = 1,
    )
}
