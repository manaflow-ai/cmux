package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

internal fun emptyAgentName(harness: String) = when (harness.trim().lowercase()) {
    "", "claude", "claude-code" -> "Claude"
    "codex" -> "Codex"
    "gemini" -> "Gemini"
    else -> harness.trim()
}

/** The same harness label is used by the header and the first-message prompt.
 * A pushed empty tab may carry an agent display name while its config is still blank. */
internal fun displayAgentName(originAgent: String?, harness: String, demo: Boolean): String {
    val configured = harness.trim()
    val origin = originAgent?.trim().orEmpty()
    return when {
        configured.isNotEmpty() -> emptyAgentName(configured)
        origin.isNotEmpty() -> emptyAgentName(origin)
        demo -> "Claude"
        else -> "Agent"
    }
}

internal fun emptyPromptFits(content: Int, available: Int, margin: Int): Boolean =
    content > 0 && available - content >= 2 * margin

/** A debug test can inspect the center of the visible prompt before the frame is presented.
 * No transcript, account, draft or workspace data is exposed to the observer. */
internal object AgentPromptProbe {
    @Volatile var centerInWindow: ((Float) -> Unit)? = null
}

private class PromptPlacement {
    var coordinates: LayoutCoordinates? = null
}

@Composable
internal fun AgentEmptyState(agent: String, workspace: String?, mac: String?) {
    val observer = if (BuildConfig.DEBUG) AgentPromptProbe.centerInWindow else null
    val probe = if (observer == null) Modifier else {
        val placement = remember { PromptPlacement() }
        Modifier.onPlaced { placement.coordinates = it }.drawWithContent {
            drawContent()
            placement.coordinates?.takeIf { it.isAttached }?.let {
                observer(it.localToWindow(Offset(size.width / 2, size.height / 2)).y)
            }
        }
    }
    // Measure the whole prompt, even when a keyboard leaves almost no space.
    // A single layout pass keeps it centered from its very first visible frame.
    Layout(modifier = Modifier.fillMaxSize(), content = {
        Column(
            Modifier.testTag("agentChat.emptyState").then(probe).padding(horizontal = 20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Text("What should $agent do?", fontSize = 20.sp, lineHeight = 25.sp,
                fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
            val context = listOfNotNull(workspace, mac).filter { it.isNotBlank() }.joinToString(" on ")
            if (context.isNotEmpty()) {
                Text(context, fontSize = 15.sp, lineHeight = 20.sp, textAlign = TextAlign.Center,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }) { children, constraints ->
        val prompt = children.single().measure(Constraints(maxWidth = constraints.maxWidth))
        val width = constraints.maxWidth
        val height = constraints.maxHeight
        val fits = emptyPromptFits(prompt.height, height, 8.dp.roundToPx())
        layout(width, height) {
            if (fits) prompt.placeRelative((width - prompt.width) / 2, (height - prompt.height) / 2)
        }
    }
}
