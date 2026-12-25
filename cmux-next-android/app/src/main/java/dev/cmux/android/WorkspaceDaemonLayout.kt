package dev.cmux.android

import org.json.JSONObject

/** One pinned workspace tile from the legacy sidebar_layout resource. */
internal data class LegacySidebarPin(
    val session: String,
    val resource: String,
    val itemId: String,
)

/**
 * `sidebar.get` and `sidebar_layout.get` both return a resource result, but
 * only the former has the document's revision and top-level items. Keep this
 * check in one place so an old layout can never be treated as a document.
 */
internal fun JSONObject.isSidebarDocument(): Boolean {
    val body = optJSONObject("result") ?: this
    return body.opt("revision") != null && body.optJSONArray("items") != null
}

internal fun JSONObject.isSidebarLayout(): Boolean {
    val body = optJSONObject("result") ?: this
    return body.optJSONArray("sections") != null
}

/** Parse the legacy Pinned section, retaining its Mac/session identity. */
internal fun JSONObject.legacySidebarPins(expectedSession: String? = null): List<LegacySidebarPin> {
    val body = optJSONObject("result") ?: this
    val sections = body.optJSONArray("sections") ?: return emptyList()
    val pinned = (0 until sections.length()).asSequence()
        .mapNotNull(sections::optJSONObject)
        .firstOrNull { it.text("id") == "sec_pinned" }
        ?: return emptyList()
    val items = pinned.optJSONArray("items") ?: return emptyList()
    return (0 until items.length()).mapNotNull { index ->
        val item = items.optJSONObject(index) ?: return@mapNotNull null
        val ref = item.optJSONObject("ref") ?: return@mapNotNull null
        if (ref.text("kind") != "workspace") return@mapNotNull null
        val value = ref.text("value") ?: return@mapNotNull null
        val separator = value.indexOf(':')
        if (separator <= 0 || separator == value.lastIndex) return@mapNotNull null
        val session = value.substring(0, separator)
        if (expectedSession != null && session != expectedSession) return@mapNotNull null
        val resource = value.substring(separator + 1)
        val id = item.text("id") ?: return@mapNotNull null
        LegacySidebarPin(session, resource, id)
    }
}

/**
 * Adapt the old pinned-tile resource to the document shape consumed by the
 * shared Rust workspace projection. The Mac remains authoritative for tile
 * order. Rows not present in the legacy layout are explicitly unpinned even
 * when an older daemon still carries its migratable row flag.
 */
internal fun legacyLayoutPlanDocument(
    layout: JSONObject,
    session: String,
    members: List<WsItem>,
    personal: JSONObject?,
): ByteArray {
    val pins = layout.legacySidebarPins(session)
    val pinResources = pins.mapTo(mutableSetOf()) { it.resource }
    val normalized = members.map { row ->
        row.copy(pinned = row.publicId?.let(pinResources::contains) == true)
    }
    val document = JSONObject(workspacePlanDocument(session, normalized, personal?.toString()?.encodeToByteArray())
        .decodeToString())
    val items = document.optJSONArray("items") ?: return document.toString().encodeToByteArray()
    val pinOrder = pins.mapIndexed { index, pin -> pin.resource to index }.toMap()
    for (index in 0 until items.length()) {
        val item = items.optJSONObject(index) ?: continue
        val body = item.optJSONObject("body") ?: continue
        if (body.text("type") != "workspace") continue
        val ref = body.optJSONObject("ref") ?: continue
        if (ref.text("session_id") != session) continue
        val resource = ref.text("workspace_id") ?: continue
        val pin = pinOrder[resource]
        if (pin != null) {
            item.put("section", "sec_pinned").remove("parent")
            item.put("order", pin.toString().padStart(10, '0') + "V")
        }
    }
    return document.toString().encodeToByteArray()
}
