package dev.cmux.android

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private class MacStartActions(
    val scene: String,
    val starts: WorkspaceMacStarts,
    val start: (String) -> Unit,
)

private val LocalMacStart = compositionLocalOf<MacStartActions?> { null }

/** A wake belongs to the selected team. Scrolling the notice offscreen must not cancel a request. */
@Composable
internal fun WorkspaceMacStartProvider(
    scene: String,
    demoConnected: () -> Unit = {},
    content: @Composable () -> Unit,
) {
    val source = workspaceSource()
    val demo = source.demo
    val team = source.team
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val scope = rememberCoroutineScope()
    val route = if (demo) scene else ""
    val starts = remember(source, route) { WorkspaceMacStarts() }
    val connected by rememberUpdatedState(demoConnected)
    val roster by live.macs.collectAsState()
    val mac = source.macs.firstOrNull()
    val sample = route.removePrefix("workspaces-offline-")
    LaunchedEffect(starts, demo, roster, team, mac?.id) {
        if (!demo) {
            starts.listed(roster.filter { it.teamId == team })
        } else if (mac != null && sample in setOf("start", "starting", "refused", "unreachable", "busy")) {
            starts.listed(listOf(IdentityMac(mac.id, mac.name, false, team, standby = true)))
            when (sample) {
                "starting" -> starts.start(mac.id, send = { null })
                "refused" -> starts.start(mac.id, send = { MacWakeFailure.NOT_PAIRED })
                "busy" -> starts.start(mac.id, send = { MacWakeFailure.RATE_LIMITED })
                "unreachable" -> starts.start(mac.id, send = { MacWakeFailure.UNREACHABLE }, pause = {})
            }
        }
    }
    val actions = remember(starts, live, identity, scope) {
        MacStartActions(route, starts) { id ->
            scope.launch {
                starts.start(id, send = {
                    if (demo) {
                        delay(4_000)
                        starts.listed(emptyList())
                        connected()
                        null
                    } else {
                        val current = live.macs.value.singleOrNull { it.id == id && it.teamId == team }
                        if (team != live.teamId.value || current == null || current.online || !current.standby) {
                            MacWakeFailure.UNAVAILABLE
                        } else identity.wakeWorkspaceMac(id, team)
                    }
                })
            }
        }
    }
    CompositionLocalProvider(LocalMacStart provides actions, content = content)
}

/** A step change on the same Mac must not restart the quiet interval. */
@Composable
internal fun workspaceMacStarting(macs: List<WsMac>, selectedMac: WsMac?): String? {
    val scene = LocalMacStart.current?.scene
    val phases by LocalLive.current.starting.collectAsState()
    val preview = when (scene) {
        "workspaces-starting" -> "starting"
        "workspaces-restoring" -> "restoring"
        else -> null
    }
    val candidate = (selectedMac?.let { listOf(it) } ?: macs).firstOrNull {
        preview != null || phases.containsKey(it.id)
    }
    var shown by remember(candidate?.id, preview) { mutableStateOf(preview != null) }
    LaunchedEffect(candidate?.id, preview) {
        if (candidate != null && preview == null) {
            delay(WORKSPACE_UPDATE_DELAY)
            shown = true
        }
    }
    return candidate?.let {
        workspaceStartingCaption(it.name, preview ?: phases[it.id], if (shown) WORKSPACE_UPDATE_DELAY else 0L)
    }
}

@Composable
internal fun WorkspaceMacOffline(macs: List<WsMac>, keptRows: Boolean) {
    val actions = LocalMacStart.current
    val note = workspaceOfflineNote(macs, keptRows, workspaceSource().preferredMac) { actions?.starts?.phase(it) }
        ?: return
    MacStartCard(note, compact = keptRows)
}

@Composable
internal fun WorkspaceMacStartNotice(mac: WsMac, compact: Boolean = false) {
    val phase = LocalMacStart.current?.starts?.phase(mac.id)
    val message = phase?.message(mac.name) ?: workspaceMacReason(mac.name, mac.offlineReason)
    MacStartCard(MacOfflineNote(message, false, mac, phase), compact)
}

@Composable
private fun MacStartCard(note: MacOfflineNote, compact: Boolean) {
    val actions = LocalMacStart.current
    val palette = MaterialTheme.colorScheme
    val message = note.message
    val starting = note.phase == MacWakePhase.Starting
    val target = note.target
    Column(
        Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = if (compact) 20.dp else 48.dp)
            .testTag(if (note.aboveRows) "workspaces.asleep.note" else "workspaces.empty.offline")
            .semantics { liveRegion = LiveRegionMode.Polite },
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        if (starting) CircularProgressIndicator(Modifier.size(24.dp), strokeWidth = 2.dp)
        else Icon(message.icon, null, Modifier.size(if (compact) 28.dp else 40.dp), tint = palette.onBackground)
        Text(
            message.title, textAlign = TextAlign.Center,
            color = if (starting) palette.onSurfaceVariant else palette.onBackground,
            fontSize = if (starting || compact) 16.sp else 20.sp,
            fontWeight = if (starting) FontWeight.Normal else FontWeight.SemiBold,
        )
        Text(message.text, color = palette.onSurfaceVariant, textAlign = TextAlign.Center, fontSize = 15.sp)
        if (note.phase?.canStart == true && target != null && actions != null) {
            Button(onClick = { actions.start(target.id) }, modifier = Modifier.testTag("workspaces.start")) {
                Text(if (note.aboveRows && note.phase == MacWakePhase.Available) "Start cmux on ${target.name}" else "Start cmux")
            }
        }
    }
}
