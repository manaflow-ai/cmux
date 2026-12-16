package dev.cmux.android

import androidx.compose.foundation.layout.Column
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.stringResource
import org.json.JSONArray
import org.json.JSONObject

internal data class ChiefQuestion(val index: Int, val items: List<AgentAsk>) {
    fun answer(input: Map<String, AgentAnswer>): JSONObject {
        require(input.keys == items.map { it.id }.toSet())
        val selections = JSONObject()
        for (item in items) {
            val value = input.getValue(item.id)
            val ordered = item.choices.map { it.id }.filter { it in value.choices }
            val other = value.other.trim().takeUnless { it.isEmpty() }
            require(ordered.size == value.choices.size && (item.allowsOther || other == null))
            val count = ordered.size + (if (other != null) 1 else 0)
            require(count > 0 && (item.multiple || count == 1))
            selections.put(item.id, JSONObject().put("option_ids", JSONArray(ordered)).put("other", other))
        }
        return JSONObject().put("selections", selections)
    }
}

internal fun chiefQuestion(index: Int, part: JSONObject): ChiefQuestion? {
    if (index < 0 || part.text("type") != "question" || part.text("session") == null ||
        part.optJSONObject("state")?.text("kind") != "pending") return null
    val input = part.optJSONArray("items") ?: return null
    val items = input.chiefObjects().map { source ->
        val id = source.text("id") ?: return null
        // A local approval carries the Mac's person proof. The phone must
        // never render it as a remotely signable question, even from cache.
        if (id.startsWith("approval:")) return null
        val options = if (source.isNull("options")) JSONArray() else source.optJSONArray("options") ?: return null
        val choices = options.chiefObjects().map {
            AgentChoice(it.text("id") ?: return null, it.text("label") ?: return null, it.optString("detail"))
        }
        if (choices.distinctBy { it.id }.size != options.length()) return null
        if (choices.isEmpty() && !source.optBoolean("allows_other", true)) return null
        AgentAsk(id, source.text("header") ?: "Chief", source.text("prompt") ?: return null,
            choices, source.optBoolean("multi_select"), source.optBoolean("allows_other", true))
    }
    if (items.isEmpty() || items.distinctBy { it.id }.size != input.length()) return null
    return ChiefQuestion(index, items)
}

@Composable
internal fun ChiefQuestionView(session: ChiefSession, message: ChiefBubble, question: ChiefQuestion) {
    val id = "${message.id}#${question.index}"
    val status = session.answers[id]
    var confirm by remember(question) { mutableStateOf<Map<String, AgentAnswer>?>(null) }
    Column {
        if (status == null || status == "Not sent") AgentQuestionCard(
            AgentRow(id, AgentRowKind.QUESTION, message.body, questions = question.items),
        ) { confirm = it }
        if (status != null) Text(status)
        if (status == "Unconfirmed") TextButton(onClick = { session.checkAnswer(message, question) }) { Text("Check") }
    }
    confirm?.let { chosen ->
        AlertDialog(onDismissRequest = { confirm = null },
            title = { Text("Send answer to Chief?") },
            text = { Text(question.items.joinToString("\n") { item ->
                item.prompt + "\n" + chosen[item.id]?.labels(item).orEmpty().joinToString(", ")
            }) },
            confirmButton = { TextButton(onClick = {
                confirm = null
                session.answer(message, question, chosen)
            }) { Text(stringResource(R.string.ios_voice_chieflive_button_send)) } },
            dismissButton = { TextButton(onClick = { confirm = null }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } })
    }
}
