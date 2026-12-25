package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
internal fun AgentFind(
    rows: List<AgentRow>,
    list: LazyListState,
    query: String,
    edit: (String) -> Unit,
    done: () -> Unit,
) {
    val focus = remember { FocusRequester() }
    val palette = MaterialTheme.colorScheme
    var hits by remember(query) { mutableStateOf(emptyList<AgentHit>()) }
    var selection by remember(query) { mutableIntStateOf(-1) }
    var pending by remember(query) { mutableStateOf<AgentHit?>(null) }

    LaunchedEffect(Unit) { focus.requestFocus() }
    LaunchedEffect(query, rows) {
        val previous = hits.getOrNull(selection)
        val results = withContext(Dispatchers.Default) { agentHits(rows, query) }
        val index = previous?.let { results.indexOf(it) } ?: -1
        hits = results
        selection = if (index >= 0) index else results.lastIndex
        if (previous == null) pending = results.lastOrNull()
    }
    LaunchedEffect(pending) {
        val target = pending ?: return@LaunchedEffect
        val displayedIndex = rows.indexOfFirst { it.id == target.row }
        if (displayedIndex >= 0) {
            withFrameNanos { }
            val index = rows.lastIndex - displayedIndex
            list.scrollToItem(index)
            // In a reversed list offset zero aligns the row's bottom. Reveal early matches
            // near the top of a message that is taller than the viewport.
            val height = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == index }?.size ?: 0
            val extra = height - list.layoutInfo.viewportSize.height
            if (extra > 0) list.scrollToItem(index, (extra * (1f - target.fraction)).toInt())
        }
        pending = null
    }
    fun step(delta: Int) {
        if (hits.isEmpty()) return
        selection = (selection + hits.size + delta) % hits.size
        pending = hits[selection]
    }

    Row(
        Modifier.fillMaxWidth().padding(horizontal = 12.dp).background(palette.surface, CircleShape)
            .padding(start = 12.dp, end = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(Icons.Outlined.Search, null, Modifier.size(18.dp))
        BasicTextField(
            value = query,
            onValueChange = edit,
            modifier = Modifier.weight(1f).padding(horizontal = 6.dp).focusRequester(focus),
            singleLine = true,
            textStyle = LocalTextStyle.current.copy(color = palette.onSurface),
            cursorBrush = SolidColor(palette.primary),
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
            keyboardActions = KeyboardActions(onSearch = { step(1) }),
            decorationBox = { input ->
                if (query.isEmpty()) Text("Find in chat", color = palette.onSurfaceVariant, maxLines = 1)
                input()
            },
        )
        if (query.isNotBlank()) {
            Text(
                if (hits.isEmpty()) "No results" else "${selection + 1} of ${hits.size}",
                fontSize = 12.sp, color = palette.onSurfaceVariant,
            )
        }
        IconButton(onClick = { step(-1) }, enabled = hits.isNotEmpty()) {
            Icon(Icons.Outlined.KeyboardArrowUp, "Previous match")
        }
        IconButton(onClick = { step(1) }, enabled = hits.isNotEmpty()) {
            Icon(Icons.Outlined.KeyboardArrowDown, "Next match")
        }
        TextButton(onClick = done) { Text("Done") }
    }
}
