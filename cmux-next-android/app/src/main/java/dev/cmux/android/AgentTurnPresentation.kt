package dev.cmux.android

/** One visible list for the reversed chat, Find, the scrubber and Jump to Turn.
 * The original rows stay intact for replay, streaming, cache identity and history paging. */
internal class AgentTurnPresentation(
    val rows: List<AgentRow>,
    val files: Map<String, List<AgentRow>>,
    val answers: Map<String, AgentRow>,
    val retryFooter: String?,
    val retryPrompt: AgentRow?,
)

/** ACP emits one patch per tool and path. Show one entry per path in first-edit order,
 * keeping the separate snippets instead of diffing unrelated sections of the file. */
internal fun agentEditedFile(snippets: List<AgentRow>): AgentRow {
    val first = snippets.first()
    return if (snippets.size == 1) first else first.copy(
        detail = snippets.joinToString("\n \n") { it.detail },
        inserted = snippets.sumOf { it.inserted },
        removed = snippets.sumOf { it.removed },
    )
}

internal fun agentTurnPresentation(source: List<AgentRow>): AgentTurnPresentation {
    val visible = ArrayList<AgentRow>(source.size)
    val files = mutableMapOf<String, List<AgentRow>>()
    val answers = mutableMapOf<String, AgentRow>()
    var retryFooter: String? = null
    var retryPrompt: AgentRow? = null

    var start = 0
    while (start < source.size) {
        val first = source[start]
        var end = start + 1
        while (end < source.size) {
            val next = source[end]
            // Demo and kept rows can lack turn IDs. Never leak changes across their prompts.
            if (next.turnId != null && first.turnId != next.turnId) break
            if (next.kind == AgentRowKind.PROMPT && next.turnId == null) break
            end++
        }
        val turn = source.subList(start, end)
        val edits = turn.filter { it.kind == AgentRowKind.EDIT }
        val answer = turn.lastOrNull { it.kind == AgentRowKind.RESPONSE }
        val completed = turn.lastOrNull { it.turnCompleted || it.duration != null }
        val card = edits.lastOrNull()
        val cardAfter = turn.indexOfLast { it.kind in cardPredecessors }
        turn.forEachIndexed { index, row ->
            if (row.kind != AgentRowKind.EDIT) {
                visible += if (card != null && row === completed) row.copy(duration = null, turnCompleted = false) else row
            }
            if (card != null && index == cardAfter) {
                files[card.id] = if (edits.size == 1) edits else edits.groupBy { it.text }.values.map(::agentEditedFile)
                visible += card.copy(duration = completed?.duration, turnCompleted = completed?.turnCompleted == true)
            }
        }
        if (completed != null) {
            // Copy, Share and More below a changes card belong to the reply, not a path.
            if (card != null) answers[card.id] = answer ?: completed
            if (end == source.size && first.kind == AgentRowKind.PROMPT &&
                first.sender == null && !first.chief && first.incomingParts.isEmpty() &&
                turn.none { it.kind == AgentRowKind.FAILED || it.kind == AgentRowKind.NOTICE && it.text == "Stopped" } &&
                turn.none { it.resolved == null && (it.kind == AgentRowKind.QUESTION || it.kind == AgentRowKind.PERMISSION) }
            ) {
                retryFooter = (card ?: completed).id
                retryPrompt = first
            }
        }
        start = end
    }
    return AgentTurnPresentation(visible, files, answers, retryFooter, retryPrompt)
}

private val cardPredecessors = setOf(
    AgentRowKind.EDIT, AgentRowKind.RESPONSE, AgentRowKind.TOOL, AgentRowKind.SUBAGENT,
)

/** Never turn an incoming message into the person's own prompt or send a partial retry. */
internal fun canReplayAgentPrompt(prompt: AgentRow, demoFiles: Int? = null): Boolean {
    if (prompt.kind != AgentRowKind.PROMPT || prompt.sender != null || prompt.chief ||
        prompt.incomingParts.isNotEmpty() || prompt.recordedImages.isNotEmpty() || prompt.promptImage != null
    ) return false
    if (prompt.text.isBlank() && prompt.attachments.isEmpty()) return false
    if (demoFiles != null) return demoFiles == prompt.attachments.size
    return prompt.attachmentPaths.size == prompt.attachments.size &&
        prompt.attachmentPaths.all { it.startsWith("/") && '\u0000' !in it }
}
