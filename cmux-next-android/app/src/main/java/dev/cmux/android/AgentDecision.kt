package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject

private fun JSONArray?.decisionObjects(): List<JSONObject> =
    if (this == null) emptyList() else (0 until length()).mapNotNull { optJSONObject(it) }

/** Only valid, complete choices are signed. Labels retain the harness's own order. */
internal fun agentDecisionAnswers(
    harness: String,
    questions: List<AgentAsk>,
    answers: Map<String, AgentAnswer>,
): JSONObject {
    require(questions.isNotEmpty() && questions.map { it.id }.toSet() == answers.keys)
    val result = JSONObject()
    for (item in questions) {
        val response = answers.getValue(item.id)
        require(response.other.isBlank() || item.allowsOther)
        require(response.choices.all { choice -> item.choices.any { it.id == choice } })
        val labels = response.labels(item)
        require(labels.isNotEmpty() && (item.multiple || labels.size == 1))
        when (harness) {
            "codex" -> {
                require(!result.has(item.id))
                result.put(item.id, JSONObject().put("answers", JSONArray(labels)))
            }
            "claude", "chief" -> {
                require(!result.has(item.prompt))
                result.put(item.prompt, labels.joinToString(", "))
            }
            else -> error("Unsupported question type.")
        }
    }
    return result
}

internal data class AgentDecision(val params: JSONObject, val needsProof: Boolean)

internal fun agentDecision(
    sessionId: String,
    info: JSONObject,
    row: AgentRow,
    allow: Boolean,
    answers: Map<String, AgentAnswer>? = null,
    lasting: Boolean = false,
): AgentDecision {
    require(info.text("sessionId") == sessionId)
    require(!lasting || row.kind == AgentRowKind.PERMISSION && answers == null)
    require(row.resolved == null && row.kind in setOf(AgentRowKind.PERMISSION, AgentRowKind.QUESTION))
    val permission = requireNotNull(row.permissionId)
    val pending = info.optJSONArray("pending").decisionObjects()
        .single { it.text("permissionId") == permission }
    val request = pending.getJSONObject("request")
    require(request.text("sessionId")?.let { it == sessionId } != false)
    val current = agentPermissionRow(permission, request)
    require(current == row && row.permissionFingerprint != null)
    val options = request.optJSONArray("options").decisionObjects()
    val encoded = if (allow && row.kind == AgentRowKind.QUESTION) {
        val harness = requireNotNull(current.questionHarness)
        if (harness == "acp") null else agentDecisionAnswers(harness, row.questions, requireNotNull(answers))
    } else null

    val option = if (allow && row.kind == AgentRowKind.QUESTION && encoded == null) {
        val item = row.questions.single()
        val chosen = requireNotNull(answers).getValue(item.id)
        require(answers.keys == setOf(item.id) && chosen.other.isBlank())
        val choice = chosen.choices.single()
        require(item.choices.any { it.id == choice })
        options.single { it.text("optionId") == choice && it.text("kind") in setOf("allow_once", "reject_once") }
    } else {
        val kind = if (lasting) {
            if (allow) "allow_always" else "reject_always"
        } else if (allow) "allow_once" else "reject_once"
        val id = requireNotNull(when {
            lasting -> current.permissionOptions[kind]
            allow -> current.allowOptionId
            else -> current.rejectOptionId
        })
        options.single { it.text("kind") == kind && it.text("optionId") == id }
    }
    val optionId = requireNotNull(option.text("optionId"))
    require(options.count { it.text("optionId") == optionId } == 1)
    val decision = JSONObject().put("sessionId", sessionId).put("permissionId", permission)
        .put("optionId", optionId)
    if (encoded != null) decision.put("answers", encoded)
    return AgentDecision(decision, option.text("kind") in setOf("allow_once", "allow_always"))
}

/** Re-read on the pinned Mac after the tap. Discard a stale, edited or already answered ask. */
internal suspend fun LiveSession.agentRespond(
    identity: IdentityService,
    sessionId: String,
    macId: String,
    row: AgentRow,
    allow: Boolean,
    answers: Map<String, AgentAnswer>? = null,
    lasting: Boolean = false,
) {
    val owner = draftOwner(macId, sessionId)
    withAgent(macId) { rpc ->
        val info = rpc.request("_acpmux/info", JSONObject().put("sessionId", sessionId))
        val (decision, needsProof) = agentDecision(sessionId, info, row, allow, answers, lasting)
        if (needsProof) {
            val signature = identity.signedMeta(
                macId, info, decision.getString("permissionId"), decision.getString("optionId"),
                decision.optJSONObject("answers"), rpc.personInstance,
            )
            decision.put("_meta", requireNotNull(signature))
        }
        rpc.request("_acpmux/permission_respond", decision)
    }
    discardQuestion(row, owner)
}
