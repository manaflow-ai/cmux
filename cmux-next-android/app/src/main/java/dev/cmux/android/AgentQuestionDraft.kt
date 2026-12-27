package dev.cmux.android

import android.content.SharedPreferences
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

/** Persist only option positions for a live request. Human-derived option IDs and Other text stay out. */
internal data class AgentQuestionDraftSnapshot(
    val activeItem: Int,
    val answers: Map<String, AgentAnswer>,
)

// JSON arrays delimit arbitrary identifiers without collisions. Only digests
// and numeric positions cross the account preference boundary.
private fun digestDraftKey(vararg fields: String): String =
    MessageDigest.getInstance("SHA-256")
        .digest(JSONArray(fields.toList()).toString().toByteArray(Charsets.UTF_8))
        .joinToString("") { "%02x".format(it) }

internal fun questionOwner(team: String?, mac: String, session: String?): String? {
    if (team.isNullOrBlank() || mac.isBlank() || session.isNullOrBlank()) return null
    return digestDraftKey(team, mac, session)
}

private fun draftShape(row: AgentRow): String? {
    val fingerprint = row.permissionFingerprint?.takeIf(String::isNotBlank) ?: return null
    if (row.questions.isEmpty() || row.questions.map { it.id }.distinct().size != row.questions.size) return null
    val fields = mutableListOf(fingerprint)
    for (item in row.questions) {
        if (item.id.isBlank() || item.choices.map { it.id }.distinct().size != item.choices.size) return null
        fields.add(item.id)
        fields.add(item.multiple.toString())
        fields.add(item.allowsOther.toString())
        fields.add(item.choices.size.toString())
        for (option in item.choices) fields.add(option.id.takeIf(String::isNotBlank) ?: return null)
    }
    return digestDraftKey(*fields.toTypedArray())
}

private fun agentQuestionDraftKey(prefs: SharedPreferences, owner: String?, row: AgentRow): String? {
    val active = (prefs as? AccountPreferenceLease)?.takeIf { it.current } ?: return null
    val request = row.permissionId?.takeIf(String::isNotBlank) ?: return null
    if (owner.isNullOrBlank() || row.permissionFingerprint.isNullOrBlank()) return null
    return "agent-question-draft.v1." + digestDraftKey(active.marker, owner, request)
}

internal fun encodeAgentQuestionDraft(
    row: AgentRow, activeItem: Int, answers: Map<String, AgentAnswer>,
): String? {
    val fingerprint = draftShape(row) ?: return null
    if (activeItem !in row.questions.indices) return null
    val items = JSONArray()
    for (question in row.questions) {
        val answer = answers[question.id]
        val choices = JSONArray()
        answer?.choices?.mapNotNull { choice ->
            question.choices.indexOfFirst { it.id == choice }.takeIf { it >= 0 }
        }?.distinct()?.sorted()?.forEach(choices::put)
        items.put(JSONObject().put("choices", choices))
    }
    return JSONObject().put("fingerprint", fingerprint).put("activeItem", activeItem)
        .put("items", items).toString()
}

internal fun decodeAgentQuestionDraft(row: AgentRow, encoded: String): AgentQuestionDraftSnapshot? = runCatching {
    val value = JSONObject(encoded)
    val fingerprint = draftShape(row) ?: return null
    if (value.text("fingerprint") != fingerprint) return null
    val active = value.opt("activeItem") as? Int ?: return null
    if (active !in row.questions.indices) return null
    val items = value.optJSONArray("items") ?: return null
    if (items.length() != row.questions.size) return null
    val restored = linkedMapOf<String, AgentAnswer>()
    for (index in row.questions.indices) {
        val question = row.questions[index]
        val values = items.optJSONObject(index)?.optJSONArray("choices") ?: return null
        if (!question.multiple && values.length() > 1) return null
        val choices = linkedSetOf<String>()
        for (position in 0 until values.length()) {
            val option = values.opt(position) as? Int ?: return null
            if (option !in question.choices.indices || !choices.add(question.choices[option].id)) return null
        }
        if (choices.isNotEmpty()) restored[question.id] = AgentAnswer(choices = choices)
    }
    AgentQuestionDraftSnapshot(active, restored)
}.getOrNull()

internal class AgentQuestionDraftStore(private val prefs: SharedPreferences) {
    fun load(row: AgentRow, owner: String?): AgentQuestionDraftSnapshot? {
        val key = agentQuestionDraftKey(prefs, owner, row) ?: return null
        val encoded = prefs.getString(key, null) ?: return null
        val restored = decodeAgentQuestionDraft(row, encoded)
        if (restored == null) prefs.edit().remove(key).apply()
        return restored
    }

    fun save(row: AgentRow, owner: String?, activeItem: Int, answers: Map<String, AgentAnswer>) {
        val key = agentQuestionDraftKey(prefs, owner, row) ?: return
        val encoded = encodeAgentQuestionDraft(row, activeItem, answers) ?: return
        if (prefs.getString(key, null) != encoded) prefs.edit().putString(key, encoded).apply()
    }

    fun clear(row: AgentRow, owner: String?) {
        val key = agentQuestionDraftKey(prefs, owner, row) ?: return
        prefs.edit().remove(key).apply()
    }
}
