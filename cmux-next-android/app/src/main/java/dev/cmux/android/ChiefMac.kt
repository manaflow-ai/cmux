package dev.cmux.android

import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import org.json.JSONObject

internal class ChiefRefusal : Exception()

/** The scoped Chief channel also carries v2 engine controls. Use the same
 * request multiplexer as the workspace daemon, on the open chat lane. */
internal class ChiefMac {
    private var daemon: LiveDaemon? = null

    suspend fun run(
        live: LiveSession, mac: String,
        ready: suspend () -> Unit, event: suspend (JSONObject) -> Unit,
    ) = coroutineScope {
        // No deflate offer. The host sends newline-delimited JSON.
        val connection = live.channel("chief", lane = "chat", macId = mac)
        val current = LiveDaemon(LiveLines(connection))
        daemon = current
        val changes = Channel<JSONObject>(capacity = 256)
        val receiver = launch(Dispatchers.Default) {
            current.listen { line ->
                if (!changes.trySend(line).isSuccess) throw IOException("Chief must resync")
            }
        }
        try {
            ready()
            for (line in changes) event(line)
        } finally {
            daemon = null
            changes.close()
            receiver.cancel()
            withContext(NonCancellable) { withTimeoutOrNull(2000) { connection.close() } }
        }
    }

    private suspend fun invoke(request: suspend (LiveDaemon) -> JSONObject): JSONObject {
        try {
            return request(daemon ?: throw IOException())
        } catch (error: LiveError) {
            if (error.code in setOf("closed", "offline", "reply_timeout", "write_timeout")) throw error
            throw ChiefRefusal()
        }
    }

    suspend fun request(method: String, params: JSONObject = JSONObject()) =
        invoke { it.request(method, params) }

    suspend fun control(method: String, params: JSONObject = JSONObject(), changes: Boolean = false) =
        invoke {
            val result = it.resource(method, params, if (changes) UUID.randomUUID().toString() else null)
            if (changes) result.getJSONObject("value") else result
        }
}
