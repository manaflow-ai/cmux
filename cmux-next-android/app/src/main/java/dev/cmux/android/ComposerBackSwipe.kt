package dev.cmux.android

import androidx.activity.compose.PredictiveBackHandler
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.spring
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.layout.onSizeChanged
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.collect

/** Geometry and commit policy for the native Android back-progress gesture. */
internal object ComposerBackSwipe {
    const val commitProgress = .5f

    fun clampedProgress(progress: Float): Float = progress.coerceIn(0f, 1f)

    fun translation(progress: Float, widthPx: Float): Float =
        clampedProgress(progress) * widthPx.coerceAtLeast(0f)

    fun commits(progress: Float): Boolean = clampedProgress(progress) >= commitProgress
}

/** State shared by a pushed page and every composer it contains. */
internal class ComposerBackSwipeState {
    var progress by mutableFloatStateOf(0f)
        private set
    var widthPx by mutableFloatStateOf(0f)
        private set

    fun onProgress(progress: Float) {
        this.progress = ComposerBackSwipe.clampedProgress(progress)
    }

    fun onSizeChanged(size: IntSize) {
        widthPx = size.width.toFloat()
    }

    fun reset() {
        progress = 0f
    }

    suspend fun springBack() {
        val start = progress
        animate(start, 0f, animationSpec = spring(stiffness = 700f)) { value, _ -> progress = value }
    }
}

@Composable
internal fun rememberComposerBackSwipeState(): ComposerBackSwipeState = remember { ComposerBackSwipeState() }

/** Applies one translation to the entire page, keeping its composer rigidly
 * attached while Android reports predictive-back progress. */
internal fun Modifier.composerBackSwipeSurface(state: ComposerBackSwipeState): Modifier =
    onSizeChanged(state::onSizeChanged).graphicsLayer {
        translationX = ComposerBackSwipe.translation(state.progress, state.widthPx)
    }

/** One owner for a pushed page's normal and predictive back events. Register
 * this before page content so Android's dispatcher keeps the existing nested
 * sheet, selection and pager handlers as the higher-priority owners. */
@Composable
internal fun ComposerBackSwipeHandler(
    state: ComposerBackSwipeState,
    enabled: Boolean,
    onBack: () -> Unit,
) {
    PredictiveBackHandler(enabled = enabled) { progress: Flow<androidx.activity.BackEventCompat> ->
        try {
            progress.collect { event -> state.onProgress(event.progress) }
            // A completed callback is the platform's commit decision. If a
            // device delivers completion before a final progress sample, snap
            // the page to the committed side before changing the route.
            if (!ComposerBackSwipe.commits(state.progress)) state.onProgress(1f)
            onBack()
        } catch (cancelled: CancellationException) {
            state.springBack()
            throw cancelled
        } finally {
            // The platform has already decided commit or cancellation when
            // this callback returns. Never leave a committed page at an
            // intermediate translation if its route stays mounted.
            state.reset()
        }
    }
}
