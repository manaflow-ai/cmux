package dev.cmux.android

import android.net.Uri
import androidx.compose.runtime.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

internal data class AgentDraft(
    val text: String,
    val attachments: List<Uri> = emptyList(),
    val reply: String? = null,
)

/**
 * Offline Demo's scripted Mac. Nothing here opens an agent or writes to a real workspace.
 * The UI keeps the same draft while a real send is pending or refused.
 */
internal class AgentDemoSession(
    private val scene: String,
    private val scope: CoroutineScope,
    fork: List<AgentRow>? = null,
) {
    var rows by mutableStateOf(fork ?: AgentExamples.rows(scene))
        private set
    var queue by mutableStateOf<List<AgentDraft>>(emptyList())
        private set
    var loading by mutableStateOf(scene == "agent-loading")
        private set
    var offline by mutableStateOf(scene == "agent-offline")
        private set
    var running by mutableStateOf(false)
        private set
    val localFiles = mutableMapOf<String, List<Uri>>()
    private var current: Job? = null
    private var next = if (fork == null) 0 else (fork.mapNotNull { it.id.removePrefix("demo-").toIntOrNull() }.maxOrNull() ?: 0) + 1

    val busy get() = running || pending != null
    val pending get() = rows.lastOrNull {
        it.resolved == null && (it.kind == AgentRowKind.QUESTION || it.kind == AgentRowKind.PERMISSION)
    }

    private fun id() = "demo-${next++}"

    fun begin() {
        if (scene == "agent-streaming") stream(AgentExamples.history[1].text)
    }

    fun retryConnection() {
        offline = false
        if (loading) {
            rows = AgentExamples.rows("agent")
            loading = false
        }
    }

    fun remove(index: Int) {
        if (index in queue.indices) queue = queue.toMutableList().apply { removeAt(index) }
    }

    fun move(index: Int, delta: Int) {
        if (index !in queue.indices || index + delta !in queue.indices) return
        queue = queue.toMutableList().apply { add(index + delta, removeAt(index)) }
    }

    fun send(draft: AgentDraft, steer: Boolean = false) {
        if (busy && !steer) {
            queue = queue + draft
            return
        }
        val prompt = AgentRow(
            id(), AgentRowKind.PROMPT, draft.text, replyingTo = draft.reply,
            attachments = draft.attachments.map { it.lastPathSegment?.substringAfterLast('/') ?: "Attachment" },
        )
        if (draft.attachments.isNotEmpty()) localFiles[prompt.id] = draft.attachments
        if (busy) {
            // A steered prompt stays in this turn. Preserve its open ask or streaming tail.
            rows = rows.dropLast(1) + prompt + rows.last()
            return
        }
        rows = rows + prompt
        when (draft.text.trim()) {
            "/compact" -> rows = rows + AgentRow(id(), AgentRowKind.NOTICE, "Compacted conversation")
            "/clear" -> rows = emptyList()
            else -> {
                rows = rows + AgentExamples.tools.take(3).map { it.copy(id = id()) }
                rows = rows + AgentExamples.permission.copy(id = id())
            }
        }
    }

    fun resolve(request: AgentRow, summary: String, approved: Boolean = false) {
        if (pending?.id != request.id) return
        rows = rows.map { if (it.id == request.id) it.copy(resolved = summary) else it }
        if (request.kind == AgentRowKind.PERMISSION) {
            val text = if (approved) AgentExamples.rows("agent").first { it.id == "ask-text" }.text
                else "Swift tests pass. I skipped the Rust tests as you asked. Two product decisions before I wire Settings:"
            rows = rows + AgentRow(id(), AgentRowKind.RESPONSE, text) + AgentExamples.question.copy(id = id())
        } else {
            stream("The connection preferences are now based on your selections.\n\n$summary")
        }
    }

    fun stop() {
        current?.cancel()
        current = null
        running = false
        val pendingId = pending?.id
        rows = rows.map {
            if (it.id == pendingId) it.copy(resolved = "Cancelled") else it
        } + AgentRow(id(), AgentRowKind.NOTICE, "Stopped")
    }

    fun resume() {
        if (busy || queue.isEmpty()) return
        val draft = queue.first()
        remove(0)
        send(draft)
    }

    private fun stream(text: String) {
        val response = AgentRow(id(), AgentRowKind.RESPONSE, "")
        rows = rows + response
        running = true
        current = scope.launch {
            // The Demo animates the reply in the same six-character chunks as MockAgentSession.
            for (part in text.chunked(6)) {
                delay(16)
                val tail = rows.lastOrNull()?.takeIf { it.id == response.id } ?: break
                rows = rows.dropLast(1) + tail.copy(text = tail.text + part)
            }
            val last = rows.lastOrNull()
            if (last?.id == response.id) rows = rows.dropLast(1) + last.copy(duration = "Demo")
            current = null
            running = false
            resume()
        }
    }
}
