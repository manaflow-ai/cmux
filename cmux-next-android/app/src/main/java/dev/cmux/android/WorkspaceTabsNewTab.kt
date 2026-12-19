package dev.cmux.android
import androidx.compose.ui.res.stringResource

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

/** Why the New Tab action cannot proceed immediately. A null result means the
 * action can be presented and handed to the daemon. The phone still keeps the
 * plus affordance visible, so callers can surface this sentence without
 * manufacturing a tab or waiting on a request that cannot succeed. */
internal fun workspaceNewTabBlockReason(
    workspace: WsItem, kind: String = "", demo: Boolean = false, status: LiveStatus? = null,
): String? {
    if (workspace.offline || status == LiveStatus.OFFLINE) {
        val mac = workspace.mac.ifBlank { "the Mac" }
        return "Reconnect to $mac to open a new tab."
    }
    if (!demo && status == LiveStatus.CONNECTING) return "Reconnecting to ${workspace.mac.ifBlank { "the Mac" }}…"
    if (!demo && status == LiveStatus.FAILED) return "Couldn't connect to ${workspace.mac.ifBlank { "the Mac" }}. Try again."
    if (!demo && kind in setOf("simulator", "terminal-chat") &&
        workspace.tabs.none { it.kind == kind }) {
        val label = if (kind == "simulator") "simulator" else "terminal chat"
        val mac = workspace.mac.ifBlank { "the Mac" }
        return "Open $label on $mac first."
    }
    return null
}

@Composable
internal fun WorkspaceNewTab(
    workspace: WsItem,
    onBack: () -> Unit,
    open: (kind: String, title: String, url: String?, config: AgentConfig?) -> Unit,
) {
    val prefs = LocalPrefs.current
    val demo = LocalDemo.current
    val live = LocalLive.current
    val statuses by live.status.collectAsState()
    val connection = statuses[workspace.macId]
    val ink = MaterialTheme.colorScheme
    var address by remember { mutableStateOf("") }
    var chooseAgent by rememberSaveable { mutableStateOf(false) }
    val newChatLabel = stringResource(R.string.ios_workspaces_mobile_folders_newagentchat)
    if (chooseAgent) AgentPicker(AgentConfig(), commit = { choice ->
        chooseAgent = false
        open("agent", newChatLabel, null, choice)
    }, dismiss = { chooseAgent = false })
    var problem by rememberSaveable { mutableStateOf<String?>(null) }
    fun submitAddress() {
        val url = BrowserUrlPolicy.addressOrSearch(address, prefs.getString("browserSearchEngine", "Google"))
        if (url == null) {
            problem = "Enter a valid web address or search."
            return
        }
        val mirror = BrowserUrlPolicy.mirror(url, prefs.getString("browserOpenDefault", DEFAULT_BROWSER_OPEN_PLACEMENT))
        open(if (mirror) "stream-browser" else "browser", "New Tab", url, null)
    }
    val blocked = workspaceNewTabBlockReason(workspace, demo = demo, status = connection)
    val allowed = blocked == null
    Column(Modifier.fillMaxSize().padding(horizontal = 16.dp)) {
        Row(Modifier.fillMaxWidth().padding(vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = onBack) { Icon(Icons.Default.ChevronLeft, "Back", tint = ink.onBackground) }
            Text("New Tab", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold,
                color = ink.onBackground, modifier = Modifier.weight(1f))
            Text(workspace.name, maxLines = 1, overflow = TextOverflow.Ellipsis, color = ink.onSurfaceVariant,
                modifier = Modifier.widthIn(max = 144.dp))
        }
        LazyColumn(verticalArrangement = Arrangement.spacedBy(14.dp)) {
            item {
                OutlinedTextField(
                    address, { address = it; problem = null }, Modifier.fillMaxWidth(),
                    singleLine = true, shape = RoundedCornerShape(28.dp),
                    placeholder = { Text("Search or enter address") },
                    leadingIcon = { Icon(Icons.Default.Search, null) },
                    trailingIcon = {
                        IconButton(onClick = ::submitAddress, enabled = allowed && address.isNotBlank()) {
                            Icon(Icons.Default.ArrowForward, "Open address")
                        }
                    },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go),
                    keyboardActions = KeyboardActions(onGo = { submitAddress() }),
                    isError = problem != null, enabled = allowed,
                )
                problem?.let { Text(it, color = ink.error, modifier = Modifier.padding(10.dp)) }
            }
            item {
                if (!allowed) {
                    Text(blocked ?: "Reconnect to ${workspace.mac} to open a new tab.", color = ink.onSurfaceVariant)
                }
                Surface(shape = RoundedCornerShape(18.dp), color = ink.surface) {
                    Column {
                        val choices = listOf(
                            "agent" to stringResource(R.string.ios_workspaces_mobile_folders_newagentchat),
                            "agent-choice" to "New Agent Chat With…",
                            "terminal" to stringResource(R.string.ios_workspaces_mobile_folders_newterminal),
                            "browser" to "New Browser Tab",
                            "stream-browser" to "Browser on Mac",
                            "terminal-chat" to "Terminal Chat",
                            "simulator" to "Simulator",
                            "screen-sharing" to "Screen Sharing",
                        )
                        choices.forEach { (kind, label) ->
                            TabOption(label, workspaceTabIcon(kind), enabled = allowed) {
                                if (kind == "agent-choice") {
                                    chooseAgent = true
                                } else if (workspaceNewTabBlockReason(workspace, kind, demo, connection) != null) {
                                    problem = requireNotNull(workspaceNewTabBlockReason(workspace, kind, demo, connection))
                                } else {
                                    val target = if (kind == "browser" &&
                                        prefs.getString("browserOpenDefault", DEFAULT_BROWSER_OPEN_PLACEMENT) == "stream") "stream-browser" else kind
                                    open(target, label, null, null)
                                }
                            }
                        }
                    }
                }
            }
            item { Spacer(Modifier.height(24.dp)) }
        }
    }
}
