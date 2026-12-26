package dev.cmux.android

import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp

/** Feed's agent marks mirror the iOS branded symbols without shipping a remote image or font. */
internal enum class FeedAgentKind { CLAUDE, CODEX }

internal fun feedAgentKind(name: String): FeedAgentKind? = when {
    name.trim().lowercase().startsWith("claude") -> FeedAgentKind.CLAUDE
    name.trim().lowercase().startsWith("codex") -> FeedAgentKind.CODEX
    else -> null
}

@Composable
internal fun FeedAgentMark(name: String, modifier: Modifier = Modifier) {
    val kind = feedAgentKind(name) ?: return
    val color = when (kind) {
        FeedAgentKind.CLAUDE -> Color(0xffda7954)
        FeedAgentKind.CODEX -> Color(0xff6f7382)
    }
    androidx.compose.material3.Icon(
        androidx.compose.ui.res.painterResource(if (kind == FeedAgentKind.CLAUDE) R.drawable.agent_claude else R.drawable.agent_codex),
        contentDescription = "$name agent",
        modifier = modifier.size(28.dp).testTag("feed.agent-mark.${kind.name.lowercase()}"),
        tint = color,
    )
}
