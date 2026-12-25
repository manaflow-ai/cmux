package dev.cmux.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Code
import androidx.compose.material.icons.outlined.Terminal
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.sp
import kotlin.math.max

/** Agent family and tone rules shared by directory rows, incoming cards and hand-off marks. */
internal data class AgentMarkSpec(val family: String, val light: Color, val dark: Color)

private val markFamilies = setOf("claude", "codex", "cursor", "gemini", "opencode")
private val knownFamilies = markFamilies + "terminal"

internal fun agentFamily(raw: String?): String? {
    val value = raw?.trim()?.lowercase()?.takeIf { it.isNotEmpty() } ?: return null
    val exact = value.substringBefore(':')
    if (exact in knownFamilies) return exact
    return value.split('-', '_', '/').firstOrNull { it in knownFamilies }
}

internal fun agentMarkSpec(raw: String?): AgentMarkSpec? = agentFamily(raw)?.takeIf { it in markFamilies }?.let { family ->
    when (family) {
        "claude" -> AgentMarkSpec(family, Color(0xffd97757), Color(0xffd97757))
        // Codex's brand mark is monochrome, with the circle following the appearance.
        "codex" -> AgentMarkSpec(family, Color.Black, Color.White)
        "cursor" -> AgentMarkSpec(family, Color(0xff5b5bd6), Color(0xffa7a7ff))
        "gemini" -> AgentMarkSpec(family, Color(0xff4285f4), Color(0xff8ab4f8))
        else -> AgentMarkSpec(family, Color(0xff6e6e73), Color(0xffd1d1d6))
    }
}

internal fun agentTone(identity: String?, assigned: Int? = null): Int? {
    if (assigned != null) return assigned.mod(5)
    if (identity == null) return null
    // iOS AgentTones.hashTone uses UTF-16 code units, not Unicode scalar values.
    var hash = 0x811c9dc5u
    identity.toCharArray().forEach { unit -> hash = (hash xor unit.code.toUInt()) * 0x01000193u }
    return (hash % 5u).toInt()
}

internal fun agentToneColor(tone: Int?): Color = when (tone?.mod(5)) {
    0 -> Color(0xff3fb950)
    1 -> Color(0xffa371f7)
    2 -> Color(0xffd29922)
    3 -> Color(0xff39c5cf)
    4 -> Color(0xffdb61a2)
    else -> Color(0xff8e8e93)
}

internal fun agentMarkFallback(raw: String?): ImageVector = when (agentFamily(raw)) {
    "terminal" -> Icons.Outlined.Terminal
    else -> Icons.Outlined.Code
}

private fun Modifier.avatarCircle(color: Color, size: Dp) = this.size(size).clip(CircleShape).background(color)

/** The iOS AgentAvatarMark equivalent for a directory or hand-off surface. */
@Composable
internal fun AgentAvatarMarkView(harness: String, size: Dp = 32.dp, modifier: Modifier = Modifier) {
    val spec = remember(harness) { agentMarkSpec(harness) }
    val dark = androidx.compose.material3.MaterialTheme.colorScheme.background.luminance() < .5f
    val tint = spec?.let { if (dark) it.dark else it.light }
    Box(
        modifier.avatarCircle(
            tint?.copy(alpha = if (dark) .22f else .12f)
                ?: androidx.compose.material3.MaterialTheme.colorScheme.onSurface.copy(alpha = .06f), size,
        ), contentAlignment = Alignment.Center,
    ) {
        if (spec != null) AgentMarkGlyph(spec.family, size * .5f, tint ?: Color.White)
        else Icon(agentMarkFallback(harness), harness, Modifier.size(size * .42f))
    }
}

/** The iOS AgentSenderIcon equivalent. A family mark carries a small session-tone badge. */
@Composable
internal fun AgentSenderMark(harness: String?, identity: String?, assignedTone: Int? = null, size: Dp = 16.dp) {
    val spec = remember(harness) { agentMarkSpec(harness) }
    val tone = agentTone(identity, assignedTone)
    val badge = size * .5f
    Box(Modifier.size(size), contentAlignment = Alignment.Center) {
        if (spec != null) AgentMarkGlyph(spec.family, size * .78f, if (spec.family == "codex")
            if (androidx.compose.material3.MaterialTheme.colorScheme.background.luminance() < .5f) Color.White else Color.Black
            else if (androidx.compose.material3.MaterialTheme.colorScheme.background.luminance() < .5f) spec.dark else spec.light)
        else Box(Modifier.size(size * .625f).clip(CircleShape).background(agentToneColor(tone)))
        if (spec != null) Box(
            Modifier.size(badge).align(Alignment.BottomEnd).clip(CircleShape)
                .background(agentToneColor(tone)),
        )
    }
}

/**
 * The providers used by New Agent Workspace on one Mac. The daemon's harness
 * catalog is authoritative when connected. An empty result keeps the chooser
 * honest while it is loading or when that Mac has no picker harnesses.
 */
@Composable
internal fun rememberAgentTrioProviders(macId: String, demo: Boolean, live: LiveSession): List<String> {
    var providers by remember(macId, demo, live) { mutableStateOf<List<String>?>(null) }
    LaunchedEffect(macId, demo, live) {
        providers = if (demo) {
            listOf("claude", "codex", "gemini")
        } else if (macId.isBlank()) {
            emptyList()
        } else {
            runCatching {
                agentMenus(live.agentRequest("_acpmux/harnesses", macId = macId), null)
                    .map { it.choice.id }
            }.getOrElse { emptyList() }
        }
    }
    return providers.orEmpty()
}

/** One logo's geometry in the AgentTrio box, expressed in dp units. */
internal data class AgentTrioLogoPlacement(
    val family: String,
    val centerX: Float,
    val centerY: Float,
    val diameter: Float,
    val tiltDegrees: Float,
)

/**
 * AgentTrio geometry shared with the iOS implementation.
 *
 * The first provider is the middle logo. Side logos are 86% of its diameter,
 * tuck 16% under it, drop by 10%, and are drawn first. Gemini's thin star is
 * optically enlarged by 1.22 so its ink reads the same size as the others.
 */
internal fun agentTrioPlacements(harnesses: List<String>, size: Float): Pair<Float, Float> {
    val providers = harnesses.mapNotNull(::agentFamily).distinct().take(3)
    if (providers.isEmpty()) return 0f to 0f
    val side = size * .86f
    val step = (size + side) / 2f - side * .16f
    val margin = providers.maxOf { family ->
        val optical = if (family == "gemini") 1.22f else 1f
        (if (family == providers.first()) size else side) * (optical - 1f) / 2f
    }
    val boxWidth = when (providers.size) {
        1 -> size + 2f * margin
        2 -> size + step - (size - side) / 2f + 2f * margin
        else -> size + 2f * (step - (size - side) / 2f) + 2f * margin
    }
    val drop = when (providers.size) {
        2 -> size * .10f / 2f
        3 -> size * .10f
        else -> 0f
    }
    val boxHeight = size + drop + 2f * margin
    return boxWidth to boxHeight
}

/**
 * The iOS AgentTrio mark used by New Chat and compact agent surfaces. Keep the
 * three logos legible while tucking the side marks behind the primary mark.
 */
@Composable
internal fun AgentTrioMark(harnesses: List<String>, size: Dp) {
    val providers = harnesses.mapNotNull(::agentFamily).distinct().take(3)
    if (providers.isEmpty()) return
    val shown = providers
    val (boxWidth, boxHeight) = agentTrioPlacements(shown, size.value)
    val density = LocalDensity.current.density
    val side = size.value * .86f
    val step = (size.value + side) / 2f - side * .16f
    val margin = max(0f, shown.maxOf { family ->
        val optical = if (family == "gemini") 1.22f else 1f
        (if (family == shown.first()) size.value else side) * (optical - 1f) / 2f
    })
    val top = margin + size.value / 2f
    val placements = when (shown.size) {
        1 -> listOf(AgentTrioLogoPlacement(shown[0], margin + size.value / 2f, top, size.value, 0f))
        2 -> listOf(
            AgentTrioLogoPlacement(shown[1], margin + size.value / 2f + step,
                top + size.value * .10f / 2f + (size.value - side) / 2f, side, 3f),
            AgentTrioLogoPlacement(shown[0], margin + size.value / 2f, top, size.value, 0f),
        )
        else -> {
            val middle = boxWidth / 2f
            listOf(
                AgentTrioLogoPlacement(shown[1], middle - step,
                    top + size.value * .10f + (size.value - side) / 2f, side, -6f),
                AgentTrioLogoPlacement(shown[2], middle + step,
                    top + size.value * .10f + (size.value - side) / 2f, side, 6f),
                AgentTrioLogoPlacement(shown[0], middle, top, size.value, 0f),
            )
        }
    }
    Box(Modifier.size(boxWidth.dp, boxHeight.dp), contentAlignment = Alignment.Center) {
        placements.forEach { placement ->
            val optical = if (placement.family == "gemini") 1.22f else 1f
            AgentTrioGlyph(placement.family, placement.diameter.dp, optical,
                modifier = Modifier.graphicsLayer {
                    translationX = (placement.centerX - boxWidth / 2f) * density
                    translationY = (placement.centerY - boxHeight / 2f) * density
                    rotationZ = placement.tiltDegrees
                })
        }
    }
}

/** Bare AgentTrio logo. Unlike an avatar row, the trio has no circular plate behind each mark. */
@Composable
private fun AgentTrioGlyph(family: String, diameter: Dp, optical: Float, modifier: Modifier = Modifier) {
    val spec = remember(family) { agentMarkSpec(family) }
    val dark = androidx.compose.material3.MaterialTheme.colorScheme.background.luminance() < .5f
    val tint = spec?.let { if (dark) it.dark else it.light }
    Box(modifier.size(diameter * optical), contentAlignment = Alignment.Center) {
        if (spec != null) {
            AgentMarkGlyph(family, diameter * optical, tint ?: Color.White)
        } else {
            androidx.compose.material3.Text(
                family.take(1).uppercase(),
                color = MaterialTheme.colorScheme.onBackground,
                fontSize = (diameter.value * optical * .72f).sp,
                fontWeight = androidx.compose.ui.text.font.FontWeight.Bold,
            )
        }
    }
}

@Composable
private fun AgentMarkGlyph(family: String, size: Dp, color: Color) {
    if (family == "claude" || family == "codex") {
        val symbol = if (family == "claude") R.drawable.agent_claude else R.drawable.agent_codex
        Icon(androidx.compose.ui.res.painterResource(symbol), null, Modifier.size(size), tint = color)
        return
    }
    Canvas(Modifier.size(size)) {
        val w = this.size.width
        val h = this.size.height
        when (family) {
            "cursor" -> drawCircle(color, radius = w * .42f, center = androidx.compose.ui.geometry.Offset(w / 2f, h / 2f), style = Stroke(w * .12f))
            "gemini" -> {
                drawLine(color, androidx.compose.ui.geometry.Offset(w * .5f, 0f), androidx.compose.ui.geometry.Offset(w * .5f, h), strokeWidth = w * .14f)
                drawLine(color, androidx.compose.ui.geometry.Offset(0f, h * .5f), androidx.compose.ui.geometry.Offset(w, h * .5f), strokeWidth = w * .14f)
            }
            else -> {
                drawLine(color, androidx.compose.ui.geometry.Offset(0f, 0f), androidx.compose.ui.geometry.Offset(w, h), strokeWidth = w * .14f)
                drawLine(color, androidx.compose.ui.geometry.Offset(w, 0f), androidx.compose.ui.geometry.Offset(0f, h), strokeWidth = w * .14f)
            }
        }
    }
}
