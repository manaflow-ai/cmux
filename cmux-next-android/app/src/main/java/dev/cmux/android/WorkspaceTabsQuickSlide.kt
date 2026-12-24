package dev.cmux.android

import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.PI
import kotlin.math.sin
import kotlin.math.sqrt

/** A small value type used by the quick-slide layer. Keeping geometry independent of Android
 * graphics classes makes the math deterministic on the JVM and gives the UI one place to
 * interpolate the dock preview into the selected page. */
internal data class WorkspaceQuickSlideSize(val width: Float, val height: Float)

internal data class WorkspaceQuickSlideRect(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
) {
    val width: Float get() = right - left
    val height: Float get() = bottom - top
    fun edgeDistance(other: WorkspaceQuickSlideRect): Float = maxOf(
        abs(left - other.left), abs(top - other.top), abs(right - other.right), abs(bottom - other.bottom),
    )
}

/** The row's equal cells. Positions beyond either edge intentionally clamp to the first/last tab. */
internal data class WorkspaceQuickSlideTrack(val count: Int, val start: Float, val length: Float) {
    fun indexAt(position: Float): Int {
        if (count <= 0 || length <= 0f) return 0
        return ((position - start) / length * count).toInt().coerceIn(0, count - 1)
    }

    fun center(index: Int): Float {
        if (count <= 0) return start
        return start + (index.coerceIn(0, count - 1) + .5f) * length / count
    }
}

/** Dock's continuous magnification. It is evaluated in the draw pass, so a held finger does not
 * rebuild every tab card and no card can jump when the focused tab changes. */
internal data class WorkspaceQuickSlideFisheye(
    val track: WorkspaceQuickSlideTrack,
    val magnification: Float,
    val radius: Float,
) {
    val baseTile: Float get() = min(34f, track.length / max(1, track.count) * .82f)

    fun scale(distance: Float): Float {
        if (abs(distance) >= radius || radius <= 0f) return 1f
        return 1f + (magnification - 1f) * (1f + cos(PI.toFloat() * distance / radius)) / 2f
    }

    fun position(base: Float, focus: Float): Float {
        if (radius <= 0f) return base
        val d = (base - focus).coerceIn(-radius, radius)
        val integral = d / 2f + radius / (2f * PI.toFloat()) * sin(PI.toFloat() * d / radius)
        return base + (magnification - 1f) * integral
    }

    fun item(index: Int, focus: Float): Pair<Float, Float> {
        val center = track.center(index)
        return position(center, focus) to (baseTile * scale(center - focus))
    }

    fun focusForFinger(x: Float): Float {
        if (track.count <= 0) return track.start
        val low = track.center(0)
        val high = track.center(track.count - 1)
        return when {
            x < low -> low - (low - x) * .25f
            x > high -> high + (x - high) * .25f
            else -> x
        }
    }

    companion object {
        fun make(count: Int, start: Float, length: Float, viewport: Float? = null): WorkspaceQuickSlideFisheye {
            val track = WorkspaceQuickSlideTrack(count, start, length)
            val cell = length / max(1, count)
            val base = min(34f, cell * .82f)
            val seen = min(length, viewport ?: length)
            val radius = min(seen, max(2.5f * cell, 64f))
            val wanted = 54f / max(1f, base)
            val allowed = 1f + .6f * seen / max(1f, radius)
            return WorkspaceQuickSlideFisheye(track, max(1f, min(wanted, allowed)), radius)
        }
    }
}

/** The geometry and timing used while a quick-slide dock card opens into a page. */
internal object WorkspaceQuickSlideLanding {
    const val cardRadius = 18f
    const val durationSeconds = .4f
    private const val x1 = .2f
    private const val y1 = .1f
    private const val x2 = .2f
    private const val y2 = 1f

    fun dockedCard(
        focus: Float,
        top: Float,
        card: WorkspaceQuickSlideSize,
        screenWidth: Float,
        bottom: Float,
        open: Float,
        margin: Float = 12f,
        safeLeading: Float = 0f,
        safeTrailing: Float = 0f,
    ): WorkspaceQuickSlideRect {
        val width = card.width
        val height = max(1f, min(card.height, bottom - top))
        val center = focus.coerceIn(
            safeLeading + width / 2f + margin,
            screenWidth - safeTrailing - width / 2f - margin,
        )
        val scale = (.86f + .14f * open).coerceIn(.86f, 1f)
        return WorkspaceQuickSlideRect(
            center - width * scale / 2f,
            top,
            center + width * scale / 2f,
            top + height * scale,
        )
    }

    fun rect(from: WorkspaceQuickSlideRect, to: WorkspaceQuickSlideRect, progress: Float): WorkspaceQuickSlideRect {
        val p = progress.coerceIn(0f, 1f)
        return WorkspaceQuickSlideRect(
            from.left + (to.left - from.left) * p,
            from.top + (to.top - from.top) * p,
            from.right + (to.right - from.right) * p,
            from.bottom + (to.bottom - from.bottom) * p,
        )
    }

    fun radius(from: Float, to: Float, progress: Float): Float {
        val p = progress.coerceIn(0f, 1f)
        return from + (to - from) * p
    }

    /** Cubic timing curve (0.2,0.1,0.2,1) solved for x with bisection. */
    fun timing(t: Float): Float {
        if (t <= 0f) return 0f
        if (t >= 1f) return 1f
        fun bezier(a: Float, b: Float, u: Float): Float =
            3f * (1f - u) * (1f - u) * u * a + 3f * (1f - u) * u * u * b + u * u * u
        var low = 0f
        var high = 1f
        repeat(40) {
            val u = (low + high) / 2f
            if (bezier(x1, x2, u) < t) low = u else high = u
        }
        return bezier(y1, y2, (low + high) / 2f)
    }

    fun cardSize(screenWidth: Float, screenHeight: Float): WorkspaceQuickSlideSize {
        val width = min(190f, screenWidth * .46f)
        return WorkspaceQuickSlideSize(width, (width * screenHeight / max(1f, screenWidth)).let { kotlin.math.round(it) })
    }

    fun contentScale(cardWidth: Float, pageWidth: Float): Float = if (pageWidth > 0f) cardWidth / pageWidth else 1f

    fun smoothstep(a: Float, b: Float, value: Float): Float {
        val t = ((value - a) / max(.0001f, b - a)).coerceIn(0f, 1f)
        return t * t * (3f - 2f * t)
    }
}

/** Preview texture budget used while quick-slide cards are held. */
internal object WorkspaceQuickSlidePreviewBudget {
    const val bytes = 24 * 1024 * 1024
    const val floor = .75f
    const val ceiling = 2f

    fun scale(count: Int, card: WorkspaceQuickSlideSize, display: Float, budgetBytes: Int = bytes): Float {
        val area = max(1f, card.width * card.height) * 4f
        val fit = sqrt(budgetBytes.toFloat() / (max(1, count) * area))
        return minOf(max(display, 1f), ceiling, max(floor, fit))
    }

    fun cost(count: Int, card: WorkspaceQuickSlideSize, scale: Float): Int {
        val width = kotlin.math.ceil(card.width * scale).toInt()
        val height = kotlin.math.ceil(card.height * scale).toInt()
        return count * width * height * 4
    }
}
