package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.google.re2j.Pattern
import com.google.re2j.PatternSyntaxException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.withContext

internal data class TerminalSearchRow(val text: String, val wrapped: Boolean = false)
internal data class TerminalMatch(val row: Int, val from: Int, val end: Int, val lastRow: Int = row)

internal data class TerminalFind(
    val text: String,
    val matchCase: Boolean = false,
    val word: Boolean = false,
    val regex: Boolean = false,
) {
    fun matches(lines: List<String>) = matchesRows(lines.map { TerminalSearchRow(it) })

    fun matchesRows(lines: List<TerminalSearchRow>): List<TerminalMatch>? {
        if (text.isBlank()) return emptyList()
        val expression = if (regex) text else Pattern.quote(text)
        val rule = if (word) "\\b(?:$expression)\\b" else expression
        val pattern = try {
            Pattern.compile(rule, if (matchCase) 0 else Pattern.CASE_INSENSITIVE)
        } catch (_: PatternSyntaxException) {
            return null
        }
        val found = ArrayDeque<TerminalMatch>()
        var index = 0
        while (index < lines.size) {
            val start = index
            val logical = buildString {
                do { append(lines[index++].text) } while (index < lines.size && lines[index].wrapped)
            }
            val scanner = pattern.matcher(logical)
            var row = start
            var offset = 0
            // RE2J returns offsets in UTF-16, as do the terminal row text nodes.
            fun seek(at: Int) {
                while (row + 1 < index && offset + lines[row].text.length <= at) {
                    offset += lines[row++].text.length
                }
            }
            while (scanner.find()) {
                if (scanner.start() == scanner.end()) continue
                seek(scanner.start())
                val first = row
                val begin = scanner.start() - offset
                seek(scanner.end() - 1)
                if (found.size >= 10_000) found.removeFirst()
                found.addLast(TerminalMatch(first, begin, scanner.end() - offset, row))
            }
        }
        return found.toList()
    }
}

@Composable
internal fun TerminalFindRow(display: TerminalDisplay, initial: String, close: () -> Unit) {
    var query by remember { mutableStateOf(TerminalFind(initial)) }
    var more by remember { mutableStateOf(false) }
    var lines by remember { mutableStateOf(emptyList<TerminalSearchRow>()) }
    var previous by remember { mutableStateOf<TerminalFind?>(null) }
    var hits by remember { mutableStateOf<List<TerminalMatch>?>(emptyList()) }
    var index by remember { mutableIntStateOf(-1) }
    val palette = LocalTerminalPalette.current
    val focus = remember { FocusRequester() }
    BackHandler { close() }
    LaunchedEffect(display) {
        snapshotFlow { display.contentRevision }.collect {
            display.readSearch { lines = it }
            kotlinx.coroutines.delay(250)
        }
    }
    LaunchedEffect(lines, query) {
        val request = query
        val snapshot = lines
        val updated = withContext(Dispatchers.Default) { request.matchesRows(snapshot) }
        val old = hits?.getOrNull(index)?.takeIf { previous == request }
        previous = request
        hits = updated
        val results = updated.orEmpty()
        index = when {
            old == null -> results.lastIndex
            results.getOrNull(index) == old -> index
            else -> results.indices.minByOrNull {
                kotlin.math.abs(results[it].row - old.row) * 1_000_000L + kotlin.math.abs(results[it].from - old.from)
            } ?: -1
        }
    }
    val item = hits?.getOrNull(index)
    LaunchedEffect(item, display) {
        if (item == null) display.script("match(-1,0,0)")
        else display.script("match(" + item.row + "," + item.from + "," + item.end + "," + item.lastRow + ")")
    }
    DisposableEffect(display) { onDispose { display.script("match(-1,0,0)") } }
    LaunchedEffect(Unit) { focus.requestFocus() }
    Row(
        Modifier.fillMaxWidth().padding(6.dp, 4.dp).clip(CircleShape).background(palette.surface),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box {
            IconButton(onClick = { more = true }) { Icon(Icons.Default.Search, "Search options", tint = palette.foreground) }
            DropdownMenu(expanded = more, onDismissRequest = { more = false }) {
                DropdownMenuItem({ Text("Match case") }, { query = query.copy(matchCase = !query.matchCase) },
                    trailingIcon = { Checkbox(query.matchCase, null) })
                DropdownMenuItem({ Text("Whole words") }, { query = query.copy(word = !query.word) },
                    trailingIcon = { Checkbox(query.word, null) })
                DropdownMenuItem({ Text("Regular expression") }, { query = query.copy(regex = !query.regex) },
                    trailingIcon = { Checkbox(query.regex, null) })
            }
        }
        BasicTextField(
            query.text, { query = query.copy(text = it.take(512)) },
            Modifier.weight(1f).focusRequester(focus),
            textStyle = TextStyle(color = palette.foreground, fontSize = 16.sp),
            cursorBrush = SolidColor(palette.foreground),
            singleLine = true,
            decorationBox = { content ->
                if (query.text.isEmpty()) Text("Find", color = palette.muted)
                content()
            },
        )
        val count = hits.orEmpty().size
        Text(if (hits == null) "Invalid" else (index + 1).toString() + "/$count", color = palette.muted, fontSize = 12.sp)
        IconButton({ index = (index - 1 + count) % count }, enabled = count > 0) {
            Icon(Icons.Default.ExpandLess, "Previous match", tint = palette.foreground)
        }
        IconButton({ index = (index + 1) % count }, enabled = count > 0) {
            Icon(Icons.Default.ExpandMore, "Next match", tint = palette.foreground)
        }
        IconButton(close) { Icon(Icons.Default.Close, "Close find", tint = palette.foreground) }
    }
}
