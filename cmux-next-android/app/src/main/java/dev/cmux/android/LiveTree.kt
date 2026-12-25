package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject

/** Collect list-workspaces pages on the owning channel. The Rust WorkspacesListStore
 * consumes the raw rows in WorkspaceProvider. No sorting, pinning, folds or view policy here.
 * A cursor is paired with one complete tree on one Mac. On a reconnect the host either
 * recognizes the cursor's epoch or forces a new snapshot. */
internal class LiveTree(
    private val mac: String,
    val capabilities: Set<String>,
) {
    private var rows = emptyList<JSONObject>()
    private var generation: String? = null
    private var registry: String? = null
    private var cursor: JSONObject? = null
    private val snapshots = "list-workspaces-snapshot-v1" in capabilities
    private val pages = snapshots || "list-workspaces-page-v1" in capabilities
    private val deltas = "workspace-list-delta-v1" in capabilities

    suspend fun refresh(request: suspend (JSONObject) -> JSONObject): List<JSONObject> {
        val since = cursor
        if (since != null && deltas) {
            val response = request(JSONObject().put("since", since).put("limit", PAGE_SIZE))
            if (applyDelta(response, since)) return rows
        }
        // The host may have reclaimed the snapshot before the final page arrived.
        repeat(2) { if (whole(request)) return rows }
        throw LiveError("snapshot_expired")
    }

    private suspend fun whole(request: suspend (JSONObject) -> JSONObject): Boolean {
        val params = JSONObject()
        if (pages) params.put("limit", PAGE_SIZE)
        if (snapshots) params.put("snapshot", true)
        val first = request(params)
        val session = first.text("registry_id")
        val run = first.text("generation")
        val snapshot = first.text("snapshot")
        val total = first.optInt("total", -1)
        val collected = LinkedHashMap<Long, JSONObject>()
        var page = first
        var after = 0
        var count = 0
        do {
            if (++count > MAX_PAGES) throw LiveError("too_large")
            if (page.optBoolean("snapshot_expired") ||
                page.text("snapshot")?.let { it != snapshot } == true ||
                page.text("generation")?.let { it != run } == true ||
                page.text("registry_id")?.let { it != session } == true) return false
            val part = page.optJSONArray("workspaces") ?: throw LiveError("invalid_reply")
            for (i in 0 until part.length()) {
                val row = part.optJSONObject(i) ?: throw LiveError("invalid_reply")
                val id = (row.opt("id") as? Number)?.toLong() ?: throw LiveError("invalid_reply")
                if (collected.put(id, tag(row, run, session)) != null) return false
            }
            if (page.isNull("next")) break
            val next = page.optInt("next", -1)
            if (next <= after || next != collected.size || !pages) throw LiveError("invalid_reply")
            after = next
            page = request(JSONObject().put("limit", PAGE_SIZE).put("after", after).apply {
                if (snapshot != null) put("snapshot", snapshot)
            })
        } while (true)
        if (total >= 0 && total != collected.size) return false
        rows = collected.values.toList()
        registry = session
        generation = run
        cursor = position(first)
        // A snapshot may have changed while it was being read. Joining it to its
        // cursor also catches modifications announced before subscribe returned.
        val since = cursor
        if (deltas && since != null && after != 0 && snapshot != null) {
            return applyDelta(request(JSONObject().put("since", since).put("limit", PAGE_SIZE)), since)
        }
        return true
    }

    private fun applyDelta(reply: JSONObject, since: JSONObject): Boolean {
        val next = position(reply) ?: return false
        if (!reply.optBoolean("delta") || next.text("epoch") != since.text("epoch") ||
            next.getLong("seq") < since.getLong("seq") ||
            reply.text("generation")?.let { it != generation } == true ||
            reply.text("registry_id")?.let { it != registry } == true) return false
        val order = reply.optJSONArray("order")
        val removed = reply.optJSONArray("removed") ?: JSONArray()
        val changed = reply.optJSONArray("changed") ?: JSONArray()
        if (order == null && removed.length() > 0) return false
        if (order == null && changed.length() == 0) {
            cursor = next
            return true
        }
        val byId = rows.associateByTo(LinkedHashMap()) { it.getLong("id") }
        val seen = mutableSetOf<Long>()
        for (i in 0 until changed.length()) {
            val row = changed.optJSONObject(i) ?: return false
            val id = (row.opt("id") as? Number)?.toLong() ?: return false
            if (!seen.add(id) || (order == null && id !in byId)) return false
            byId[id] = tag(row, generation, registry)
        }
        for (i in 0 until removed.length()) byId.remove((removed.opt(i) as? Number)?.toLong() ?: return false)
        rows = if (order == null) byId.values.toList() else List(order.length()) { i ->
            // A missing or duplicate id means we cannot establish the Mac's order.
            val id = (order.opt(i) as? Number)?.toLong() ?: return false
            byId.remove(id) ?: return false
        }
        cursor = next
        return true
    }

    private fun tag(row: JSONObject, run: String?, session: String?) =
        row.put("macId", mac).put("generation", run).put("registry_id", session)

    private fun position(json: JSONObject): JSONObject? {
        val epoch = json.text("epoch") ?: return null
        val seq = (json.opt("seq") as? Number)?.toLong()?.takeIf { it >= 0 } ?: return null
        return JSONObject().put("epoch", epoch).put("seq", seq)
    }

    private companion object {
        const val PAGE_SIZE = 100_000
        const val MAX_PAGES = 4_096
    }
}
