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
import kotlinx.coroutines.withContext

internal data class TerminalMatch(val row: Int, val from: Int, val end: Int)

internal data class TerminalFind(
    val text: String,
    val matchCase: Boolean = false,
    val word: Boolean = false,
    val regex: Boolean = false,
) {
    fun matches(lines: List<String>): List<TerminalMatch>? {
        if (text.isBlank()) return emptyList()
        val expression = if (regex) text else Pattern.quote(text)
        val rule = if (word) "\\b(?:$expression)\\b" else expression
        val pattern = try {
            Pattern.compile(rule, if (matchCase) 0 else Pattern.CASE_INSENSITIVE)
        } catch (_: PatternSyntaxException) {
            return null
        }
        val found = ArrayDeque<TerminalMatch>()
        for ((index, line) in lines.withIndex()) {
            val scanner = pattern.matcher(line)
            while (scanner.find()) {
                if (scanner.start() == scanner.end()) continue
                if (found.size >= 10_000) found.removeFirst()
                found.addLast(TerminalMatch(index, scanner.start(), scanner.end()))
            }
        }
        return found.toList()
    }
}

@Composable
internal fun TerminalFindRow(display: TerminalDisplay, initial: String, close: () -> Unit) {
    var query by remember { mutableStateOf(TerminalFind(initial)) }
    var more by remember { mutableStateOf(false) }
    var lines by remember { mutableStateOf(emptyList<String>()) }
    var hits by remember { mutableStateOf<List<TerminalMatch>?>(emptyList()) }
    var index by remember { mutableIntStateOf(-1) }
    val palette = LocalTerminalPalette.current
    val focus = remember { FocusRequester() }
    BackHandler { close() }
    LaunchedEffect(query, display.viewport, display.presented) {
        if (display.presented) display.readLines { lines = it }
    }
    LaunchedEffect(lines, query) {
        hits = withContext(Dispatchers.Default) { query.matches(lines) }
        index = hits.orEmpty().lastIndex
    }
    LaunchedEffect(hits, index) {
        val item = hits?.getOrNull(index)
        if (item == null) display.script("match(-1,0,0)")
        else display.script("match(" + item.row + "," + item.from + "," + item.end + ")")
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
