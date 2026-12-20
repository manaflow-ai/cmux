package dev.cmux.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.unit.dp
import androidx.compose.ui.platform.testTag
import androidx.compose.material3.MaterialTheme

/**
 * The compact mark used by the New Workspace panel. `tag` is an iOS ComposeGlyphRole
 * name (for example `workspaces.newTerminal`), while [icon] remains the platform's
 * semantic fallback for the Symbols family. Developer switches intentionally affect
 * presentation only, so the row's action and accessibility label are unchanged.
 */
@Composable
internal fun WorkspaceComposeMark(tag: String, icon: ImageVector) {
    val prefs = LocalPrefs.current
    val iconStyle = prefs.getString("devswitch.compose.icons", "tile") ?: "tile"
    val family = prefs.getString("devswitch.compose.glyphs", "symbols") ?: "symbols"
    val colors = MaterialTheme.colorScheme
    val role = tag.substringAfterLast('.').lowercase()
    val mark = when (family) {
        "prompt" -> when (role) {
            "newterminal" -> ">_"
            "newbrowser" -> "://"
            "newagentworkspace", "newagentchat", "newagentchaton" -> "!!"
            "openfolder", "browsefolders" -> "~/"
            "newgroup" -> "{}"
            "openrecent" -> "@"
            "mac" -> "<>"
            else -> null
        }
        else -> null
    }
    val shape = when (iconStyle) {
        "circle" -> CircleShape
        "bare", "baseline" -> RoundedCornerShape(4.dp)
        else -> RoundedCornerShape(9.dp)
    }
    val tinted = when (iconStyle) {
        "filled" -> colors.primary
        "soft" -> colors.primary.copy(alpha = .12f)
        "tile" -> colors.surfaceVariant.copy(alpha = .55f)
        "circle" -> colors.surfaceVariant.copy(alpha = .65f)
        else -> Color.Transparent
    }
    Box(
        Modifier
            .size(30.dp)
            .testTag("$tag.mark")
            .clip(shape)
            .background(tinted)
            .then(if (iconStyle == "tile" || iconStyle == "circle") Modifier.border(1.dp, colors.outlineVariant, shape) else Modifier),
        contentAlignment = Alignment.Center,
    ) {
        if (mark != null) {
            androidx.compose.material3.Text(
                text = mark,
                color = if (iconStyle == "filled") colors.onPrimary else colors.onSurface,
                style = MaterialTheme.typography.labelSmall,
                maxLines = 1,
            )
        } else if (family == "orbit") {
            Canvas(Modifier.size(19.dp)) {
                val stroke = 1.5.dp.toPx()
                drawCircle(colors.onSurface, radius = size.minDimension * .27f, style = androidx.compose.ui.graphics.drawscope.Stroke(stroke))
                drawOval(
                    color = colors.onSurface.copy(alpha = .65f),
                    topLeft = Offset.Zero,
                    size = Size(size.width, size.height),
                    style = androidx.compose.ui.graphics.drawscope.Stroke(stroke),
                )
            }
        } else if (family == "sidebar") {
            Canvas(Modifier.size(19.dp)) {
                val stroke = 1.5.dp.toPx()
                drawRoundRect(colors.onSurface.copy(alpha = .2f), cornerRadius = androidx.compose.ui.geometry.CornerRadius(3.dp.toPx()))
                drawLine(colors.onSurface, Offset(size.width * .3f, 2.dp.toPx()), Offset(size.width * .3f, size.height - 2.dp.toPx()), strokeWidth = stroke)
                drawLine(colors.onSurface, Offset(size.width * .48f, size.height * .35f), Offset(size.width * .85f, size.height * .35f), strokeWidth = stroke)
                drawLine(colors.onSurface, Offset(size.width * .48f, size.height * .65f), Offset(size.width * .75f, size.height * .65f), strokeWidth = stroke)
            }
        } else if (family == "pixel") {
            Canvas(Modifier.size(19.dp)) {
                val unit = size.minDimension / 6f
                for (x in 1..4) for (y in 1..4) if ((x + y) % 2 == 0)
                    drawRect(colors.onSurface, Offset(x * unit, y * unit), Size(unit * .8f, unit * .8f))
            }
        } else if (family == "duotone") {
            Canvas(Modifier.size(19.dp)) {
                drawCircle(colors.onSurface.copy(alpha = .35f), radius = size.minDimension * .45f)
                drawCircle(colors.onSurface, radius = size.minDimension * .24f)
                drawLine(colors.onSurface, Offset(size.width * .5f, 0f), Offset(size.width, size.height * .5f), strokeWidth = 1.5.dp.toPx())
            }
        } else {
            Icon(
                imageVector = icon,
                contentDescription = null,
                modifier = Modifier.size(if (iconStyle == "bare" || iconStyle == "baseline") 22.dp else 19.dp),
                tint = if (iconStyle == "filled") colors.onPrimary else colors.onSurface,
            )
        }
    }
}
