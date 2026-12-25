package dev.cmux.android

import org.json.JSONObject
import java.io.IOException

internal class AgentFeatureUnavailable(message: String) : IOException(message)

/** Live and offline-demo implementations behind the same Permissions/Handoff sheets. */
internal interface AgentParityController {
    suspend fun chatPermissions(): AgentChatPermissions
    suspend fun revokeChatPermission()
    suspend fun handoffTargets(): List<AgentHandoffTarget>
    suspend fun prepareHandoff(target: AgentHandoffTarget): AgentHandoffDraft
    suspend fun startHandoff(draft: AgentHandoffDraft): AgentHandoffReceipt
    suspend fun discardHandoff(draft: AgentHandoffDraft)
}

/** A chat's lasting permission grant and currently open permission groups. */
internal data class AgentChatPermissions(
    val allowedForChat: Boolean,
    val openGroups: Int,
)

/** A harness that can receive a continuation of an existing chat. */
internal data class AgentHandoffTarget(
    val id: String,
    val name: String,
    val family: String?,
    val unavailableReason: String?,
)

internal data class AgentHandoffCoverage(
    val item: String,
    val status: Status,
    val detail: String?,
) {
    enum class Status { INCLUDED, SUMMARIZED, OMITTED, UNAVAILABLE }
}

/** A reviewed continuation capsule returned by `_acpmux/handoff_prepare`. */
internal data class AgentHandoffDraft(
    val id: String,
    val revision: Int,
    val target: AgentHandoffTarget,
    val capsule: String,
    val maxBytes: Int,
    val coverage: List<AgentHandoffCoverage>,
    val checkpointReference: String?,
    val promptId: String?,
)

internal data class AgentHandoffReceipt(
    val targetSessionId: String,
    val targetName: String,
)

internal fun agentChatPermissions(reply: JSONObject): AgentChatPermissions {
    val groups = reply.optJSONArray("groups")
    var open = 0
    if (groups != null) for (index in 0 until groups.length()) {
        val state = groups.optJSONObject(index)?.text("state")
        if (state !in setOf("resolved", "cancelled")) open++
    }
    return AgentChatPermissions(reply.optJSONObject("chatAllowance")?.opt("active") == true, open)
}

internal fun agentHandoffTargets(reply: JSONObject, excluding: String): List<AgentHandoffTarget> {
    val harnesses = reply.optJSONObject("harnesses") ?: return emptyList()
    return harnesses.keys().asSequence().toList().sorted().mapNotNull { id ->
        if (id == excluding) return@mapNotNull null
        val entry = harnesses.optJSONObject(id) ?: return@mapNotNull null
        val name = entry.text("displayName") ?: entry.text("title") ?: entry.text("name") ?: id
        val unavailable = entry.opt("unavailable")
        val reason = (unavailable as? String)
            ?: (unavailable as? JSONObject)?.text("reason")
            ?: entry.text("probeError")
        AgentHandoffTarget(id, name, entry.text("family"), reason)
    }
}

private val handoffStatuses = mapOf(
    "included" to AgentHandoffCoverage.Status.INCLUDED,
    "summarized" to AgentHandoffCoverage.Status.SUMMARIZED,
    "omitted" to AgentHandoffCoverage.Status.OMITTED,
    "unavailable" to AgentHandoffCoverage.Status.UNAVAILABLE,
)

internal fun agentHandoffDraft(reply: JSONObject, target: AgentHandoffTarget): AgentHandoffDraft? {
    val id = reply.text("handoffId") ?: return null
    val capsule = reply.optJSONObject("capsule") ?: return null
    val coverage = (reply.optJSONObject("target")?.optJSONArray("coverage")
        ?: reply.optJSONObject("source")?.optJSONArray("coverage"))?.let { values ->
        buildList {
            for (index in 0 until values.length()) {
                val item = values.optJSONObject(index) ?: continue
                val name = item.text("item") ?: continue
                val status = handoffStatuses[item.text("status")] ?: continue
                add(AgentHandoffCoverage(name, status, item.text("detail")))
            }
        }
    }.orEmpty()
    return AgentHandoffDraft(
        id = id,
        revision = (reply.opt("revision") as? Number)?.toInt() ?: 0,
        target = target,
        capsule = capsule.text("text").orEmpty(),
        maxBytes = (capsule.opt("maxBytes") as? Number)?.toInt()?.coerceAtLeast(0) ?: 65_536,
        coverage = coverage,
        checkpointReference = capsule.optJSONObject("checkpoint")?.text("ref"),
        promptId = reply.text("promptId"),
    )
}

internal fun agentHandoffByteCount(capsule: String): Int = capsule.toByteArray(Charsets.UTF_8).size

internal fun agentHandoffCanStart(
    draft: AgentHandoffDraft?, capsule: String, checkpoint: String, attested: Boolean, starting: Boolean,
): Boolean {
    if (draft == null || starting || !attested || capsule.isEmpty() || checkpoint.trim().isEmpty()) return false
    val bytes = agentHandoffByteCount(capsule)
    return bytes <= draft.maxBytes
}
