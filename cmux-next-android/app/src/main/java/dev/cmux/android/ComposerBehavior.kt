package dev.cmux.android

import kotlin.math.abs
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.spring
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import kotlinx.coroutines.launch
import kotlinx.coroutines.delay

/** Shared interaction rules for every keyboard-docked composer.
 *
 * Android's Compose text editor does not expose a scroll-indicator toggle like
 * UITextView. The composer interaction policy stays here so the three
 * composer surfaces share the same pull ownership and thresholds.
 */
internal object ComposerBehavior {
    const val pullSlopPx = 14f
    const val pullRatio = 1.2f

    fun acceptsPull(keyboardVisible: Boolean, dx: Float, dy: Float,
                    textCanScrollUp: Boolean = false, hasSelection: Boolean = false): Boolean =
        keyboardVisible && !textCanScrollUp && !hasSelection && dy > 0f && dy > abs(dx) * pullRatio

    fun offsetForPull(distance: Float, max: Float): Float = distance.coerceIn(0f, max.coerceAtLeast(0f))

    fun keyboardTopUnderFinger(fingerY: Float, dismissPadding: Float, windowBottom: Float): Float =
        (fingerY + dismissPadding).coerceAtMost(windowBottom)
}

/** Holds a pulled composer in place until the IME has actually dismissed.
 *
 * A hide request is asynchronous. Without this small state machine the bar
 * springs back while the keyboard is still visible, which makes the gesture
 * look like a failed pull. The timeout keeps a failed IME request from leaving
 * the composer stuck forever.
 */
internal class ComposerKeyboardPopHold(private val timeoutMs: Long = 650L) {
    var isHolding: Boolean = false
        private set
    private var expiresAtMs: Long = 0L

    fun beginPop(nowMs: Long) {
        isHolding = true
        expiresAtMs = nowMs + timeoutMs
    }

    fun endPop(cancelled: Boolean, nowMs: Long) {
        isHolding = cancelled && nowMs < expiresAtMs
    }

    fun shouldHold(nowMs: Long): Boolean {
        if (!isHolding) return false
        if (nowMs >= expiresAtMs) {
            isHolding = false
            return false
        }
        return true
    }
}

/** Makes the composer bar itself follow a downward pull while the IME is
 * visible. Compose's IME controller performs the final dismissal at release.
 * The same modifier is used by Chief and terminal, so a horizontal or upward
 * drag remains available to the pager/text editor. */
@Composable
internal fun rememberComposerPullModifier(keyboardVisible: Boolean, dismissKeyboard: () -> Unit): Modifier {
    var offset by remember { mutableFloatStateOf(0f) }
    val scope = rememberCoroutineScope()
    val popHold = remember { ComposerKeyboardPopHold() }
    LaunchedEffect(keyboardVisible) {
        if (!keyboardVisible && popHold.isHolding) {
            popHold.endPop(cancelled = false, nowMs = System.currentTimeMillis())
        }
    }
    return Modifier.graphicsLayer { translationY = offset }
        .pointerInput(keyboardVisible) {
            var accepted = false
            detectVerticalDragGestures(
                onVerticalDrag = { change, amount ->
                    if (!keyboardVisible || (!accepted && amount <= 0f)) return@detectVerticalDragGestures
                    accepted = true
                    change.consume()
                    offset = (offset + amount).coerceAtLeast(0f)
                },
                onDragEnd = {
                    val now = System.currentTimeMillis()
                    if (accepted && offset >= ComposerBehavior.pullSlopPx) {
                        popHold.beginPop(now)
                        dismissKeyboard()
                    } else {
                        popHold.endPop(cancelled = false, nowMs = now)
                    }
                    val start = offset
                    scope.launch {
                        while (popHold.shouldHold(System.currentTimeMillis())) delay(16)
                        animate(start, 0f, animationSpec = spring(stiffness = 700f)) { value, _ -> offset = value }
                    }
                },
                onDragCancel = {
                    popHold.endPop(cancelled = false, nowMs = System.currentTimeMillis())
                    val start = offset
                    scope.launch {
                        animate(start, 0f, animationSpec = spring(stiffness = 700f)) { value, _ -> offset = value }
                    }
                },
            )
        }
}

