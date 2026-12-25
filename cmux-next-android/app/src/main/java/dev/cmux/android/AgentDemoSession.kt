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
) : AgentParityController {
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
    private var chatPermission = true
    private var preparedHandoff: String? = null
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

    // These are deliberately scoped to the offline demo. They exercise the same sheets and
    // validation as a live Mac without claiming that a continuation or permission changed on a
    // real workspace.
    override suspend fun chatPermissions(): AgentChatPermissions = AgentChatPermissions(
        allowedForChat = chatPermission,
        openGroups = if (pending != null) 1 else 0,
    )

    override suspend fun revokeChatPermission() {
        chatPermission = false
    }

    override suspend fun handoffTargets(): List<AgentHandoffTarget> = listOf(
        AgentHandoffTarget("codex", "Codex", "openai", null),
        AgentHandoffTarget("gemini", "Gemini", "google", "Not installed in the demo"),
    )

    override suspend fun prepareHandoff(target: AgentHandoffTarget): AgentHandoffDraft {
        if (target.unavailableReason != null) throw AgentFeatureUnavailable(target.unavailableReason)
        if (target.id != "codex") throw AgentFeatureUnavailable("This demo has no continuation target.")
        val capsule = rows.filter { it.kind == AgentRowKind.PROMPT || it.kind == AgentRowKind.RESPONSE }
            .takeLast(4).joinToString("\n\n") { it.text }
            .ifBlank { "Continue this demo conversation." }
        return AgentHandoffDraft(
            id = "demo-handoff-${java.util.UUID.randomUUID()}",
            revision = 1,
            target = target,
            capsule = capsule,
            maxBytes = 65_536,
            coverage = listOf(
                AgentHandoffCoverage("transcript", AgentHandoffCoverage.Status.SUMMARIZED, "Recent demo turns"),
                AgentHandoffCoverage("tool_output", AgentHandoffCoverage.Status.OMITTED, "Demo output is not transferred"),
                AgentHandoffCoverage("checkpoint", AgentHandoffCoverage.Status.UNAVAILABLE, "Demo workspace has no repository"),
            ),
            checkpointReference = null,
            promptId = null,
        ).also { preparedHandoff = it.id }
    }

    override suspend fun startHandoff(draft: AgentHandoffDraft): AgentHandoffReceipt {
        if (draft.id != preparedHandoff || draft.target.id != "codex" ||
            draft.checkpointReference.isNullOrBlank() || draft.capsule.isEmpty() ||
            agentHandoffByteCount(draft.capsule) > draft.maxBytes
        ) {
            throw AgentFeatureUnavailable("This demo continuation is no longer available.")
        }
        preparedHandoff = null
        return AgentHandoffReceipt("demo-session-${draft.id.removePrefix("demo-handoff-")}", draft.target.name)
    }

    override suspend fun discardHandoff(draft: AgentHandoffDraft) {
        if (draft.id == preparedHandoff) preparedHandoff = null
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
