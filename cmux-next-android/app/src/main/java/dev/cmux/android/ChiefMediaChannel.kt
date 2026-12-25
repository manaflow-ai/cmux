package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject

/** An attachment upload belongs to the exact connection that accepted
 * begin. A reconnect must restart it, never send later pieces on a new lane. */
internal class ChiefMediaChannel(private val live: LiveSession, private val macId: String?) {
    private val gate = Mutex()
    private var enabled = false
    private var active: Lane? = null

    private class Lane(val channel: MacChannel) {
        val client = LiveDaemon(LiveLines(channel))
        val uploads = mutableSetOf<String>()
        val reader = CoroutineScope(Dispatchers.IO).launch {
            try {
                client.listen { /* attachment requests have no subscription */ }
            } catch (_: Exception) {
                // LiveDaemon.listen has already failed each pending request.
            } finally {
                withContext(NonCancellable) { runCatching { channel.close() } }
            }
        }

        suspend fun close() {
            reader.cancel()
            runCatching { channel.close() }
        }
    }

    suspend fun enable() = gate.withLock { enabled = true }

    suspend fun close() = withContext(NonCancellable) {
        val previous = gate.withLock {
            enabled = false
            active.also { active = null }
        }
        previous?.close()
        Unit
    }

    suspend fun request(method: String, args: JSONObject): JSONObject = withContext(Dispatchers.IO) {
        val op = if (method == "conversation-attachment-upload") args.getString("op") else null
        require(op != null || method == "conversation-attachment-read")
        val upload = if (op != null && op != "begin") args.getString("upload") else null
        val lane = gate.withLock {
            if (!enabled || macId == null || live.macId.value != macId) throw LiveError("closed")
            val current = active?.takeIf { it.reader.isActive }
            if (upload != null && (current == null || upload !in current.uploads)) throw LiveError("closed")
            // The Rust body lane falls back to the main stream on older peers.
            current ?: Lane(live.channel("chief", lane = "body", macId = macId)).also { active = it }
        }
        try {
            val result = lane.client.request(method, args)
            gate.withLock {
                if (active !== lane || live.macId.value != macId) throw LiveError("closed")
                if (op == "begin") result.text("upload")?.let { lane.uploads.add(it) }
                if (upload != null && (op == "commit" || op == "cancel")) lane.uploads.remove(upload)
            }
            result
        } catch (failure: IOException) {
            if (failure is LiveError && failure.code !in setOf("closed", "offline", "reply_timeout", "write_timeout")) {
                throw ChiefRefusal()
            }
            withContext(NonCancellable) {
                gate.withLock { if (active === lane) active = null }
                lane.close()
            }
            throw failure
        }
    }
}
