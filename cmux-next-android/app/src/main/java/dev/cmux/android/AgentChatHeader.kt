package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowLeft
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** Only a chat pushed onto another screen's stack owns its own navigation bar. */
internal data class AgentChatOrigin(
    val back: () -> Unit,
    val fromFeed: Boolean = false,
    val workspace: String? = null,
    val agent: String? = null,
    val fallbackTitle: String? = null,
    val openWorkspace: (() -> Unit)? = null,
)

// Direct launches correspond to the pushed iOS kbd-chat and disclosure-chat fixtures.
// A workspace preview can instead embed these same transcripts in a real tab.
internal fun pushedAgentScene(start: String, route: String, demo: Boolean, wide: Boolean, embedded: Boolean): Boolean =
    demo && !wide && !embedded && route == start &&
        (route == "agent" || route == "agent-incoming" || route == "agent-markdown" ||
            route == "agent-list" || route.startsWith("agent-list-"))

internal enum class AgentHeaderAction {
    Artifacts, Edits, Info, Copy, Find, Turns, Display, Model, Actions, Share, Stop,
}

internal enum class AgentHeaderStatus(val label: String) {
    Loading("Loading"), Offline("Offline"), Waiting("Waiting for input"), Working("Working"), Idle("Idle"),
}

internal fun agentHeaderStatus(
    loading: Boolean, offline: Boolean, busy: Boolean, rows: List<AgentRow>,
): AgentHeaderStatus = when {
    loading -> AgentHeaderStatus.Loading
    offline -> AgentHeaderStatus.Offline
    rows.any { it.resolved == null && (it.kind == AgentRowKind.QUESTION || it.kind == AgentRowKind.PERMISSION) } ->
        AgentHeaderStatus.Waiting
    busy -> AgentHeaderStatus.Working
    else -> AgentHeaderStatus.Idle
}

@Composable
private fun AgentNavigationButton(label: String, icon: ImageVector, click: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Box(
        Modifier.size(48.dp).clip(CircleShape).clickable(role = Role.Button, onClick = click)
            .padding(2.dp).background(colors.surface, CircleShape)
            .border(1.dp, colors.onSurface.copy(alpha = .08f), CircleShape),
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, label, Modifier.size(24.dp), tint = colors.onSurface)
    }
}

@Composable
internal fun AgentChatHeader(
    origin: AgentChatOrigin,
    title: String,
    agent: String,
    status: AgentHeaderStatus,
    hasRows: Boolean,
    hasChanges: Boolean,
    canStop: Boolean,
    action: (AgentHeaderAction) -> Unit,
) {
    var more by remember { mutableStateOf(false) }
    var titleMenu by remember { mutableStateOf(false) }
    val palette = MaterialTheme.colorScheme
    val statusColor = when (status) {
        AgentHeaderStatus.Loading, AgentHeaderStatus.Offline -> palette.outline
        AgentHeaderStatus.Waiting, AgentHeaderStatus.Working -> Color(0xffffb800)
        AgentHeaderStatus.Idle -> Color(0xff34c759)
    }
    fun choose(selected: AgentHeaderAction) {
        more = false
        titleMenu = false
        action(selected)
    }
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 4.dp)
            .testTag("agent.standalone.header"),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        AgentNavigationButton(
            if (origin.fromFeed) "Back to Feed" else "Back to Workspaces",
            Icons.AutoMirrored.Outlined.KeyboardArrowLeft, origin.back,
        )
        Box(Modifier.weight(1f), contentAlignment = Alignment.Center) {
            Column(
                Modifier.widthIn(max = 240.dp).heightIn(min = 48.dp).testTag("agent.header.title")
                    .semantics { stateDescription = status.label }
                    .clickable(role = Role.Button) { titleMenu = true }
                    .padding(horizontal = 6.dp),
                verticalArrangement = Arrangement.Center,
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Text(
                    title, color = palette.onSurface, fontWeight = FontWeight.SemiBold,
                    fontSize = 17.sp, lineHeight = 21.sp, letterSpacing = 0.sp,
                    maxLines = 1, overflow = TextOverflow.Ellipsis,
                )
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                    Box(Modifier.size(6.dp).background(statusColor, CircleShape))
                    Text(
                        listOfNotNull(agent, origin.workspace?.takeIf { it.isNotBlank() }).joinToString(" · "),
                        color = palette.onSurfaceVariant, fontSize = 13.sp, lineHeight = 17.sp, letterSpacing = 0.sp,
                        maxLines = 1, overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            DropdownMenu(titleMenu, { titleMenu = false }) {
                DropdownMenuItem({ Text("Files and Artifacts") }, { choose(AgentHeaderAction.Artifacts) })
                DropdownMenuItem({ Text("Agent Edits") }, { choose(AgentHeaderAction.Edits) }, enabled = hasChanges)
                DropdownMenuItem({ Text("Session Info") }, { choose(AgentHeaderAction.Info) })
                DropdownMenuItem({ Text("Copy…") }, { choose(AgentHeaderAction.Copy) })
                DropdownMenuItem({ Text("Find in Chat…") }, { choose(AgentHeaderAction.Find) }, enabled = hasRows)
                DropdownMenuItem({ Text("Jump to Turn…") }, { choose(AgentHeaderAction.Turns) }, enabled = hasRows)
                DropdownMenuItem({ Text("Text and Width…") }, { choose(AgentHeaderAction.Display) })
                DropdownMenuItem({ Text("Model and effort") }, { choose(AgentHeaderAction.Model) })
                DropdownMenuItem({ Text("More Actions…") }, { choose(AgentHeaderAction.Actions) })
            }
        }
        Box {
            AgentNavigationButton(
                stringResource(R.string.ios_chief_mobile_chief_menu_more), Icons.Outlined.MoreHoriz,
            ) { more = true }
            DropdownMenu(more, { more = false }) {
                DropdownMenuItem({ Text("Files and Artifacts") }, { choose(AgentHeaderAction.Artifacts) },
                    leadingIcon = { Icon(Icons.Outlined.Folder, null) })
                DropdownMenuItem({ Text("Share Transcript") }, { choose(AgentHeaderAction.Share) }, enabled = hasRows,
                    leadingIcon = { Icon(Icons.Outlined.IosShare, null) })
                origin.openWorkspace?.let { visit ->
                    DropdownMenuItem({ Text("Open in Workspaces") }, { more = false; visit() },
                        leadingIcon = { Icon(Icons.Outlined.OpenInNew, null) })
                }
                DropdownMenuItem(
                    { Text("Stop Agent", color = if (canStop) palette.error else LocalContentColor.current) },
                    { choose(AgentHeaderAction.Stop) }, enabled = canStop,
                    leadingIcon = { Icon(Icons.Outlined.StopCircle, null) },
                )
            }
        }
    }
}
