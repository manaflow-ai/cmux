package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

// The conversation title can fall back to the last prompt. Only the server's name
// field is an agent name, and a peer can be different from the connected Mac.
internal class AgentCopyInfo(detail: JSONObject, session: String) {
    val name = detail.text("name")?.trim()
    val sessionId = detail.text("sessionId")?.trim() ?: session
    val harnessId = (detail.text("agentSessionId") ?: detail.text("agent_session_id"))?.trim()
    val host = (detail.text("peer") ?: detail.text("machine") ?: detail.text("host"))?.trim()
}

/** The values exposed by iOS ChatPolishActions' Copy sheet.
 *
 * This layer deliberately reads only facts already present on the selected session. It does not
 * derive paths, IDs, account names, or Mac addresses from a route or a demo fixture.
 */
internal enum class AgentCopyChoice(val title: String) {
    AGENT_NAME("Copy Agent Name"),
    SESSION_ID("Copy Session ID"),
    HARNESS_SESSION_ID("Copy Harness Session ID"),
    CONVERSATION("Copy Conversation as Markdown"),
    DETAILS("Copy Session Details"),
    WORKING_DIRECTORY("Copy Working Directory"),
    HOST("Copy Chat Host"),
}

/** The Mac's chat copy format, retaining only prompts, answers, and short tool titles. */
internal fun agentConversationMarkdown(rows: List<AgentRow>): String {
    val blocks = mutableListOf<String>()
    for (row in rows) {
        when (row.kind) {
            AgentRowKind.PROMPT -> {
                val prompt = row.text.trim()
                val attached = row.attachments.isNotEmpty() || row.recordedImages.isNotEmpty() || row.promptImage != null
                val value = if (prompt.isEmpty() && attached) "(attachment)" else prompt
                if (value.isNotEmpty()) blocks += "**User:**\n$value"
            }
            AgentRowKind.RESPONSE -> {
                val answer = row.text.trim()
                if (answer.isNotEmpty()) blocks += "**Assistant:**\n$answer"
            }
            AgentRowKind.TOOL -> {
                val title = row.text.trim().split(Regex("\\s+")).joinToString(" ")
                if (title.isNotEmpty()) {
                    val short = if (title.codePointCount(0, title.length) > 160) {
                        title.substring(0, title.offsetByCodePoints(0, 157)) + "…"
                    } else title
                    blocks += "- Tool: $short"
                }
            }
            else -> Unit
        }
    }
    return blocks.joinToString("\n\n")
}

/** A stable detail string built only from fields supplied by the live session.
 * Blank fields are omitted so a new/unbound chat never copies invented placeholders.
 */
internal fun agentSessionDetails(
    sessionId: String?, harnessSessionId: String?, workingDirectory: String?, host: String?, name: String? = null,
): String = buildList {
    if (sessionId.isNullOrBlank()) return@buildList
    name?.trim()?.takeIf { it.isNotEmpty() }?.let { add("Agent name: $it") }
    add("Agent identifier: ${sessionId.trim()}")
    harnessSessionId?.trim()?.takeIf { it.isNotEmpty() }?.let { add("Harness session ID: $it") }
    workingDirectory?.trim()?.takeIf { it.isNotEmpty() }?.let { add("CWD: $it") }
    host?.trim()?.takeIf { it.isNotEmpty() }?.let { add("Host: $it") }
}.joinToString("\n")

internal fun AgentCopyChoice.value(rows: List<AgentRow>, session: AgentSession?, host: String?): String? {
    val info = session?.copyInfo
    val sessionId = info?.sessionId ?: session?.sessionId
    val machine = info?.host ?: host
    val value = when (this) {
        AgentCopyChoice.AGENT_NAME -> info?.name
        AgentCopyChoice.SESSION_ID -> sessionId
        AgentCopyChoice.HARNESS_SESSION_ID -> session?.harnessSession
        AgentCopyChoice.CONVERSATION -> agentConversationMarkdown(rows)
        AgentCopyChoice.DETAILS -> agentSessionDetails(sessionId, session?.harnessSession, session?.cwd, machine, info?.name)
        AgentCopyChoice.WORKING_DIRECTORY -> session?.cwd
        AgentCopyChoice.HOST -> machine
    }
    return value?.trim()?.takeIf { it.isNotEmpty() }
}

private val AgentCopyChoice.missing get() = when (this) {
    AgentCopyChoice.AGENT_NAME -> "This chat has no agent name yet."
    AgentCopyChoice.HARNESS_SESSION_ID -> "This chat has no harness session ID yet."
    AgentCopyChoice.WORKING_DIRECTORY -> "This chat has no working directory yet."
    AgentCopyChoice.HOST -> "This chat has no host name yet."
    AgentCopyChoice.CONVERSATION -> "This chat has no conversation to copy yet."
    else -> "This chat has no session details to copy yet."
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AgentCopyChoices(
    rows: List<AgentRow>,
    session: AgentSession?,
    host: String?,
    dismiss: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboardManager.current
    var copying by remember { mutableStateOf<AgentCopyChoice?>(null) }
    var copied by remember { mutableStateOf<AgentCopyChoice?>(null) }
    var failure by remember { mutableStateOf<String?>(null) }
    fun copy(choice: AgentCopyChoice) {
        if (copying != null) return
        copying = choice
        failure = null
        scope.launch {
            try {
                val value = if (choice == AgentCopyChoice.CONVERSATION) {
                    withContext(Dispatchers.Default) { choice.value(rows, null, null) }
                } else choice.value(rows, session, host)
                if (value == null) {
                    failure = choice.missing
                } else {
                    try {
                        clipboard.setText(AnnotatedString(value))
                        copied = choice
                    } catch (_: RuntimeException) {
                        failure = "Couldn't copy that. Try again."
                    }
                }
            } finally {
                copying = null
            }
        }
    }
    ModalBottomSheet(onDismissRequest = dismiss) {
        Column(
            Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text("Copy", Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                TextButton(onClick = dismiss) { Text("Done") }
            }
            AgentCopyChoice.entries.forEach { choice ->
                TextButton(onClick = { copy(choice) }, enabled = copying == null,
                    modifier = Modifier.fillMaxWidth().testTag("chat.copy.${choice.name}")) {
                    Text(choice.title, Modifier.weight(1f))
                    when (choice) {
                        copying -> CmuxSpinner(Modifier.size(20.dp), role = "page")
                        copied -> Icon(Icons.Outlined.Check, "Copied")
                        else -> Icon(Icons.Outlined.ContentCopy, null)
                    }
                }
            }
            failure?.let { Text(it, Modifier.padding(4.dp), color = MaterialTheme.colorScheme.error) }
        }
    }
}
