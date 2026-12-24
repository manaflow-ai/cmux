package dev.cmux.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.unit.dp
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.sin

internal enum class TerminalJoystickLook(val id: String) {
    DOT("dot"), CHEVRONS("chevrons"), DIAL("dial"), KNURL("knurl"), DPAD("dpad"), STICK("stick"), BLOOM("bloom");

    companion object {
        fun fromStored(value: String?) = entries.firstOrNull { it.id == value } ?: BLOOM
    }
}

private val quarterTurn = PI.toFloat() / 2f

private fun heading(direction: String?) = when (direction) {
    "right" -> 0f
    "down" -> quarterTurn
    "left" -> 2 * quarterTurn
    "up" -> 3 * quarterTurn
    else -> null
}

internal fun terminalJoystickEmphasis(angle: Float, direction: String?): Float {
    val target = heading(direction) ?: return 0f
    val delta = abs(angle - target) % (4 * quarterTurn)
    return (1f - minOf(delta, 4 * quarterTurn - delta) / quarterTurn).coerceAtLeast(0f)
}

/** Draw in a 28-unit circle. The input reducer always receives the original pointer pixels. */
@Composable
internal fun TerminalJoystickVisual(look: TerminalJoystickLook, drag: TerminalJoystickDrag, palette: TerminalPalette) {
    Canvas(Modifier.size(28.dp)) {
        val pixels = size.minDimension / 28f
        if (pixels <= 0f) return@Canvas
        val origin = Offset(14f, 14f)
        val ink = palette.foreground
        val direction = drag.held
        val touching = drag.pointer >= 0
        val delta = drag.offset / pixels
        val distance = delta.getDistance()
        val thumb = origin + delta * (14f / distance.coerceAtLeast(14f))
        scale(pixels, pivot = Offset.Zero) {
            fun axis(angle: Float) = Offset(cos(angle), sin(angle))
            fun cap(diameter: Float, at: Offset = thumb, edge: Boolean = true) {
                drawCircle(Color.White.copy(alpha = .9f), diameter / 2f, at)
                if (edge) drawCircle(Color.Black.copy(alpha = .16f), diameter / 2f, at, style = Stroke(.5f))
            }
            fun arrow(angle: Float, alpha: Float, radius: Float, filled: Boolean = false) {
                val radial = axis(angle)
                val tangent = axis(angle + quarterTurn) * (if (filled) 2f else 2.9f)
                val base = origin + radial * (radius - 1.5f)
                val tip = origin + radial * (radius + 1.5f)
                val left = base - tangent
                val right = base + tangent
                val color = ink.copy(alpha = alpha)
                if (filled) {
                    val path = Path().apply {
                        moveTo(left.x, left.y)
                        lineTo(tip.x, tip.y)
                        lineTo(right.x, right.y)
                        close()
                    }
                    drawPath(path, color)
                } else {
                    drawLine(color, left, tip, 1.5f, StrokeCap.Round)
                    drawLine(color, tip, right, 1.5f, StrokeCap.Round)
                }
            }
            when (look) {
                TerminalJoystickLook.DOT -> cap(12f, edge = false)
                TerminalJoystickLook.CHEVRONS, TerminalJoystickLook.BLOOM -> {
                    val bloom = look == TerminalJoystickLook.BLOOM
                    repeat(4) { index ->
                        val angle = index * quarterTurn
                        val lit = terminalJoystickEmphasis(angle, direction)
                        when {
                            bloom && !touching -> drawCircle(ink.copy(alpha = .5f), 1f, origin + axis(angle) * 11.6f)
                            bloom -> arrow(angle, if (direction == null) .9f else .3f + .7f * lit, 10.5f + lit)
                            else -> {
                                val opacity = if (direction != null) .22f + .78f * lit else if (touching) .85f else .6f
                                arrow(angle, opacity, 10f + lit * 1.2f)
                            }
                        }
                    }
                    if (bloom) cap(12f, edge = false) else cap(9f)
                }
                TerminalJoystickLook.DIAL -> {
                    val reach = if (distance < 24f) .99f else if (distance < 48f) .66f else .33f
                    repeat(12) { index ->
                        val angle = index * quarterTurn / 3f
                        val major = index % 3 == 0
                        val lit = terminalJoystickEmphasis(angle, direction) >= reach
                        val opacity = if (lit) 1f else if (major) .5f else .28f
                        val ray = axis(angle)
                        drawLine(ink.copy(alpha = opacity), origin + ray * (if (major) 11.4f else 11.7f),
                            origin + ray * 13.2f, if (major) 1.3f else 1f, StrokeCap.Round)
                    }
                    cap(if (touching && direction == null) 15.6f else 17f, origin)
                    val ray = axis(heading(direction) ?: -quarterTurn)
                    drawLine(Color.Black.copy(alpha = .55f), origin + ray * 2.1f, origin + ray * 7.1f, 1.6f, StrokeCap.Round)
                }
                TerminalJoystickLook.KNURL -> {
                    repeat(24) { index ->
                        val angle = index * quarterTurn / 6f
                        val lit = terminalJoystickEmphasis(angle, direction)
                        val opacity = (if (touching) .45f else .32f) + .6f * lit
                        val ray = axis(angle)
                        drawLine(ink.copy(alpha = opacity.coerceAtMost(1f)), origin + ray * 10.2f,
                            origin + ray * 12.6f, 1f, StrokeCap.Round)
                    }
                    cap(9f)
                }
                TerminalJoystickLook.DPAD -> {
                    val arm = ink.copy(alpha = .16f)
                    drawRoundRect(arm, Offset(10.5f, 3.5f), Size(7f, 21f), CornerRadius(2f))
                    drawRoundRect(arm, Offset(3.5f, 10.5f), Size(21f, 7f), CornerRadius(2f))
                    repeat(4) { index ->
                        val angle = index * quarterTurn
                        val lit = terminalJoystickEmphasis(angle, direction)
                        arrow(angle, if (direction == null) .7f else .35f + .65f * lit, 7.6f, filled = true)
                    }
                    cap(if (touching) 8f else 5f, edge = false)
                }
                TerminalJoystickLook.STICK -> {
                    drawCircle(ink.copy(alpha = if (touching) .2f else .13f), 11.5f, origin)
                    val highlight = Brush.radialGradient(listOf(Color.White, Color.LightGray), thumb - Offset(2f, 3f), 12f)
                    drawCircle(highlight, if (touching) 8.46f else 9f, thumb)
                    drawCircle(Color.Black.copy(alpha = .12f), 5f, thumb, style = Stroke(.65f))
                }
            }
        }
    }
}
