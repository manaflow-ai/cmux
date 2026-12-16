package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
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

/** Chromium uses a single ampersand for a keyboard mnemonic, and doubles a literal one. */
private fun withoutMnemonic(label: String) = buildString {
    var pending = false
    for (letter in label) {
        if (letter == '&' && !pending) pending = true
        else {
            pending = false
            append(letter)
        }
    }
}

/** Keep a separator only between visible rows. CEF sometimes renumbers system submenus
 * such as Speech into the low command-ID range. HTML select indices must stay unchanged. */
internal fun streamPhoneMenuRows(items: JSONArray, depth: Int = 0): JSONArray {
    val output = JSONArray()
    if (depth > 32) return output
    var pendingSeparator = false
    for (index in 0 until items.length()) {
        val source = items.optJSONObject(index) ?: continue
        val type = source.optString("type")
        if (type == "separator") {
            if (output.length() > 0) pendingSeparator = true
            continue
        }
        if (type !in setOf("command", "check", "radio", "submenu")) continue
        val id = (source.opt("id") as? Number)?.toLong() ?: continue
        if (id in streamMacOnlyCommands) continue
        val item = JSONObject().put("type", type).put("id", id)
            .put("label", withoutMnemonic(source.optString("label")))
            .put("enabled", source.optBoolean("enabled", true)).put("checked", source.optBoolean("checked"))
        if (type == "submenu") {
            val raw = source.optJSONArray("items") ?: continue
            val macOnly = (0 until raw.length()).all { child ->
                val row = raw.optJSONObject(child)
                row == null || row.optString("type") == "separator" || row.optLong("id") in 0L..999L
            }
            if (macOnly) continue
            val children = streamPhoneMenuRows(raw, depth + 1)
            if (children.length() == 0) continue
            item.put("items", children)
        }
        if (pendingSeparator) output.put(JSONObject().put("type", "separator"))
        pendingSeparator = false
        output.put(item)
    }
    return output
}

internal fun streamPhoneCommandIds(items: JSONArray): Set<Long> = buildSet {
    fun collect(rows: JSONArray) {
        for (index in 0 until rows.length()) {
            val item = rows.getJSONObject(index)
            if (!item.optBoolean("enabled", true)) continue
            when (item.optString("type")) {
                "command", "check", "radio" -> add(item.getLong("id"))
                "submenu" -> collect(item.getJSONArray("items"))
            }
        }
    }
    collect(streamPhoneMenuRows(items))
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
    key(event, token) {
        when {
            dialog != null -> {
                val kind = dialog.optString("kind")
                var value by remember { mutableStateOf(dialog.text("default_text").orEmpty()) }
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
                        if (kind != "alert") TextButton({ reply(false) }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
                    })
            }
            menu != null -> {
                val root = remember(menu) { streamContextMenuRows(menu) }
                val commands = remember(menu) { streamContextCommandIds(menu) }
                val path = remember(menu) { mutableStateListOf<JSONObject>() }
                val items = path.lastOrNull()?.optJSONArray("items") ?: root
                val select = menu.optString("kind") == "select"
                val multiple = select && menu.optBoolean("multiple")
                var selected by remember {
                    mutableStateOf((0 until root.length()).filter {
                        root.optJSONObject(it)?.optBoolean("checked") == true || it == menu.optInt("selected", -1)
                    }.toSet())
                }
                fun result(choice: String, id: Long = -1) {
                    val value = JSONObject().put("choice", choice)
                    if (choice == "indices") value.put("indices", JSONArray(selected.sorted()))
                    if (choice == "command") value.put("id", id)
                    send(StreamWire.message("menu.result").put("token", token).put("choice", value))
                }
                fun back() {
                    if (path.isEmpty()) result("cancel") else path.removeAt(path.lastIndex)
                }
                AlertDialog(onDismissRequest = ::back, text = {
                    Column(Modifier.verticalScroll(rememberScrollState())) {
                        path.lastOrNull()?.let { Text(it.optString("label"), style = MaterialTheme.typography.titleMedium) }
                        if (items.length() == 0) Text("No actions available")
                        for (index in 0 until items.length()) {
                            val row = items.optJSONObject(index) ?: continue
                            val type = row.optString("type")
                            if (type == "separator") HorizontalDivider()
                            else TextButton(onClick = {
                                if (select) {
                                    if (multiple) {
                                        selected = if (index in selected) selected - index else selected + index
                                    } else {
                                        selected = setOf(index)
                                        result("indices")
                                    }
                                } else if (type == "submenu") {
                                    path.add(row)
                                } else {
                                    val id = row.optLong("id", Long.MIN_VALUE)
                                    if (id in commands) result("command", id) else result("cancel")
                                }
                            }, enabled = row.optBoolean("enabled", true) && type != "group") {
                                if (if (select) index in selected else row.optBoolean("checked")) {
                                    Text("✓ ", Modifier.padding(end = 4.dp))
                                }
                                Text(row.optString("label"))
                                if (type == "submenu") Text("  ›")
                            }
                        }
                    }
                }, confirmButton = {
                    if (multiple) TextButton({ result("indices") }) { Text("Done") }
                }, dismissButton = {
                    TextButton(::back) { Text(if (path.isEmpty()) stringResource(R.string.ios_settings_mobile_signout_confirm_cancel) else "Back") }
                })
            }
        }
    }
}
