package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject

private fun JSONObject.records(field: String): List<JSONObject> {
    val array = optJSONArray(field) ?: return emptyList()
    return (0 until array.length()).mapNotNull(array::optJSONObject)
}

/**
 * The review account and Macs predating sidebar.get only have row metadata.
 * Adapt it to the sidebar schema so they use the same Rust projection as a
 * modern Mac. A personal room pin is unrelated to a workspace's pinned flag.
 */
internal fun workspacePlanDocument(session: String, members: List<WsItem>, personal: ByteArray?): ByteArray {
    val reply = personal?.let { JSONObject(it.decodeToString()) }
    val data = reply?.optJSONObject("data") ?: reply
    val positions = data?.records("workspaces").orEmpty()
        .filter { it.optString("session_id") == session }
        .associateBy { it.optString("workspace_key") }
    val groups = data?.records("groups").orEmpty().associateBy { it.optString("id") }
    val machine = "sec_m_$session"
    val sections = JSONArray()
        .put(JSONObject().put("id", machine)
            .put("kind", JSONObject().put("type", "machine").put("session_id", session)))
        .put(JSONObject().put("id", "sec_pinned").put("kind", JSONObject().put("type", "pinned")))
    val items = JSONArray()
    val seen = hashSetOf<String>()
    // These are immutable snapshots. The key carries the original sidebar
    // position; fractional insertions happen exclusively on the Mac.
    fun place(index: Int, suffix: String) = index.coerceAtLeast(0).toString().padStart(10, '0') + suffix
    for ((index, ws) in members.withIndex()) {
        val resource = ws.publicId ?: ws.id
        val row = positions[ws.id]
        val rank = row?.optInt("index", index) ?: index
        val group = (row?.opt("group") as? String) ?: ws.group
        val parent = group?.takeUnless { ws.pinned }?.let { "itm_g_$it" }
        if (group != null && parent != null && seen.add(parent)) {
            val metadata = groups[group]
            val name = metadata?.optString("name") ?: group
            val body = JSONObject().put("type", "group").put("name", name)
                .put("collapsed", metadata?.optBoolean("collapsed") == true)
                .put("color", metadata?.opt("color") as? String)
            items.put(JSONObject().put("id", parent).put("section", machine)
                .put("order", place(metadata?.optInt("top_index", rank) ?: rank, "A")).put("body", body))
        }
        val ref = JSONObject().put("session_id", session).put("workspace_id", resource)
        val extra = JSONObject()
        if (ws.archived) extra.put("archived", true)
        if (ws.pinnedInGroup) extra.put("pinned", true)
        items.put(JSONObject().put("id", "itm_w_${session}_$resource")
            .put("section", if (ws.pinned) "sec_pinned" else machine)
            .put("parent", parent).put("order", place(rank, "V"))
            .put("extra", extra)
            .put("body", JSONObject().put("type", "workspace").put("ref", ref)))
    }
    return JSONObject().put("revision", "1").put("sections", sections).put("items", items)
        .toString().encodeToByteArray()
}

internal fun emptyMacSession(document: ByteArray, personal: ByteArray?): String? {
    val reply = personal?.let { JSONObject(it.decodeToString()) }
    ((reply?.optJSONObject("data") ?: reply)?.opt("registry_id") as? String)?.let { return it }
    val raw = JSONObject(document.decodeToString())
    val doc = raw.optJSONObject("result") ?: raw
    return doc.records("sections").mapNotNull {
        val kind = it.optJSONObject("kind") ?: return@mapNotNull null
        if (kind.optString("type") == "machine") kind.opt("session_id") as? String else null
    }.singleOrNull()
}

/** The Rust frame carries the header and its fold, but not its swatch.
 * Read presentation metadata once per document, scoped to its Mac. */
internal fun workspaceGroupColors(document: ByteArray): Map<String, String> = buildMap {
    val raw = JSONObject(document.decodeToString())
    val doc = raw.optJSONObject("result") ?: raw
    for (item in doc.records("items")) {
        val body = item.optJSONObject("body") ?: continue
        if (body.optString("type") != "group") continue
        val color = body.opt("color") as? String ?: continue
        put(item.getString("id"), color)
    }
}
