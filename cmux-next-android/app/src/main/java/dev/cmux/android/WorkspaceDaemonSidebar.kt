package dev.cmux.android

import org.json.JSONObject

/** Resolve mutation addresses. The shared WorkspacesListStore owns the list
 * projection and folds. Older Macs expose only the personal arrangement. */
internal class WorkspaceSidebar(
    val document: JSONObject?,
    val personal: JSONObject? = null,
    registry: String? = null,
) {
    private val groups = mutableMapOf<Pair<String, String>, JSONObject>()
    private val groupRanks = mutableMapOf<Pair<String, String>, String>()
    private val items = mutableMapOf<Pair<String, String>, JSONObject>()
    private val personalGroups = personal?.workspaceEntries("groups").orEmpty().associateBy { it.text("id") }
    private val positions = personal?.workspaceEntries("workspaces").orEmpty()
        .sortedBy { it.optInt("index") }
    val personalOrder = positions.mapNotNull { row ->
        val session = row.text("session_id") ?: return@mapNotNull null
        val key = row.text("workspace_key") ?: return@mapNotNull null
        session to key
    }
    private val ranks = personalOrder.withIndex().associate { it.value to it.index }
    private val memberships = mutableMapOf<Pair<String, String>, String>()
    private val entries = document?.workspaceEntries("items").orEmpty()
    private val machines = entries.mapNotNull { it.text("section")?.takeIf { s -> s.startsWith("sec_m_") } }
        .mapTo(mutableSetOf()) { it.removePrefix("sec_m_") }
    val session = registry ?: personal?.text("registry_id") ?: machines.singleOrNull()

    init {
        for (item in entries) {
            val body = item.optJSONObject("body") ?: continue
            val section = item.text("section") ?: continue
            when (body.text("type")) {
                "group" -> if (section.startsWith("sec_m_")) {
                    val id = item.text("id")?.removePrefix("itm_g_") ?: continue
                    val key = section.removePrefix("sec_m_") to id
                    groups[key] = body
                    item.text("order")?.let { groupRanks[key] = it }
                }
                "workspace" -> {
                    val ref = body.optJSONObject("ref") ?: continue
                    val machine = ref.text("session_id") ?: continue
                    val resource = ref.text("workspace_id") ?: continue
                    if (section == "sec_m_$machine" || section == "sec_pinned") {
                        items[machine to resource] = item
                    }
                }
            }
        }
        if (session != null && session !in machines) {
            // A legacy group is editable here only when empty or entirely on
            // this registry. Two linked Macs may use identical workspace keys.
            val others = mutableSetOf<String>()
            for (position in positions) {
                val group = position.text("group") ?: continue
                val key = position.text("workspace_key") ?: continue
                if (position.text("session_id") != session) others.add(group)
                else memberships[session to key] = group
            }
            for ((id, metadata) in personalGroups) {
                if (id != null && id !in others) groups[session to id] = metadata
            }
        }
    }

    fun item(row: WsItem): JSONObject? {
        val registry = row.session ?: return null
        val resource = row.publicId ?: return null
        return items[registry to resource]
    }

    private fun membership(row: WsItem): String? {
        val registry = row.session ?: return null
        return if (registry in machines) item(row)?.text("parent")?.removePrefix("itm_g_")
            else memberships[registry to row.id]
    }

    fun belongs(row: WsItem, groupId: String): Boolean = membership(row) == groupId

    private fun JSONObject.label() = text("name") ?: "Unnamed Group"

    fun requireGroup(session: String?, id: String, name: String): String {
        if (session == null || groups[session to id]?.label() != name) throw LiveError("missing_group")
        return id
    }

    /** Ambiguous display names must never direct a write to an unintended group. */
    fun groupId(session: String?, name: String): String =
        groups.entries.singleOrNull { it.key.first == session && it.value.label() == name }
            ?.key?.second ?: throw LiveError("missing_group")

    fun groupPinned(id: String): Boolean = personalGroups[id]?.optBoolean("pinned") == true ||
        (session != null && groups[session to id]?.optBoolean("pinned") == true)

    fun groupColor(id: String): String? = session?.let { groups[it to id]?.text("color") }

    fun groupColored(id: String): Boolean = groupColor(id)?.let { it != "none" } == true

    fun nextColor(): String {
        val used = groups.filterKeys { it.first == session }.values.mapNotNull { it.text("color") }.toSet()
        return listOf("red", "green", "yellow", "purple", "cyan", "orange", "pink")
            .firstOrNull { it !in used } ?: "grey"
    }

    fun room(workspace: String?): String {
        if (session == null || personal == null) return "default"
        if (workspace != null) personal.workspaceEntries("pins").firstOrNull {
            it.text("session_id") == session && it.text("workspace_key") == workspace
        }?.text("profile")?.let { return it }
        return personal.workspaceEntries("profiles").filter { room ->
            val follows = room.optJSONArray("follows") ?: return@filter false
            (0 until follows.length()).any { follows.optString(it) == session }
        }.minByOrNull { it.optInt("index") }?.text("id") ?: "default"
    }

    /** A group occupies one place in the section. Compare member positions
     * only after that place. Missing entries retain their daemon order. */
    fun order(members: List<WsItem>): List<WsItem> =
        members.sortedWith(compareBy<WsItem, String?>(nullsLast()) {
            val parent = if (it.session != null && it.groupId != null) groupRanks[it.session to it.groupId] else null
            parent ?: item(it)?.text("order")
        }.thenBy { item(it)?.text("order") }
            .thenBy { if (it.session == null) Int.MAX_VALUE else ranks[it.session to it.id] ?: Int.MAX_VALUE })

    fun decorate(row: WsItem): WsItem {
        val registry = row.session ?: return row
        val item = item(row)
        val group = membership(row)?.takeIf { registry to it in groups }
        val pinned = if (document != null) item?.text("section") == "sec_pinned" else row.pinned
        return row.copy(pinned = pinned, groupId = group, group = group?.let { groups[registry to it]?.label() })
    }
}

/** Resolve the exact sets the close dialog listed before making any writes.
 * A new member must not be closed or left ungrouped by deleting its group. */
internal fun confirmedWorkspaceGroups(
    confirmed: List<WsItem>,
    current: List<WsItem>,
    groupId: String,
    name: String,
    others: Boolean,
): Map<String, List<WsItem>> {
    val expected = confirmed.filter { row ->
        if (others) row.group != null && row.group != name && row.groupId != groupId
        else row.group == name && row.groupId == groupId
    }
    if (expected.isEmpty()) throw LiveError("stale_workspace")
    val byId = expected.associateBy { it.id }
    val ids = expected.mapTo(mutableSetOf()) { it.groupId ?: throw LiveError("missing_group") }
    val targets = current.filter { it.groupId in ids }
    if (targets.size != expected.size || byId.size != expected.size || targets.any { row ->
            val old = byId[row.id]
            old == null || !old.sameDaemonRow(row) || old.groupId != row.groupId || old.group != row.group
        }) throw LiveError("stale_workspace")
    return targets.groupBy { requireNotNull(it.groupId) }
}
