package dev.cmux.android

import android.animation.ValueAnimator
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos

/** A presentation filter only. Search, copy, speech and persistence use the original rows. */
@Composable
internal fun agentPacedRows(rows: List<AgentRow>, busy: Boolean): List<AgentRow> {
    val tail = rows.lastOrNull() ?: return rows
    if (!busy || tail.kind != AgentRowKind.RESPONSE || tail.duration != null ||
        !ValueAnimator.areAnimatorsEnabled() ||
        LocalPrefs.current.getString("devswitch.chat.pace", "smooth") == "off"
    ) return rows

    // An answer already under way on opening is history. Only ease subsequent appends.
    var visible by remember(tail.turnId, tail.id) { mutableStateOf(tail.text) }
    val target by rememberUpdatedState(tail.text)
    val behind = visible != tail.text
    val reset = behind && (tail.text.length - visible.length > 3000 || !tail.text.startsWith(visible))
    // Key on whether there is work, not on the arriving text. Otherwise rapid chunks
    // cancel the coroutine before it ever sees a frame. Stop requesting frames at rest.
    LaunchedEffect(tail.turnId, tail.id, behind, reset) {
        if (reset) visible = target
        if (visible == target) return@LaunchedEffect
        var previous = withFrameNanos { it }
        var credit = 0.0
        while (visible != target) {
            val now = withFrameNanos { it }
            val text = target
            if (!text.startsWith(visible) || text.length - visible.length > 3000) {
                visible = text
                break
            }
            val remaining = Character.codePointCount(text, visible.length, text.length)
            val elapsed = ((now - previous) / 1e9).coerceIn(0.0, 0.05)
            previous = now
            credit += elapsed * maxOf(30.0, remaining / 0.6)
            val count = minOf(remaining, credit.toInt())
            if (count > 0) {
                val end = Character.offsetByCodePoints(text, visible.length, count)
                visible = text.substring(0, end)
                credit -= count
            }
        }
    }
    if (!behind || reset) return rows
    return rows.dropLast(1) + tail.copy(text = visible)
}
