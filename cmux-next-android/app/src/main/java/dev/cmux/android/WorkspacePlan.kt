package dev.cmux.android

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import uniffi.cmux_mobile_link_ffi.ListMac
import uniffi.cmux_mobile_link_ffi.ListMacState
import uniffi.cmux_mobile_link_ffi.ListRow
import uniffi.cmux_mobile_link_ffi.ListRowInput
import uniffi.cmux_mobile_link_ffi.ListRowKind
import uniffi.cmux_mobile_link_ffi.ListSectionKind
import uniffi.cmux_mobile_link_ffi.ListView
import uniffi.cmux_mobile_link_ffi.WorkspacesListStore

/**
 * One in-memory store per signed-in team. Rust projects the Mac sidebar, orders
 * pinned and waiting rows across Macs, and owns nested folds. Compose consumes
 * complete frames and keys its lazy list by the same Mac + workspace identity.
 */
internal class WorkspacePlan(private val demo: Boolean = false) : AutoCloseable {
    private val queue = Mutex()
    private var store: WorkspacesListStore? = null
    private class Document(val session: String, val bytes: ByteArray, val legacy: Boolean) {
        val colors = workspaceGroupColors(bytes)
    }
    private val loaded = mutableMapOf<String, Document>()
    @Volatile private var disposed = false

    suspend fun sections(
        rows: List<WsItem>,
        scope: String?,
        folds: Set<String>,
        docs: Map<String, ByteArray> = emptyMap(),
        personal: Map<String, ByteArray> = emptyMap(),
    ): List<WsSection> = withContext(Dispatchers.Default) {
        try {
            queue.withLock {
                check(!disposed)
                val list = store ?: WorkspacesListStore.inMemory().also { store = it }
                val byMac = rows.groupBy { it.macId }
                val macs = byMac.map { (id, members) ->
                    ListMac(id, members.first().session ?: id, ListMacState.LIVE)
                }.toMutableList()
                if (!demo) {
                    for ((id, doc) in docs) {
                        if (id in byMac) continue
                        // A Mac can have only empty workspace groups. Use its
                        // own registry id, never a different machine's section.
                        val session = emptyMacSession(doc, personal[id]) ?: continue
                        macs += ListMac(id, session, ListMacState.LIVE)
                    }
                }
                list.setMacs(macs)
                for (mac in macs) {
                    val members = byMac[mac.mac].orEmpty()
                    val doc = if (demo) null else docs[mac.mac]
                    val old = if (demo) null else personal[mac.mac]
                    val cached = loaded[mac.mac]?.takeIf { it.session == mac.session }
                    val reconnecting = !demo && doc == null && old == null && cached != null
                    val input = when {
                        reconnecting -> cached?.bytes
                        doc != null -> doc
                        old != null || members.any { it.pinned || it.group != null } ->
                            workspacePlanDocument(mac.session, members, old)
                        // A missing document is the normal case in a demo
                        // and on older Macs. Feed rows directly in live order.
                        mac.mac in loaded -> EMPTY_DOC
                        else -> null
                    }
                    if (input != null && !input.contentEquals(cached?.bytes)) {
                        check(list.loadDoc(mac.mac, input).ok) { "Could not read the Mac sidebar" }
                        loaded[mac.mac] = Document(mac.session, input, doc == null)
                    }
                    val legacy = loaded[mac.mac]?.legacy ?: true
                    list.resetRows(mac.mac, members.map { ws ->
                        ListRowInput(
                            ws.id, ws.publicId ?: ws.id.takeIf { legacy }, ws.waiting, ws.name,
                            ws.lastActivityAt?.toDouble()?.div(1000.0), 0u, byteArrayOf(),
                        )
                    })
                }
                for (key in folds) {
                    val id = key.removePrefix("open/")
                    if (!id.startsWith("group/")) continue
                    val target = id.removePrefix("group/")
                    val mac = target.substringBefore('/')
                    if (mac in byMac || mac in docs) list.setFold(mac, target.substringAfter('/'), key == id)
                }
                list.setView(ListView(scope, false))
                list.prepare()
                val frame = list.takeFrame() ?: list.current()
                val lookup = rows.associateBy { it.macId to it.id }
                frame.sections.flatMapIndexed { index, section ->
                    workspaceSectionRows(section.kind, list.rows(index.toUInt()), lookup) { mac, id ->
                        loaded[mac]?.colors?.get(id)
                    }
                }
            }
        } finally {
            if (disposed) close()
        }
    }

    private companion object {
        val EMPTY_DOC = """{"revision":"0","sections":[],"items":[]}""".encodeToByteArray()
    }

    private fun release() {
        loaded.clear()
        store?.close()
        store = null
    }

    override fun close() {
        disposed = true
        // The route may be disposed on the UI thread during a background
        // ingest. In that case the last owner releases the native store.
        if (queue.tryLock()) {
            try { release() } finally { queue.unlock() }
        }
    }
}

/** Split the flat, ordered Rust frame into LazyColumn runs. A loose row
 * following a group ends the group, without repeating the section title. */
internal fun workspaceSectionRows(
    section: ListSectionKind,
    plan: List<ListRow>,
    lookup: Map<Pair<String, String>, WsItem>,
    color: (String, String) -> String?,
): List<WsSection> = buildList {
    var heading: ListRowKind.GroupHeader? = null
    var title = ""
    val rows = mutableListOf<WsItem>()
    var run = 0

    fun flush() {
        val group = heading
        if (group != null) {
            val name = group.name.ifBlank { "Unnamed Group" }
            add(WsSection(
                "group/${group.mac}/${group.group}", name, rows.toList(),
                group = name, macId = group.mac, groupId = group.group.removePrefix("itm_g_"),
                folded = group.folded, members = group.members.toInt(), groupColor = color(group.mac, group.group),
            ))
        } else if (rows.isNotEmpty() || title.isNotEmpty()) {
            // Rust can place a group immediately after the section title
            // when every preceding loose workspace moved into Needs You.
            // The title still belongs above that group, even if it is folded.
            add(WsSection("${section.name}/${run++}", title, rows.toList()))
        }
        heading = null
        title = ""
        rows.clear()
    }

    for (row in plan) {
        when (val value = row.kind) {
            is ListRowKind.Title -> title = when (value.section) {
                ListSectionKind.NEEDS_YOU -> "Needs You"
                ListSectionKind.PINNED -> "Pinned"
                ListSectionKind.WORKSPACES -> "Recent"
            }
            is ListRowKind.GroupHeader -> {
                flush()
                heading = value
            }
            is ListRowKind.Workspace -> {
                if (heading != null && row.depth.toInt() == 0) flush()
                lookup[value.mac to value.workspace]?.let { rows.add(it) }
            }
        }
    }
    flush()
}
