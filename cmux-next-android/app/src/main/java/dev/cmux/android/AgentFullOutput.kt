package dev.cmux.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject

/** The Mac's marker for an output cut from an _acpmux/events page. */
internal data class AgentToolOutputCut(val bytes: Long, val seq: Long)

private const val fullOutputMaxBytes = 31 * 1024 * 1024

/** Reads one whole tool record without widening the authenticated chat or session scope. */
internal class AgentFullOutputReader(
    private val session: String,
    private val mac: String,
    private val current: (AgentRow) -> Boolean,
    private val request: suspend (String, JSONObject, String) -> JSONObject,
) {
    private val pendingLock = Mutex()
    private val pending = mutableMapOf<Pair<Long, String>, Deferred<AgentRow?>>()

    suspend fun read(row: AgentRow): AgentRow? {
        val cut = row.outputCut ?: return row
        if (session.isBlank() || mac.isBlank() || cut.seq <= 0L || cut.bytes <= 0L ||
            cut.bytes > fullOutputMaxBytes.toLong() || row.kind != AgentRowKind.TOOL ||
            row.toolCallId.isNullOrBlank() || !current(row)
        ) return null
        return coroutineScope {
            currentCoroutineContext().ensureActive()
            val key = cut.seq to row.toolCallId
            val task = pendingLock.withLock {
                pending[key] ?: async(start = CoroutineStart.LAZY) {
                    try {
                        fetch(row, cut)
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        // A refused read must keep the existing preview and offer retry.
                        null
                    }
                }.also { pending[key] = it }
            }
            try {
                val full = task.await()
                if (full == null || !current(row)) null else row.copy(
                    detail = full.detail, outputCut = null,
                    toolImages = full.toolImages.ifEmpty { row.toolImages },
                    toolCommand = full.toolCommand ?: row.toolCommand,
                )
            } finally {
                withContext(NonCancellable) {
                    pendingLock.withLock { if (pending[key] === task) pending.remove(key) }
                }
            }
        }
    }

    private suspend fun fetch(row: AgentRow, cut: AgentToolOutputCut): AgentRow? {
        if (!current(row)) return null
        val params = JSONObject().put("sessionId", session)
            .put("afterSeq", cut.seq - 1L).put("limit", 1)
        val result = request("_acpmux/events", params, mac)
        currentCoroutineContext().ensureActive()
        val events = result.optJSONArray("events") ?: return null
        if (events.length() != 1) return null
        val record = events.optJSONObject(0) ?: return null
        if (record.optLong("seq", -1L) != cut.seq ||
            record.optString("sessionId", "") != session || record.optString("dir") != "in"
        ) return null
        val message = record.optJSONObject("msg") ?: return null
        val update = message.optJSONObject("params")?.optJSONObject("update")
            ?: message.optJSONObject("update") ?: return null
        val kind = update.optString("sessionUpdate")
        if (kind !in setOf("tool_call", "tool_call_update") ||
            update.optString("toolCallId") != row.toolCallId
        ) return null
        val records = AgentRecords()
        if (kind == "tool_call_update") {
            val seed = JSONObject().put("dir", "in").put("sessionId", session).put("seq", cut.seq - 1L)
                .put("msg", JSONObject().put("params", JSONObject().put("update", JSONObject()
                    .put("sessionUpdate", "tool_call").put("toolCallId", row.toolCallId)
                    .put("title", row.text).put("kind", "execute"))))
            records.append(seed)
        }
        // The response is private to this projection. A nested tool has no
        // parent row here, so render only its own update, preserving the
        // original parent, child and row identifiers in the caller.
        update.optJSONObject("_meta")?.optJSONObject("acpmux")?.remove("subagent")
        records.append(record)
        return records.rows.firstOrNull { it.toolCallId == row.toolCallId && it.kind == AgentRowKind.TOOL }
            ?.takeIf { it.outputCut == null && current(row) }
    }
}
