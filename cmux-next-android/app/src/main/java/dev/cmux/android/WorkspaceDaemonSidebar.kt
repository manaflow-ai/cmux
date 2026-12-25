package dev.cmux.android

import org.json.JSONObject

/** Resolve mutation addresses. The shared WorkspacesListStore owns the list
 * projection and folds. Older Macs expose only the personal arrangement. */
internal class WorkspaceSidebar(
    val document: JSONObject?,
    val personal: JSONObject? = null,
    registry: String? = null,
    val layout: JSONObject? = null,
    val generation: String? = null,
) {
    private val groups = mutableMapOf<Pair<String, String>, JSONObject>()
    private val pinnedGroups = mutableSetOf<Pair<String, String>>()
    private val archivedGroups = mutableSetOf<Pair<String, String>>()
    private val documentPlaces = mutableMapOf<Pair<String, String>, Int>()
    private val items = mutableMapOf<Pair<String, String>, JSONObject>()
    private val personalGroups = personal?.workspaceEntries("groups").orEmpty().associateBy { it.text("id") }
    private val positions = personal?.workspaceEntries("workspaces").orEmpty()
        .sortedBy { it.optInt("index") }
    private val legacyPins = layout?.legacySidebarPins(registry).orEmpty()
        .associateBy { it.session to it.resource }
    private val legacyPinOrder = legacyPins.values.groupBy { it.session }
        .mapValues { (_, pins) -> pins.map { it.resource } }
    val personalOrder = positions.mapNotNull { row ->
        val session = row.text("session_id") ?: return@mapNotNull null
        val key = row.text("workspace_key") ?: return@mapNotNull null
        session to key
    }
    private val ranks = personalOrder.withIndex().associate { it.value to it.index }
    private val memberships = mutableMapOf<Pair<String, String>, String>()
    private val doc = document?.optJSONObject("result") ?: document
    private val entries = doc?.workspaceEntries("items").orEmpty()
    private val machines = entries.mapNotNull { it.text("section")?.takeIf { s -> s.startsWith("sec_m_") } }
        .mapTo(mutableSetOf()) { it.removePrefix("sec_m_") }
    val session = registry ?: personal?.text("registry_id") ?:
        (machines + legacyPins.keys.map { it.first }).distinct().singleOrNull()

    init {
        if (doc != null) indexAddresses()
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

    /** Index all mutation anchors, even the rows Rust leaves out of a folded
     * or filtered frame. Fractional order keys rank only siblings. A group
     * in the Pinned band belongs to a Mac only if it contains one of its refs. */
    private fun indexAddresses() {
        val siblings = entries.filter { it.text("id") != null }.distinctBy { it.text("id") }
            .groupBy { it.text("section") to it.text("parent") }
        var place = 0
        fun visit(section: String, parent: String?, inheritedArchive: Boolean, depth: Int): Set<String> {
            if (depth > 16) return emptySet()
            val owners = mutableSetOf<String>()
            val children = siblings[section to parent].orEmpty()
                .sortedWith(compareBy<JSONObject> { it.optString("order") }.thenBy { it.getString("id") })
            for (item in children) {
                val body = item.optJSONObject("body") ?: continue
                val id = item.getString("id")
                when (body.text("type")) {
                    "workspace" -> {
                        val ref = body.optJSONObject("ref") ?: continue
                        val machine = ref.text("session_id") ?: continue
                        if (section != "sec_pinned" && section != "sec_m_$machine") continue
                        val key = machine to (ref.text("workspace_id") ?: continue)
                        if (key in items) continue
                        owners += machine
                        items[key] = item
                        documentPlaces[key] = place++
                    }
                    "group" -> {
                        val archived = inheritedArchive || item.optJSONObject("extra")?.opt("archived") == true
                        val nested = visit(section, id, archived, depth + 1)
                        val registries = if (section == "sec_pinned") nested else setOf(section.removePrefix("sec_m_"))
                        for (machine in registries) {
                            val key = machine to id.removePrefix("itm_g_")
                            groups[key] = body
                            if (section == "sec_pinned") pinnedGroups += key
                            if (archived) archivedGroups += key
                        }
                        owners += registries
                    }
                }
            }
            return owners
        }
        visit("sec_pinned", null, false, 0)
        pinnedGroups.mapTo(machines) { it.first }
        for (machine in machines) visit("sec_m_$machine", null, false, 0)
    }

    fun item(row: WsItem): JSONObject? {
        val registry = row.session ?: return null
        val resource = row.publicId ?: return null
        return items[registry to resource] ?: if (document == null) {
            legacyPins[registry to resource]?.let { pin ->
                JSONObject().put("id", pin.itemId).put("section", "sec_pinned")
            }
        } else null
    }

    /** The index after removing [row], as required by legacy item.move. */
    fun legacyPinMoveIndex(row: WsItem, anchor: WsItem, after: Boolean): Int? {
        if (document != null) return null
        val registry = row.session ?: return null
        if (registry != anchor.session) return null
        val source = row.publicId ?: return null
        val target = anchor.publicId ?: return null
        if (source == target) return null
        val order = legacyPinOrder[registry].orEmpty().filterNot { it == source }
        val at = order.indexOf(target)
        return at.takeIf { it >= 0 }?.let { it + if (after) 1 else 0 }
    }

    private fun membership(row: WsItem): String? {
        val registry = row.session ?: return null
        val item = item(row)
        return if (item != null || registry in machines) item?.text("parent")?.removePrefix("itm_g_")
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
        (session != null && ((session to id) in pinnedGroups || groups[session to id]?.optBoolean("pinned") == true))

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
    fun order(members: List<WsItem>): List<WsItem> = members.sortedWith(
        compareByDescending<WsItem> { it.pinned }.thenBy { place(it) ?: Int.MAX_VALUE }
    )

    private fun place(row: WsItem): Int? {
        val registry = row.session ?: return null
        // A Mac can have only root pins and no machine section at all.
        val index = row.publicId?.let { documentPlaces[registry to it] ?: legacyPinOrder[registry]?.indexOf(it)?.takeIf { at -> at >= 0 } }
        return index ?: if (registry in machines) null else ranks[registry to row.id]
    }

    fun decorate(row: WsItem): WsItem {
        val registry = row.session ?: return row
        val item = item(row)
        val group = membership(row)?.takeIf { registry to it in groups }
        val pinned = when {
            document != null -> item?.text("section") == "sec_pinned" && item.text("parent") == null
            layout != null -> row.publicId?.let { legacyPins.containsKey(registry to it) } == true
            else -> row.pinned
        }
        val extra = item?.optJSONObject("extra")
        val archived = if (document == null) row.archived else !pinned &&
            (extra?.opt("archived") == true || group != null && registry to group in archivedGroups)
        val inside = !pinned && !archived && group != null &&
            (if (document != null) extra?.opt("pinned") == true else row.pinnedInGroup)
        return row.copy(pinned = pinned, pinnedInGroup = inside, archived = archived, groupId = group, sidebarPlace = place(row),
            group = group?.let { groups[registry to it]?.label() })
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
