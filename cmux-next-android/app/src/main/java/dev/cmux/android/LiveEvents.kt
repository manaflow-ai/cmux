package dev.cmux.android

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.PersonalRowsFollower
import uniffi.cmux_mobile_link_ffi.PersonalRowsStep
import uniffi.cmux_mobile_link_ffi.SidebarDocFollower
import uniffi.cmux_mobile_link_ffi.SidebarDocStep
import uniffi.cmux_mobile_link_ffi.personalRowsFollower
import uniffi.cmux_mobile_link_ffi.sidebarDocFollower

/** A single reader must keep accepting RPC replies while the list is being read. Collapse
 * ordinary tree events to one cursor refresh. Preserve the order of revision-bearing events,
 * falling back to fresh snapshots if their queue fills. */
internal class LiveEvents {
    class Batch(
        var reread: Boolean = false,
        var tree: Boolean = false,
        val changes: MutableList<JSONObject> = mutableListOf(),
    ) {
        var completion: CompletableDeferred<Unit>? = null
    }

    private val wake = Channel<Unit>(Channel.CONFLATED)
    private var batch = Batch(reread = true, tree = true)
    private var active: Batch? = null
    private var ended = false

    /** A pull joins an unfinished read. A mutation needs the next read to start after it.
     * All requests for that next read share a single completion. */
    @Synchronized
    fun request(joining: Boolean): Deferred<Unit> {
        if (ended) return CompletableDeferred(Unit)
        val target = if (joining) active ?: batch else batch
        val completion = target.completion ?: CompletableDeferred<Unit>().also { target.completion = it }
        if (target === batch) {
            target.tree = true
            if (!joining) target.reread = true
            wake.trySend(Unit)
        }
        return completion
    }

    @Synchronized
    fun finish(done: Batch) {
        if (active === done) active = null
        done.completion?.complete(Unit)
    }

    @Synchronized
    fun close() {
        ended = true
        active?.completion?.complete(Unit)
        batch.completion?.complete(Unit)
        wake.close()
    }

    @Synchronized
    fun add(line: JSONObject) {
        when (line.text("event")) {
            "agent-changed", "sidebar-doc-changed", "personal-changed" -> {
                if (batch.changes.size >= 256) {
                    batch.changes.clear()
                    batch.reread = true
                    batch.tree = true
                }
                batch.changes.add(line)
            }
            "surface-output", "mac-starting" -> return
            else -> batch.tree = true
        }
        wake.trySend(Unit)
    }

    suspend fun await() = wake.receive()

    @Synchronized
    fun drain(): Batch {
        wake.tryReceive()
        return batch.also { started ->
            if (started.tree) active = started
            batch = Batch()
        }
    }
}

internal const val WORKSPACE_PULL_WAIT_MS = 2_000L

/** Ask every Mac before waiting. The timeout only ends the gesture. Each independent
 * subscriber still publishes its answer, even if the Mac responds after the pull ends. */
internal suspend fun pullWorkspaceMacs(macs: Collection<LiveEvents>, waitMs: Long = WORKSPACE_PULL_WAIT_MS) {
    val requests = macs.map { it.request(joining = true) }
    withTimeoutOrNull(waitMs) { requests.awaitAll() }
}

internal fun replaceLiveWorkspaceRows(
    order: List<IdentityMac>, all: List<JSONObject>, mac: String, updated: List<JSONObject>,
): List<JSONObject> {
    val held = all.groupBy { it.text("macId") }
    return order.flatMap { device ->
        if (device.id == mac) updated else held[device.id].orEmpty()
    }
}

/** Per-daemon agent reports, keyed by surface within a single run. Raw workspace snapshots
 * remain immutable once published, including those currently displayed by another coroutine. */
internal class LiveAgents {
    private val agents = mutableMapOf<Long, JSONObject>()
    private var source = emptyList<JSONObject>()
    private val bySurface = mutableMapOf<Long, MutableList<JSONObject>>()
    private val projected = mutableMapOf<JSONObject, JSONObject>()

    fun reset(reply: JSONObject) {
        agents.clear()
        projected.clear()
        reply.optJSONArray("agents")?.objects { update(it) }
    }

    fun update(event: JSONObject) {
        val surface = (event.opt("surface") as? Number)?.toLong() ?: return
        agents[surface] = event
        bySurface[surface]?.forEach { projected.remove(it) }
    }

    fun decorate(rows: List<JSONObject>): List<JSONObject> {
        if (source !== rows) {
            source = rows
            projected.keys.retainAll(rows.toSet())
            bySurface.clear()
            for (row in rows) row.tabs { tab ->
                val id = (tab.opt("surface") as? Number)?.toLong() ?: return@tabs
                bySurface.getOrPut(id) { mutableListOf() }.add(row)
            }
        }
        if (agents.isEmpty()) return rows
        // An agent event changes only its own workspace. Reuse all untouched JSON so a
        // 1,000-workspace list does not serialize, reparse and redraw 1,000 rows per event.
        return rows.map { row -> projected.getOrPut(row) { annotate(row) } }
    }

    private fun annotate(row: JSONObject): JSONObject {
        var matches = false
        row.tabs { if (report(it) != null) matches = true }
        if (!matches) return row
        return JSONObject(row.toString()).also { copy ->
            copy.tabs { tab ->
                report(tab)?.let { agent ->
                    tab.put("agent_state", agent.text("state") ?: "unknown")
                    tab.put("agent_name", agent.text("agent"))
                    tab.put("updated_at_ms", agent.opt("updated_at_ms"))
                    agent.text("agent_session_id")?.let { tab.put("agent_session_id", it) }
                }
            }
        }
    }

    private fun report(tab: JSONObject): JSONObject? {
        if (tab.optBoolean("dead")) return null
        val surface = (tab.opt("surface") as? Number)?.toLong() ?: return null
        return agents[surface]
    }

    private fun JSONObject.tabs(block: (JSONObject) -> Unit) {
        optJSONArray("screens")?.objects { screen ->
            screen.optJSONArray("panes")?.objects { pane ->
                pane.optJSONArray("tabs")?.objects(block)
            }
        }
    }

    private inline fun JSONArray.objects(block: (JSONObject) -> Unit) {
        for (index in 0 until length()) optJSONObject(index)?.let(block)
    }
}

/** Kotlin owns I/O and follower lifetimes. The same Rust code as iOS decides whether each
 * change set is safe to apply, already held, or requires another authoritative read. */
internal class LiveArrangement(
    private val features: Set<String>,
    private val sidebar: (JSONObject?) -> Unit,
    private val layout: (JSONObject?) -> Unit,
    private val personal: (JSONObject) -> Unit,
) : AutoCloseable {
    private var doc: SidebarDocFollower? = null
    private var rows: PersonalRowsFollower? = null

    suspend fun update(batch: LiveEvents.Batch, daemon: LiveDaemon) {
        var readDoc = batch.reread || (batch.tree && doc == null)
        var readRows = batch.reread || (batch.tree && rows == null)
        for (line in batch.changes) {
            when (line.text("event")) {
                "sidebar-doc-changed" -> if (!readDoc) {
                    when (val step = doc?.apply(line.toString().toByteArray())) {
                        is SidebarDocStep.Applied -> sidebar(JSONObject(step.document.decodeToString()).getJSONObject("result"))
                        SidebarDocStep.Held -> Unit
                        SidebarDocStep.Reread, null -> readDoc = true
                    }
                }
                "personal-changed" -> if (!readRows) {
                    when (val step = rows?.apply(line.toString().toByteArray())) {
                        is PersonalRowsStep.Applied -> personal(JSONObject(step.reply.decodeToString()).getJSONObject("data"))
                        PersonalRowsStep.Held -> Unit
                        PersonalRowsStep.Reread, null -> readRows = true
                    }
                }
            }
        }
        if (readDoc) {
            doc?.close()
            doc = null
            // A document response supersedes the legacy layout. Clear both
            // before the read so a failed reply cannot decorate stale rows.
            sidebar(null)
            layout(null)
            // Older Macs can still show a workspace tree without an arrangement.
            val value = try { daemon.resource("sidebar.get") } catch (_: LiveError) { null }
            if (value != null && value.isSidebarDocument()) {
                sidebar(value)
                if ("sidebar-doc-deltas-v1" in features) {
                    doc = sidebarDocFollower(envelope("result", value))
                }
            } else {
                val legacy = try { daemon.resource("sidebar_layout.get") } catch (_: LiveError) { null }
                if (legacy?.isSidebarLayout() == true) layout(legacy)
            }
        }
        if (readRows) {
            rows?.close()
            rows = null
            val value = try { daemon.request("list-personal") } catch (_: LiveError) { null }
            if (value != null) {
                personal(value)
                if ("personal-deltas-v1" in features) {
                    rows = personalRowsFollower(envelope("data", value))
                }
            }
        }
    }

    private fun envelope(key: String, value: JSONObject) =
        JSONObject().put("ok", true).put(key, value).toString().toByteArray()

    override fun close() {
        doc?.close()
        rows?.close()
    }
}
