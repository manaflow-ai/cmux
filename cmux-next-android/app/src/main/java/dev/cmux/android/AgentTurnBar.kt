package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Bookmark
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch

/** A backwards step reveals the current prompt first if it has scrolled out of view.
 * Turn navigation stops at both ends, unlike text search. */
internal fun turnTarget(count: Int, reading: Int?, clipped: Boolean, forward: Boolean): Int? {
    if (count < 1) return null
    val index = when {
        reading == null -> if (forward) 0 else return null
        forward -> reading + 1
        clipped -> reading
        else -> reading - 1
    }
    return index.takeIf { it in 0 until count }
}

@Composable
internal fun AgentTurnBar(
    rows: List<AgentRow>, list: LazyListState, bookmarked: (AgentRow) -> Boolean, done: () -> Unit,
) {
    var marked by rememberSaveable { mutableStateOf(false) }
    var selected by rememberSaveable(marked) { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    val turns = rows.indices.filter { index ->
        rows[index].kind == AgentRowKind.PROMPT && (!marked || bookmarked(rows[index]))
    }
    fun step(forward: Boolean) {
        val layout = list.layoutInfo
        // LazyColumn is reversed. Its largest visible index is nearest the top.
        val top = layout.visibleItemsInfo.filter { it.index in rows.indices }.maxByOrNull { it.index }
        val first = top?.let { rows.lastIndex - it.index } ?: -1
        val reading = turns.indexOfLast { it <= first }.takeIf { it >= 0 }
        val clipped = top != null && reading != null &&
            (turns[reading] < first || top.offset + top.size > layout.viewportEndOffset)
        val target = turnTarget(turns.size, reading, clipped, forward)
        selected = (target ?: reading)?.let { rows[turns[it]].id }
        if (target == null) return
        val index = rows.lastIndex - turns[target]
        scope.launch {
            list.scrollToItem(index)
            val info = list.layoutInfo
            val item = info.visibleItemsInfo.firstOrNull { it.index == index } ?: return@launch
            list.scrollToItem(index, item.size - info.viewportEndOffset + info.afterContentPadding)
        }
    }
    val index = turns.indexOfFirst { rows[it].id == selected }
    val count = turns.size
    val label = when {
        marked && count == 0 -> "No bookmarked prompts"
        marked && index < 0 -> "$count bookmarked"
        index < 0 -> "$count turns"
        marked -> "Bookmark ${index + 1} of $count"
        else -> "Turn ${index + 1} of $count"
    }
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 12.dp).testTag("chat.turns"),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconToggleButton(checked = marked, onCheckedChange = { marked = it }) {
            Icon(if (marked) Icons.Filled.Bookmark else Icons.Outlined.BookmarkBorder, "Bookmarked prompts only")
        }
        Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall)
        IconButton(onClick = { step(false) }, enabled = count > 0) {
            Icon(Icons.Outlined.KeyboardArrowUp, if (marked) "Previous Bookmarked Prompt" else "Previous Turn")
        }
        IconButton(onClick = { step(true) }, enabled = count > 0) {
            Icon(Icons.Outlined.KeyboardArrowDown, if (marked) "Next Bookmarked Prompt" else "Next Turn")
        }
        TextButton(onClick = done) { Text("Done") }
    }
}
