package dev.cmux.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

internal data class WorkspaceTrack(val first: Int, val count: Int) {
    fun fraction(index: Int, visible: Int): Float =
        ((index - first).toFloat() / (count - visible).coerceAtLeast(1)).coerceIn(0f, 1f)

    fun target(fraction: Float, visible: Int): Int =
        first + (fraction.coerceIn(0f, 1f) * (count - visible).coerceAtLeast(0)).toInt()
}

internal fun workspaceTrack(total: Int, first: Int, paged: Boolean): WorkspaceTrack {
    if (!paged) return WorkspaceTrack(0, total)
    val start = (first / 100 - 1).coerceAtLeast(0) * 100
    return WorkspaceTrack(start, (total - start).coerceIn(0, 300))
}

/** LazyColumn virtualizes rows at the viewport. Its scroll indicator can show
 * the whole list or the three 100-row pages around the visible page. */
@Composable
internal fun BoxScope.WorkspaceScroll(state: LazyListState) {
    val prefs = LocalPrefs.current
    val mode = prefs.getString("devswitch.workspaces.knob", null) ?: prefs.getString("developer.indicator", "app")
    val paged = mode == "system" && prefs.getString("devswitch.workspaces.paging", "100") != "off"
    val color = MaterialTheme.colorScheme.onSurfaceVariant
    var dragging by remember { mutableStateOf(false) }
    var show by remember { mutableStateOf(false) }
    LaunchedEffect(state.isScrollInProgress, dragging) {
        if (state.isScrollInProgress || dragging) show = true
        else {
            delay(900)
            show = false
        }
    }
    if (!show) return
    val scope = rememberCoroutineScope()
    Canvas(
        Modifier.align(Alignment.CenterEnd).fillMaxHeight().width(18.dp)
            .pointerInput(paged, state) {
                var scroll: Job? = null
                val move: (Float) -> Unit = { y ->
                    val info = state.layoutInfo
                    val track = workspaceTrack(info.totalItemsCount, state.firstVisibleItemIndex, paged)
                    val index = track.target(y / size.height.coerceAtLeast(1), info.visibleItemsInfo.size)
                    scroll?.cancel()
                    scroll = scope.launch { state.scrollToItem(index) }
                }
                detectVerticalDragGestures(
                    onDragStart = { dragging = true },
                    onDragCancel = { dragging = false },
                    onDragEnd = { dragging = false },
                ) { change, _ -> change.consume(); move(change.position.y) }
            }
    ) {
        val info = state.layoutInfo
        val index = state.firstVisibleItemIndex
        val visible = info.visibleItemsInfo.size
        val track = workspaceTrack(info.totalItemsCount, index, paged)
        if (visible > 0 && visible < track.count) {
            val height = (size.height * visible / track.count).coerceAtLeast(22.dp.toPx()).coerceAtMost(size.height)
            val top = track.fraction(index, visible) * (size.height - height)
            val width = if (dragging) 6.dp.toPx() else 3.dp.toPx()
            drawRoundRect(color.copy(alpha = if (dragging) .9f else .55f),
                topLeft = Offset(size.width - width - 2.dp.toPx(), top), size = Size(width, height),
                cornerRadius = CornerRadius(width / 2))
        }
    }
}
