package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import org.json.JSONArray
import org.json.JSONObject

/** Chromium/CEF commands whose effect is on the Mac itself. A phone cannot show their
 * pasteboard, disk, printer, speech or developer-tools result, so the iOS viewer removes them
 * from context menus before presenting the page's offer. Keep this list in sync with
 * RemoteBrowserMenu.phoneRows in the Swift viewer. */
private val streamMacOnlyCommands = setOf(
    50102L, 50103L, 50104L, 50107L, 50110L, 50111L, 50120L, 50121L, 50122L,
    50158L, 50150L, 50151L, 50152L, 50153L, 50161L, 50162L, 50165L,
    50180L, 50181L, 50182L, 35003L, 35004L, 35011L, 51034L,
    112L, 113L, 114L, 131L,
)

private fun isStreamSeparator(item: JSONObject) = item.optString("type") == "separator"

/** Apply RemoteBrowserMenu.phoneRows to a JSON menu. Separators are kept only between rows, and
 * submenu children are filtered recursively. The returned objects are copies, so a stale page
 * event cannot be changed by a later recomposition. */
internal fun streamPhoneMenuRows(items: JSONArray): JSONArray {
    val output = JSONArray()
    var pendingSeparator = false
    for (index in 0 until items.length()) {
        val source = items.optJSONObject(index) ?: continue
        if (isStreamSeparator(source)) {
            if (output.length() > 0) pendingSeparator = true
            continue
        }
        val type = source.optString("type")
        if (source.optLong("id", Long.MIN_VALUE) in streamMacOnlyCommands) continue
        val item = JSONObject(source.toString())
        if (type == "submenu") {
            val children = streamPhoneMenuRows(source.optJSONArray("items") ?: JSONArray())
            // The Swift viewer hides a submenu whose rows all disappeared, including rows that
            // were only separators.
            if (children.length() == 0) continue
            item.put("items", children)
        }
        if (pendingSeparator && output.length() > 0) output.put(JSONObject().put("type", "separator"))
        pendingSeparator = false
        output.put(item)
    }
    return output
}

/** IDs accepted from a context menu after phone-only filtering. A submenu itself is not a
 * command, but command/check/radio descendants remain selectable. */
internal fun streamPhoneCommandIds(items: JSONArray): Set<Long> {
    val ids = linkedSetOf<Long>()
    for (index in 0 until items.length()) {
        val item = items.optJSONObject(index) ?: continue
        when (item.optString("type")) {
            "command", "check", "radio" -> {
                val id = item.optLong("id", Long.MIN_VALUE)
                if (id != Long.MIN_VALUE && id !in streamMacOnlyCommands) ids += id
            }
            "submenu" -> ids += streamPhoneCommandIds(item.optJSONArray("items") ?: JSONArray())
        }
    }
    return ids
}

internal fun streamContextMenuRows(menu: JSONObject): JSONArray =
    if (menu.optString("kind") == "context")
        streamPhoneMenuRows(menu.optJSONArray("items") ?: JSONArray())
    else menu.optJSONArray("items") ?: JSONArray()

internal fun streamContextCommandIds(menu: JSONObject): Set<Long> =
    if (menu.optString("kind") == "context")
        streamPhoneCommandIds(menu.optJSONArray("items") ?: JSONArray())
    else emptySet()

/** A page gets an answer only to its current, numbered prompt. */
@Composable
internal fun StreamDialog(event: JSONObject, send: (JSONObject) -> Unit) {
    val token = event.optLong("token")
    val dialog = event.optJSONObject("dialog")
    val menu = event.optJSONObject("menu")
    key(token) {
        when {
            dialog != null -> {
                val kind = dialog.optString("kind")
                var value by remember { mutableStateOf(dialog.optString("default_text", "")) }
                fun reply(yes: Boolean) {
                    send(StreamWire.message("dialog.result").put("token", token).put("accept", yes)
                        .put("text", if (kind == "prompt" && yes) value else JSONObject.NULL))
                }
                AlertDialog(onDismissRequest = { reply(kind == "alert") },
                    title = { Text(dialog.optString("origin").ifBlank { "This page says" }) },
                    text = {
                        Column(Modifier.verticalScroll(rememberScrollState())) {
                            Text(dialog.optString("message"))
                            if (kind == "prompt") OutlinedTextField(value, { value = it })
                        }
                    },
                    confirmButton = {
                        TextButton({ reply(true) }) {
                            Text(when {
                                kind != "beforeunload" -> "OK"
                                dialog.optBoolean("is_reload") -> "Reload"
                                else -> "Leave"
                            })
                        }
                    },
                    dismissButton = {
                        if (kind != "alert") TextButton({ reply(false) }) { Text("Cancel") }
                    })
            }
            menu != null -> {
                val items = remember(menu) { streamContextMenuRows(menu) }
                val multiple = menu.optBoolean("multiple")
                var selected by remember {
                    mutableStateOf((0 until items.length()).filter {
                        items.optJSONObject(it)?.optBoolean("checked") == true || it == menu.optInt("selected", -1)
                    }.toSet())
                }
                fun result(choice: String, id: Long = -1) {
                    val value = JSONObject().put("choice", choice)
                    if (choice == "indices") value.put("indices", JSONArray(selected.sorted()))
                    if (choice == "command") value.put("id", id)
                    send(StreamWire.message("menu.result").put("token", token).put("choice", value))
                }
                AlertDialog(onDismissRequest = { result("cancel") }, text = {
                    Column(Modifier.verticalScroll(rememberScrollState())) {
                        for (index in 0 until items.length()) {
                            val row = items.optJSONObject(index) ?: continue
                            val type = row.optString("type")
                            if (type == "separator") HorizontalDivider()
                            else TextButton(onClick = {
                                if (menu.optString("kind") == "select") {
                                    if (multiple) {
                                        selected = if (index in selected) selected - index else selected + index
                                    } else {
                                        selected = setOf(index)
                                        result("indices")
                                    }
                                } else {
                                    val commandIds = streamContextCommandIds(menu)
                                    val id = row.optLong("id", Long.MIN_VALUE)
                                    if (row.optString("type") in setOf("command", "check", "radio") &&
                                        id in commandIds) result("command", id)
                                    else result("cancel")
                                }
                            }, enabled = row.optBoolean("enabled", true) && type !in setOf("group", "submenu")) {
                                if (index in selected) Text("✓ ", Modifier.padding(end = 4.dp))
                                Text(row.optString("label"))
                            }
                        }
                    }
                }, confirmButton = {
                    if (multiple) TextButton({ result("indices") }) { Text("Done") }
                }, dismissButton = {
                    TextButton({ result("cancel") }) { Text("Cancel") }
                })
            }
        }
    }
}
