package dev.cmux.android

import android.content.SharedPreferences
import androidx.compose.runtime.*
import org.json.JSONArray
import org.json.JSONObject

/** Retain interaction IDs only. Pending approvals and the contents of messages must not be restored as authority. */
internal class FeedMarks(private val prefs: SharedPreferences, private val prefix: String) {
    var read by mutableStateOf(load("read"))
        private set
    var done by mutableStateOf(load("done"))
        private set
    var muted by mutableStateOf(load("muted"))
        private set

    private fun load(key: String): Set<String> {
        val stored = prefs.getString("$prefix.$key", null) ?: return emptySet()
        return runCatching {
            val array = JSONArray(stored)
            (0 until array.length()).map { array.getString(it) }.toSet()
        }.getOrDefault(emptySet())
    }

    private fun write(key: String, ids: Set<String>): Set<String> {
        val kept = ids.toList().takeLast(500)
        prefs.edit().putString("$prefix.$key", JSONArray(kept).toString()).apply()
        return kept.toSet()
    }

    private var fromMac = load("acknowledged")

    fun importRead(ids: Set<String>) {
        val fresh = ids - fromMac
        if (fresh.isEmpty()) return
        mark(fresh)
        fromMac = write("acknowledged", fromMac + fresh)
    }

    fun mark(ids: Set<String>) { read = write("read", read + ids) }
    fun unread(id: String) { read = write("read", read - id) }
    fun archive(id: String) {
        mark(setOf(id))
        done = write("done", done + id)
    }

    fun undo(id: String) { done = write("done", done - id) }
    fun toggleMute(id: String) {
        muted = write("muted", if (id in muted) muted - id else muted + id)
    }
}

/** Use the same action vocabulary and text normalization as notification replies. This function
 * does not authorize or submit approvals. Live approvals still require the paired Mac's proof. */
internal fun feedAnswer(
    actionId: String,
    text: String? = null,
    invoke: (String, String) -> String = RustMobileApi::feedPush,
): JSONObject? {
    val request = JSONObject().put("action", actionId).put("text", text)
    return JSONObject(invoke("answer_for_action", request.toString())).optJSONObject("answer")
}

internal fun feedScope(prefs: SharedPreferences) = "feed." + prefs.getString("activeTeam", "default")

@Composable
internal fun feedBadge(): Int {
    val context = LocalFeed.current ?: return 0
    return context.demoCount ?: context.model.posts.waitingCount(context.marks)
}
