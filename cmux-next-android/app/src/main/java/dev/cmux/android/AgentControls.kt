package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject

internal data class AgentQueuedPrompt(val id: String, val text: String)

private fun JSONArray?.ids(): List<String> =
    if (this == null) emptyList() else (0 until length()).mapNotNull { opt(it) as? String }

private fun JSONObject.marks(): Set<Long>? = optJSONArray("bookmarks")?.let { values ->
    (0 until values.length()).mapNotNull { (values.opt(it) as? Number)?.toLong() }.filter { it >= 0 }.toSet()
}

/** Display state for the current attach. A mark is a record sequence on the Mac, never a UI row index. */
internal data class AgentControlState(
    val queue: List<AgentQueuedPrompt> = emptyList(),
    val paused: Boolean = false,
    val pauseNote: String? = null,
    val promptSeqs: Map<String, Long> = emptyMap(),
    val replySeqs: Map<String, Long> = emptyMap(),
    val marks: Set<Long> = emptySet(),
) {
    fun accept(record: JSONObject): AgentControlState {
        if (record.opt("dir") != "mux") return this
        val message = record.optJSONObject("msg") ?: return this
        val prompt = message.opt("promptId") as? String
        val turn = message.opt("turnId") as? String
        val seq = (record.opt("seq") as? Number)?.toLong()?.takeIf { it >= 0 }
        return when (record.optString("kind")) {
            "queued" -> {
                val source = message.optJSONObject("_meta")?.optJSONObject("provenance")?.optString("kind")
                if (prompt.isNullOrBlank() || prompt.startsWith("bg-done-") || source == "inbox_notice" ||
                    source == "auto_resume" || queue.any { it.id == prompt }) return this
                copy(queue = queue + AgentQueuedPrompt(prompt, message.optString("text", "")))
            }
            "dequeued", "queue_removed", "queue_declined" -> copy(queue = queue.filterNot { it.id == prompt })
            "queue_updated" -> copy(queue = queue.map {
                if (it.id == prompt) it.copy(text = message.optString("text", "")) else it
            })
            "queue_order" -> {
                val order = message.optJSONArray("order").ids().distinct().withIndex().associate { it.value to it.index }
                copy(queue = queue.sortedBy { order[it.id] ?: Int.MAX_VALUE })
            }
            "queue_paused" -> {
                val held = message.optJSONArray("held").ids()
                val retrying = message.optJSONArray("retrying").ids().toSet()
                if (message.isNull("reason") && held.isNotEmpty() && retrying.containsAll(held)) this
                else copy(paused = true, pauseNote = when (message.text("reason")) {
                    null, "stop", "cancelled" -> "Queue paused."
                    else -> "Queue paused. " + agentFailureCopy(message.text("reason"))
                })
            }
            "queue_resumed" -> copy(paused = false, pauseNote = null)
            "bookmarks" -> copy(marks = message.marks() ?: return this)
            "user_message" -> {
                if (turn.isNullOrBlank() || seq == null || message.optBoolean("steer")) return this
                val id = prompt?.takeIf { it.isNotEmpty() } ?: turn
                copy(queue = queue.filterNot { it.id == id }, promptSeqs = promptSeqs + (id to seq))
            }
            "turn_result" -> {
                if (turn.isNullOrBlank() || seq == null) return this
                copy(replySeqs = replySeqs + (turn to seq))
            }
            else -> this
        }
    }
}

/**
 * Receives records from the transcript's own stream. Queue edits go to the pinned Mac and
 * are reflected by its events, so refusal and lost replies never manufacture a completed edit.
 */
internal class AgentControls(
    private val live: LiveSession,
    private val mac: String,
    private val scope: CoroutineScope,
) {
    private var session: String? = null
    private var generation = 0
    private var marksRevision = 0
    var state by mutableStateOf(AgentControlState())
        private set
    var busy by mutableStateOf(false)
        private set
    var error by mutableStateOf<String?>(null)
        private set

    val pendingIds: Set<String> get() = state.queue.mapTo(mutableSetOf()) { it.id }
    val bookmarkCount: Int get() = state.marks.size
    fun canBookmark(promptId: String?) = promptId != null && promptId in state.promptSeqs
    fun canPin(turnId: String?) = turnId != null && turnId in state.replySeqs
    fun bookmarked(promptId: String?) = promptId?.let { state.promptSeqs[it] }?.let { it in state.marks } == true
    fun pinned(turnId: String?) = turnId?.let { state.replySeqs[it] }?.let { it in state.marks } == true

    @Synchronized
    fun start(sessionId: String) {
        session = sessionId
        val token = ++generation
        val revision = ++marksRevision
        state = AgentControlState()
        error = null
        busy = false
        scope.launch {
            try {
                val marks = live.agentRequest("_acpmux/bookmark_get", JSONObject().put("sessionId", sessionId), mac)
                applyMarks(token, revision, marks)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // The stream can still provide the marks. A reconnect reads them again.
            }
        }
    }

    @Synchronized
    fun accept(record: JSONObject) {
        if (session == null || (record.has("sessionId") && record.optString("sessionId") != session)) return
        val next = state.accept(record)
        if (record.optString("kind") == "bookmarks" && next !== state) marksRevision++
        state = next
    }

    @Synchronized
    fun attached(result: JSONObject) {
        val detail = result.optJSONObject("session") ?: return
        if (detail.has("sessionId") && detail.optString("sessionId") != session) return
        val paused = detail.opt("queuePaused") as? Boolean ?: return
        state = state.copy(paused = paused)
    }

    @Synchronized
    private fun applyMarks(token: Int, revision: Int, reply: JSONObject) {
        if (generation != token || marksRevision != revision) return
        val confirmed = reply.marks() ?: return
        state = state.copy(marks = confirmed)
        marksRevision++
    }

    fun mark(promptId: String?, enabled: Boolean) {
        promptId?.let { state.promptSeqs[it] }?.let { setMark(it, enabled) }
    }

    fun pin(turnId: String?, enabled: Boolean) {
        turnId?.let { state.replySeqs[it] }?.let { setMark(it, enabled) }
    }

    @Synchronized
    private fun setMark(seq: Long, enabled: Boolean) {
        if (busy) return
        val token = generation
        val revision = ++marksRevision
        request("_acpmux/bookmark_set", JSONObject().put("seq", seq).put("bookmarked", enabled)) { result ->
            applyMarks(token, revision, result)
        }
    }

    fun edit(item: AgentQueuedPrompt, text: String) {
        if (text.isBlank() || item !in state.queue) return
        request("_acpmux/queue_edit", JSONObject().put("op", "update").put("promptId", item.id).put("text", text))
    }

    fun sendNow(item: AgentQueuedPrompt) {
        if (item !in state.queue) return
        request("_acpmux/queue_edit", JSONObject().put("op", "send_now").put("promptId", item.id))
    }

    fun move(item: AgentQueuedPrompt, delta: Int) {
        val rows = state.queue
        val index = rows.indexOf(item)
        if (index < 0 || index + delta !in rows.indices) return
        request("_acpmux/queue_edit", JSONObject().put("op", "move").put("promptId", item.id).put("index", index + delta))
    }

    fun remove(item: AgentQueuedPrompt) {
        if (item in state.queue) request("_acpmux/queue_remove", JSONObject().put("promptId", item.id))
    }

    fun resume() {
        if (state.paused) request("_acpmux/queue_edit", JSONObject().put("op", "resume"))
    }

    fun clearError() { error = null }

    private fun request(method: String, params: JSONObject, done: (JSONObject) -> Unit = {}) {
        val target = session ?: return
        val token = generation
        if (busy) return
        if (mac != live.macId.value) {
            error = "Reconnect to your Mac to make this change."
            return
        }
        busy = true
        error = null
        scope.launch {
            try {
                val reply = live.agentRequest(method, params.put("sessionId", target), mac)
                if (generation == token) done(reply)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                if (generation == token) error = "Your Mac couldn’t confirm this change."
            } finally {
                if (generation == token) busy = false
            }
        }
    }
}

@Composable
internal fun AgentLiveQueue(controls: AgentControls) {
    val queued = controls.state.queue
    var editing by remember(controls) { mutableStateOf<AgentQueuedPrompt?>(null) }
    var draft by remember(controls) { mutableStateOf("") }
    val palette = MaterialTheme.colorScheme
    controls.error?.let { message ->
        Row(Modifier.fillMaxWidth().padding(start = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(message, Modifier.weight(1f), color = palette.error)
            IconButton(controls::clearError) { Icon(Icons.Outlined.Close, "Dismiss") }
        }
    }
    if (queued.isEmpty()) return
    val enabled = !controls.busy
    editing?.let { item ->
        val changed = item !in queued
        AlertDialog(
            onDismissRequest = { editing = null },
            title = { Text("Edit queued message") },
            text = {
                Column {
                    OutlinedTextField(draft, { draft = it }, maxLines = 6, label = { Text("Message") })
                    if (changed) Text("The queue changed. Reopen this message to edit it.", color = palette.error)
                }
            },
            confirmButton = {
                TextButton({ controls.edit(item, draft); editing = null },
                    enabled = enabled && draft.isNotBlank() && !changed) { Text("Save") }
            },
            dismissButton = { TextButton({ editing = null }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }
    LazyColumn(Modifier.fillMaxWidth().heightIn(max = 165.dp).padding(horizontal = 14.dp)) {
        if (controls.state.paused) item {
            Text(controls.state.pauseNote ?: "Queue paused.", style = MaterialTheme.typography.bodySmall)
            TextButton(controls::resume, enabled = enabled) { Text("Resume queue") }
        }
        itemsIndexed(queued, key = { _, item -> item.id }) { index, item ->
            var actions by remember { mutableStateOf(false) }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Outlined.Schedule, "Queued", Modifier.size(18.dp), tint = palette.onSurfaceVariant)
                Text(item.text.ifBlank { "Attachment" }, Modifier.weight(1f).padding(horizontal = 10.dp),
                    maxLines = if (androidx.compose.ui.platform.LocalDensity.current.fontScale >= 1.5f) Int.MAX_VALUE else 2,
                    overflow = TextOverflow.Ellipsis)
                Box {
                    IconButton({ actions = true }, enabled = enabled) { Icon(Icons.Outlined.MoreHoriz, "Queue actions") }
                    DropdownMenu(actions, { actions = false }) {
                        DropdownMenuItem(text = { Text("Edit") }, onClick = {
                            actions = false
                            editing = item
                            draft = item.text
                        })
                        DropdownMenuItem(text = { Text("Send now") }, onClick = { actions = false; controls.sendNow(item) })
                        DropdownMenuItem(text = { Text("Move up") }, enabled = index > 0,
                            onClick = { actions = false; controls.move(item, -1) })
                        DropdownMenuItem(text = { Text("Move down") }, enabled = index < queued.lastIndex,
                            onClick = { actions = false; controls.move(item, 1) })
                    }
                }
                IconButton({ controls.remove(item) }, enabled = enabled) { Icon(Icons.Outlined.Close, "Remove queued message") }
            }
        }
    }
}
