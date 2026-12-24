package dev.cmux.android

import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.compose.animation.Crossfade
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.Code
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Terminal
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.*
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.scrollBy
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import java.net.URI
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.Dispatchers

private val LocalAgentLink = staticCompositionLocalOf<((String) -> Unit)?> { null }

/** Native text layout only. Transcript messages are never interpreted as HTML or allowed to load remote media. */
@Composable
internal fun AgentMarkdown(
    text: String,
    modifier: Modifier = Modifier,
    query: String = "",
    open: ((String) -> Unit)? = null,
    preview: ((String) -> Unit)? = null,
) {
    val blocks = remember(text) { agentMarkdownBlocks(text) }
    val body = MaterialTheme.typography.bodyLarge.copy(
        color = MaterialTheme.colorScheme.onBackground,
        fontSize = 17.sp,
        lineHeight = 25.sp,
        letterSpacing = 0.sp,
    )
    val external = LocalUriHandler.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val follow by rememberUpdatedState<(String) -> Unit> { link ->
        scope.launch {
            val destination = if (open != null && link.contains("://")) {
                withContext(Dispatchers.Default) { destinationForLink(Uri.parse(link)) }
            } else null
            when {
                destination != null && open != null -> open(destination)
                agentLinkAllowed(link) -> try {
                    external.openUri(link)
                } catch (_: IllegalArgumentException) {
                    Toast.makeText(context, "No app can open this link.", Toast.LENGTH_SHORT).show()
                }
                preview != null && agentFileLink(link) -> preview(link)
                else -> Toast.makeText(context, "This link is unavailable.", Toast.LENGTH_SHORT).show()
            }
        }
    }
    val click: (String) -> Unit = remember { { link -> follow(link) } }
    CompositionLocalProvider(LocalAgentLink provides click) {
        AgentMarkdownBody(blocks, modifier, query, body)
    }
}

@Composable
private fun AgentMarkdownBody(blocks: List<AgentBlock>, modifier: Modifier, query: String, body: TextStyle) {
    AgentSelection {
        Column(modifier, verticalArrangement = Arrangement.spacedBy(12.dp)) {
            blocks.forEach { block ->
                when (block) {
                    is AgentBlock.Code -> AgentCodeCard(block, query)
                    is AgentBlock.Math -> AgentMath(block, body)
                    is AgentBlock.Table -> AgentTable(block, query)
                    is AgentBlock.Heading -> {
                        val size = when (block.level) { 1 -> 20; 2 -> 17; else -> 15 }
                        AgentText(
                            block.text, query,
                            body.copy(fontSize = size.sp, fontWeight = FontWeight.Bold),
                            Modifier.semantics { heading() },
                        )
                    }
                    is AgentBlock.Quote -> Row(Modifier.fillMaxWidth().height(IntrinsicSize.Min)) {
                        Spacer(Modifier.width(3.dp).fillMaxHeight().background(MaterialTheme.colorScheme.outlineVariant))
                        Spacer(Modifier.width(12.dp))
                        AgentText(block.text, query, body.copy(color = MaterialTheme.colorScheme.onSurfaceVariant))
                    }
                    is AgentBlock.Items -> Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        block.items.forEach { item ->
                            Row(Modifier.fillMaxWidth().padding(start = (4 + 20 * item.depth).dp)) {
                                Text(
                                    item.marker, Modifier.padding(end = 8.dp).widthIn(min = 14.dp),
                                    style = body, textAlign = TextAlign.End,
                                    color = if (item.marker == "☑") MaterialTheme.colorScheme.primary else body.color,
                                )
                                AgentText(item.text, query, body)
                            }
                        }
                    }
                    is AgentBlock.Paragraph -> AgentText(block.text, query, body)
                    AgentBlock.Rule -> HorizontalDivider(Modifier.padding(vertical = 4.dp))
                }
            }
        }
    }
}

internal sealed interface AgentBlock {
    data class Paragraph(val text: String) : AgentBlock
    data class Heading(val text: String, val level: Int) : AgentBlock
    data class Quote(val text: String) : AgentBlock
    data class Item(val text: String, val marker: String, val depth: Int)
    data class Items(val items: List<Item>) : AgentBlock
    data class Code(val text: String, val language: String) : AgentBlock
    /** A complete display-math fence. Incomplete delimiters stay paragraph text while streaming. */
    data class Math(val source: String) : AgentBlock
    data class Table(val rows: List<List<String>>, val alignment: List<TextAlign>) : AgentBlock
    data object Rule : AgentBlock
}

private val listMarker = Regex("""^([-+*]|[0-9]{1,9}[.)])\s+(?:\[([ xX])]\s*)?(.*)$""")
private val dividerCell = Regex(""":?-+:?""")

private fun listItem(line: String): AgentBlock.Item? {
    val value = line.trimStart()
    val match = listMarker.matchEntire(value) ?: return null
    val marker = when (match.groupValues[2]) {
        "x", "X" -> "☑"
        " " -> "☐"
        else -> match.groupValues[1].takeIf { it.length > 1 } ?: "•"
    }
    return AgentBlock.Item(match.groupValues[3], marker, ((line.length - value.length) / 2).coerceAtMost(8))
}

private fun cells(line: String): List<String> {
    val result = mutableListOf<String>()
    val part = StringBuilder()
    var inlineCode = false
    for (ch in line.trim().removePrefix("|").removeSuffix("|")) {
        when {
            ch == '|' && part.lastOrNull() == '\\' -> part[part.lastIndex] = '|'
            ch == '|' && !inlineCode -> {
                result.add(part.toString().trim())
                part.clear()
            }
            else -> {
                if (ch == '`') inlineCode = !inlineCode
                part.append(ch)
            }
        }
    }
    result.add(part.toString().trim())
    return result
}

/** Retain blank lines and indentation in code, even when a streaming fence hasn't closed yet. */
internal fun agentMarkdownBlocks(source: String): List<AgentBlock> {
    val lines = source.lines()
    val blocks = mutableListOf<AgentBlock>()
    val paragraph = mutableListOf<String>()
    fun flush() {
        if (paragraph.isNotEmpty()) {
            blocks.add(AgentBlock.Paragraph(paragraph.joinToString("\n")))
            paragraph.clear()
        }
    }
    var i = 0
    while (i < lines.size) {
        val raw = lines[i++]
        val line = raw.trim()
        val hashes = line.takeWhile { it == '#' }.length
        when {
            line.isBlank() -> flush()
            line.startsWith("```") || line.startsWith("~~~") -> {
                flush()
                val fence = line.take(3)
                val first = i
                while (i < lines.size && !lines[i].trimStart().startsWith(fence)) i++
                blocks.add(AgentBlock.Code(lines.subList(first, i).joinToString("\n"), line.drop(3).trim()))
                if (i < lines.size) i++
            }
            line == "\$\$" || line == "\\[" -> {
                val close = if (line == "\$\$") "\$\$" else "\\]"
                val end = (i until lines.size).firstOrNull { lines[it].trim() == close }
                if (end == null) {
                    // A streamed equation is ordinary text until its closing delimiter arrives.
                    paragraph.add(line)
                } else {
                    flush()
                    blocks.add(AgentBlock.Math(lines.subList(i, end).joinToString("\n")))
                    i = end + 1
                }
            }
            line.startsWith("\$\$") && line.endsWith("\$\$") && line.length > 4 -> {
                flush()
                blocks.add(AgentBlock.Math(line.substring(2, line.length - 2).trim()))
            }
            line.startsWith("\\[") && line.endsWith("\\]") && line.length > 4 -> {
                flush()
                blocks.add(AgentBlock.Math(line.substring(2, line.length - 2).trim()))
            }
            hashes in 1..6 && line.getOrNull(hashes) == ' ' -> {
                flush()
                blocks.add(AgentBlock.Heading(line.drop(hashes).trim(), hashes))
            }
            line.first() in "-*_" && line.count { it == line.first() } >= 3 &&
                line.all { it == line.first() || it.isWhitespace() } -> {
                flush()
                blocks.add(AgentBlock.Rule)
            }
            line.startsWith(">") -> {
                flush()
                val body = mutableListOf(line.drop(1).trim())
                while (i < lines.size && lines[i].trimStart().startsWith(">")) {
                    body.add(lines[i++].trimStart().drop(1).trim())
                }
                blocks.add(AgentBlock.Quote(body.joinToString("\n")))
            }
            else -> {
                if ('|' in line && i < lines.size && '|' in lines[i]) {
                    val divider = cells(lines[i])
                    val header = cells(line)
                    if (divider.size == header.size && divider.all { dividerCell.matches(it) }) {
                        flush()
                        i++
                        val alignment = divider.map {
                            when {
                                it.startsWith(':') && it.endsWith(':') -> TextAlign.Center
                                it.endsWith(':') -> TextAlign.End
                                else -> TextAlign.Start
                            }
                        }
                        val rows = mutableListOf(header)
                        while (i < lines.size && '|' in lines[i]) rows.add(cells(lines[i++]))
                        blocks.add(AgentBlock.Table(rows, alignment))
                        continue
                    }
                }
                val first = listItem(raw)
                if (first == null) {
                    paragraph.add(line)
                    continue
                }
                flush()
                val items = mutableListOf(first)
                while (i < lines.size) {
                    val next = listItem(lines[i])
                    if (next != null) {
                        items.add(next)
                    } else if (lines[i].isNotBlank() && lines[i].first().isWhitespace()) {
                        val previous = items.last()
                        items[items.lastIndex] = previous.copy(text = previous.text + " " + lines[i].trim())
                    } else break
                    i++
                }
                blocks.add(AgentBlock.Items(items))
            }
        }
    }
    flush()
    return blocks
}

@Composable
private fun AgentText(value: String, query: String, style: TextStyle, modifier: Modifier = Modifier) {
    val fill = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.09f)
    val link = LocalAgentLink.current
    val annotated = remember(value, query, fill, link) { agentInline(value, query, fill, link) }
    Text(annotated, modifier.fillMaxWidth(), style = style)
}

@Composable
private fun AgentMath(block: AgentBlock.Math, body: TextStyle) {
    TemmlDisplay(block.source, body.color) {
        Text(
            agentMathAnnotated(block.source),
            Modifier.fillMaxWidth().padding(horizontal = 8.dp),
            style = body.copy(fontFamily = FontFamily.Serif, fontSize = 18.sp, lineHeight = 25.sp),
            textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun AgentCodeCard(block: AgentBlock.Code, query: String) {
    val (value, language) = block
    val wrap = LocalPrefs.current.getBoolean("wrapCode", false)
    val clipboard = LocalClipboardManager.current
    val count = remember(value) { 1 + value.count { it == '\n' } }
    var expanded by remember { mutableStateOf(false) }
    var copied by remember(value) { mutableIntStateOf(0) }
    LaunchedEffect(copied) {
        if (copied != 0) {
            delay(1600)
            copied = 0
        }
    }
    val palette = MaterialTheme.colorScheme
    val capped = !expanded && count > 24
    val preview = remember(value, capped) {
        if (capped) value.lineSequence().take(21).joinToString("\n") else value
    }
    val code = remember(preview, language, query, palette) {
        buildAnnotatedString {
            append(preview)
            if (language == "diff") {
                var offset = 0
                for (line in preview.lineSequence()) {
                    val color = when {
                        line.startsWith("+++") || line.startsWith("---") -> palette.onSurfaceVariant
                        line.startsWith('+') -> Color(0xff299947)
                        line.startsWith('-') -> palette.error
                        line.startsWith("@@") -> palette.primary
                        else -> null
                    }
                    if (color != null) addStyle(SpanStyle(color), offset, offset + line.length)
                    offset += line.length + 1
                }
            }
            markMatches(preview, query)
        }
    }
    Column(Modifier.fillMaxWidth().background(palette.surface, RoundedCornerShape(20.dp))) {
        Row(
            Modifier.fillMaxWidth().padding(start = 16.dp, end = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            val shell = language in listOf("bash", "sh", "shell", "zsh", "console")
            Icon(if (shell) Icons.Outlined.Terminal else Icons.Outlined.Code, null,
                Modifier.size(15.dp).testTag("agent.code.language"), tint = palette.onSurfaceVariant)
            Text(
                language.ifBlank { stringResource(R.string.ios_design_codeboxes_label) }, Modifier.weight(1f).padding(start = 6.dp),
                color = palette.onSurfaceVariant, fontSize = 13.sp,
                maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
            IconButton(onClick = { clipboard.setText(AnnotatedString(value)); copied++ }) {
                Crossfade(copied != 0, label = "Copy code") { checked ->
                    Icon(
                        if (checked) Icons.Outlined.Check else Icons.Outlined.ContentCopy,
                        if (checked) "Copied" else "Copy code",
                        Modifier.size(15.dp), tint = palette.onSurfaceVariant,
                    )
                }
            }
        }
        Text(
            code,
            modifier = (if (wrap) Modifier.fillMaxWidth() else Modifier.agentHorizontalScroll("agent.code.scroll"))
                .padding(start = 16.dp, end = 16.dp, bottom = 16.dp),
            color = palette.onSurface, fontFamily = FontFamily.Monospace, softWrap = wrap,
            fontSize = 13.sp, lineHeight = 19.sp,
        )
        if (capped) {
            TextButton(onClick = { expanded = true }, modifier = Modifier.fillMaxWidth()) {
                Text("Show all $count lines")
            }
        }
    }
}

@Composable
private fun AgentTable(table: AgentBlock.Table, query: String) {
    val widths = remember(table) {
        val widest = MutableList(table.rows.maxOf { it.size }) { 0 }
        table.rows.forEach { row -> row.forEachIndexed { index, cell -> widest[index] = maxOf(cell.length, widest[index]) } }
        widest.map { (it.coerceIn(9, 29) * 8 + 24).dp }
    }
    Column(Modifier.fillMaxWidth().agentHorizontalScroll("agent.table.scroll")) {
        table.rows.forEachIndexed { index, cells ->
            if (index > 0) HorizontalDivider(Modifier.width(widths.sumOf { it.value.toInt() }.dp))
            Row {
                cells.forEachIndexed { column, cell ->
                    val style = MaterialTheme.typography.bodyMedium.copy(
                        fontWeight = if (index == 0) FontWeight.SemiBold else FontWeight.Normal,
                        color = MaterialTheme.colorScheme.onBackground,
                        fontSize = 15.sp, lineHeight = 22.sp,
                        textAlign = table.alignment.getOrNull(column) ?: TextAlign.Start,
                    )
                    AgentText(cell, query, style, Modifier.width(widths[column]).padding(horizontal = 12.dp, vertical = 10.dp))
                }
            }
        }
    }
}

internal fun agentLinkAllowed(target: String): Boolean {
    val uri = runCatching { URI(target) }.getOrNull() ?: return false
    return when (uri.scheme?.lowercase()) {
        "http", "https" -> !uri.host.isNullOrEmpty() && uri.rawUserInfo == null
        "mailto", "sms", "tel" -> uri.isOpaque && !uri.rawSchemeSpecificPart.isNullOrBlank()
        else -> false
    }
}

// Inline image references remain links. Local files and Android content URIs can only come from
// the enclosing attachment picker. No transcript text receives file or content permissions.
// Keep shell variables and command lines literal, matching MarkdownInlineMath.isTex.
private fun inlineEquation(value: String): Boolean {
    if ('\\' in value) return true
    if (value.length > 80 || value.any { it == ';' || it == '"' || it == 96.toChar() }) return false
    if ("&&" in value || "||" in value || value.count { it == '/' } >= 2) return false
    return value.length < 3 || !value.take(3).all { it in 'A'..'Z' || it == '_' }
}

private val inlineToken = Regex(
    """!?\[([^\[\]\n]+)]\(([^)\n]+)\)|`([^`\n]+)`|\*\*([^*\n]+)\*\*|__([^_\n]+)__|(?<!\*)\*([^*\n]+)\*(?!\*)|(?<![\w_])_([^_\n]+)_(?![\w_])|~~([^~\n]+)~~|(?<![\w\\$])\$(?!\s|\$)([^$\n]+?)(?<!\s)\$(?![\w\$({])|\\\(([^)\n]+?)\\\)""",
)

private fun agentFileLink(target: String): Boolean {
    if (target.length !in 1..300 || target.startsWith("//") || target.any { it.isWhitespace() || it == '\\' }) return false
    val path = target.substringBefore(':')
    if (path.isEmpty() || ".." in path.split('/')) return false
    if (path != target && !target.substringAfter(':').all { it.isDigit() }) return false
    return feedArtifactKind(path) != FeedArtifactKind.Binary
}

internal fun agentInline(
    value: String, query: String, fill: Color, follow: ((String) -> Unit)? = null,
): AnnotatedString = buildAnnotatedString {
    var cursor = 0
    val plain = if (query.isNotBlank()) StringBuilder() else null
    fun emit(text: String) {
        append(text)
        plain?.append(text)
    }
    for (match in inlineToken.findAll(value)) {
        emit(value.substring(cursor, match.range.first))
        val fields = match.groupValues
        when {
            fields[1].isNotEmpty() -> {
                val target = fields[2]
                if (follow != null && (agentLinkAllowed(target) || agentFileLink(target) || target.startsWith("cmux://"))) {
                    withLink(LinkAnnotation.Clickable(target) { follow(target) }) {
                        withStyle(SpanStyle(textDecoration = TextDecoration.Underline)) { emit(fields[1]) }
                    }
                } else if (agentLinkAllowed(target)) {
                    withLink(LinkAnnotation.Url(target)) {
                        withStyle(SpanStyle(textDecoration = TextDecoration.Underline)) { emit(fields[1]) }
                    }
                } else emit(fields[1])
            }
            fields[3].isNotEmpty() -> withStyle(SpanStyle(fontFamily = FontFamily.Monospace, background = fill)) {
                val path = fields[3]
                if (follow != null && '/' in path && agentFileLink(path)) {
                    withLink(LinkAnnotation.Clickable(path) { follow(path) }) {
                        withStyle(SpanStyle(textDecoration = TextDecoration.Underline)) { emit(path) }
                    }
                } else emit(path)
            }
            fields[4].isNotEmpty() || fields[5].isNotEmpty() -> withStyle(SpanStyle(fontWeight = FontWeight.Bold)) {
                emit(fields[4].ifEmpty { fields[5] })
            }
            fields[6].isNotEmpty() || fields[7].isNotEmpty() -> withStyle(SpanStyle(fontStyle = FontStyle.Italic)) {
                emit(fields[6].ifEmpty { fields[7] })
            }
            fields[9].isNotEmpty() && !inlineEquation(fields[9]) -> emit(match.value)
            fields[9].isNotEmpty() || fields[10].isNotEmpty() -> {
                val math = fields[9].ifEmpty { fields[10] }
                val rendered = agentMathAnnotated(math)
                append(rendered)
                plain?.append(rendered.text)
            }
            else -> withStyle(SpanStyle(textDecoration = TextDecoration.LineThrough)) { emit(fields[8]) }
        }
        cursor = match.range.last + 1
    }
    emit(value.substring(cursor))
    if (plain != null) markMatches(plain.toString(), query)
}

private fun AnnotatedString.Builder.markMatches(visible: String, query: String) {
    if (query.isBlank()) return
    // Offsets must be in the original UTF-16 text. Lowercasing can expand a single character.
    var at = visible.indexOf(query, ignoreCase = true)
    while (at >= 0) {
        addStyle(SpanStyle(background = Color(0x66ffbf00)), at, at + query.length)
        at = visible.indexOf(query, startIndex = at + query.length, ignoreCase = true)
    }
}

/**
 * Keep the first direction for the gesture. A fresh outward drag at either limit belongs to
 * WorkspaceSwipeArea, while a drag that started scrolling never flips tabs on a fast fling.
 */
@Composable
internal fun Modifier.agentHorizontalScroll(tag: String): Modifier {
    val state = rememberScrollState()
    val scope = rememberCoroutineScope()
    val sign = if (LocalLayoutDirection.current == LayoutDirection.Rtl) 1f else -1f
    return testTag(tag).semantics {
        scrollBy { x, _ ->
            scope.launch { state.scrollTo((state.value + x).toInt()) }
            true
        }
    }.pointerInput(state, sign) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            var claimed = false
            var previous = down.position.x
            while (true) {
                val point = awaitPointerEvent().changes.singleOrNull() ?: break
                if (point.isConsumed || !point.pressed || point.id != down.id) break
                val delta = point.position - down.position
                if (!claimed) {
                    if (delta.getDistance() < viewConfiguration.touchSlop) continue
                    if (kotlin.math.abs(delta.x) <= kotlin.math.abs(delta.y)) break
                    if (delta.x * sign > 0 && !state.canScrollForward) break
                    if (delta.x * sign < 0 && !state.canScrollBackward) break
                    claimed = true
                }
                state.dispatchRawDelta((point.position.x - previous) * sign)
                point.consume()
                previous = point.position.x
            }
        }
    }.horizontalScroll(state, enabled = false)
}

private class AgentToolbar(private val system: ClipboardManager) : TextToolbar, ClipboardManager by system {
    var anchor by mutableStateOf<Rect?>(null)
    private var copy: (() -> Unit)? = null
    private var receive: ((String) -> Unit)? = null
    override val status get() = if (anchor == null) TextToolbarStatus.Hidden else TextToolbarStatus.Shown

    override fun showMenu(
        rect: Rect,
        onCopyRequested: (() -> Unit)?,
        onPasteRequested: (() -> Unit)?,
        onCutRequested: (() -> Unit)?,
        onSelectAllRequested: (() -> Unit)?,
    ) {
        copy = onCopyRequested
        anchor = if (copy != null) rect else null
    }

    override fun hide() {
        anchor = null
        copy = null
    }

    // SelectionContainer owns the selected range. Route its synchronous copy callback to Share
    // or Look up without reading or overwriting the user's clipboard.
    override fun setText(annotatedString: AnnotatedString) {
        val callback = receive
        if (callback == null) system.setText(annotatedString) else callback(annotatedString.text)
    }

    fun take(action: ((String) -> Unit)? = null) {
        receive = action
        try { copy?.invoke() } finally { receive = null; hide() }
    }
}

@Composable
internal fun AgentSelection(modifier: Modifier = Modifier, body: @Composable () -> Unit) {
    val clipboard = LocalClipboardManager.current
    val context = LocalContext.current
    val toolbar = remember(clipboard) { AgentToolbar(clipboard) }
    CompositionLocalProvider(LocalClipboardManager provides toolbar, LocalTextToolbar provides toolbar) {
        SelectionContainer(modifier) { body() }
    }
    val rect = toolbar.anchor ?: return
    val position = remember(rect) {
        object : PopupPositionProvider {
            override fun calculatePosition(
                anchorBounds: IntRect, windowSize: IntSize,
                layoutDirection: LayoutDirection, popupContentSize: IntSize,
            ): IntOffset {
                val x = rect.center.x.toInt() - popupContentSize.width / 2
                val y = rect.top.toInt() - popupContentSize.height - 10
                return IntOffset(
                    x.coerceIn(0, (windowSize.width - popupContentSize.width).coerceAtLeast(0)),
                    if (y >= 0) y else rect.bottom.toInt(),
                )
            }
        }
    }
    fun handoff(intent: Intent) {
        try {
            context.startActivity(intent)
        } catch (_: android.content.ActivityNotFoundException) {
            Toast.makeText(context, "No app is available for this action.", Toast.LENGTH_SHORT).show()
        }
    }
    Popup(popupPositionProvider = position, onDismissRequest = toolbar::hide) {
        Surface(shape = RoundedCornerShape(16.dp), shadowElevation = 8.dp) {
            Row {
                TextButton(onClick = { toolbar.take() }, modifier = Modifier.testTag("agent.selection.copy")) {
                    Text("Copy")
                }
                TextButton(
                    onClick = { toolbar.take { handoff(Intent(Intent.ACTION_DEFINE).putExtra(Intent.EXTRA_TEXT, it)) } },
                    modifier = Modifier.testTag("agent.selection.lookup"),
                ) { Text("Look up") }
                TextButton(
                    onClick = { toolbar.take { handoff(agentShare(it)) } },
                    modifier = Modifier.testTag("agent.selection.share"),
                ) { Text("Share") }
            }
        }
    }
}
