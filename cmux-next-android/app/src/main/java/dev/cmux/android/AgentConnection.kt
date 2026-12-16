package dev.cmux.android

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.URI
import java.net.URLConnection
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

internal class AgentRefusal : IOException("The Mac refused the request.")

internal class AgentAdoptRefused : IOException()

/** JSON-RPC on the already authenticated link. No independent websocket or login. */
internal class AgentRpc(
    private val readFrame: suspend () -> ByteArray?,
    private val sendFrame: suspend (ByteArray) -> Unit,
) {
    constructor(channel: MacChannel) : this(channel::recv, channel::send)
    private var requestId = 0

    var personInstance: String? = null
        private set

    var capabilities: Set<String> = emptySet()
        private set

    suspend fun initialize() {
        val response = request(
            "initialize",
            JSONObject().put("protocolVersion", 1)
                .put("clientInfo", JSONObject().put("name", "cmux-android").put("version", "1"))
                .put("clientCapabilities", JSONObject()),
        )
        val metadata = response.optJSONObject("_meta")?.optJSONObject("acpmux")
        personInstance = metadata?.text("personInstance")
        val advertised = metadata?.optJSONArray("capabilities") ?: JSONArray()
        capabilities = (0 until advertised.length()).mapNotNull { advertised.opt(it) as? String }.toSet()
    }

    suspend fun notify(method: String, params: JSONObject) {
        sendFrame(
            JSONObject().put("jsonrpc", "2.0").put("method", method)
                .put("params", params).toString().toByteArray(),
        )
    }

    suspend fun request(
        method: String,
        params: JSONObject,
        beforeReply: (JSONObject) -> Unit = {},
    ): JSONObject {
        val timeout = when (method) {
            "session/prompt" -> 24L * 60 * 60 * 1000
            "session/new" -> 90_000L
            "session/fork", "acp.session.fork" -> 60_000L
            else -> 30_000L
        }
        val id = ++requestId
        return withTimeoutOrNull(timeout) {
            val packetBytes = JSONObject().put("jsonrpc", "2.0").put("id", id).put("method", method)
                .put("params", params).toString().toByteArray()
            try {
                sendFrame(packetBytes)
            } finally {
                if (method == "_acpmux/secret_submit") {
                    packetBytes.fill(0)
                    params.remove("value")
                }
            }
            var answer: JSONObject? = null
            while (answer == null) {
                val packet = if (method == "_acpmux/attachment") read(agentPhotoPacketLimit) else read()
                if (packet.optInt("id", -1) == id && !packet.has("method")) {
                    if (packet.has("error") || !packet.has("result")) {
                        // Error bodies can contain arbitrary Mac output. Do not log or display one.
                        if (method == "session/new" && packet.optJSONObject("error")?.optJSONObject("data")
                                ?.text("reason") == "remote.adopt_refused") throw AgentAdoptRefused()
                        throw AgentRefusal()
                    }
                    answer = packet.optJSONObject("result") ?: JSONObject()
                } else if (packet.has("method")) {
                    beforeReply(packet)
                }
            }
            answer
        } ?: throw IOException("The Mac didn't respond.")
    }

    // No compression was advertised. Messages larger than one frame arrive in full-sized
    // chunks, possibly split inside a UTF-8 character. Decode only a complete JSON value.
    suspend fun read(): JSONObject = read(64 * 1024 * 1024)

    private suspend fun read(maxBytes: Int): JSONObject {
        val bytes = ByteArrayOutputStream()
        while (true) {
            currentCoroutineContext().ensureActive()
            val frame = readFrame() ?: throw IOException("Agent connection closed.")
            if (frame.isEmpty() || frame.size > maxBytes - bytes.size()) {
                throw IOException("Invalid agent message size.")
            }
            bytes.write(frame)
            if (frame.lastOrNull { it > 32 } == '}'.code.toByte()) {
                try {
                    return JSONObject(bytes.toString("UTF-8"))
                } catch (_: JSONException) {
                    // A full frame may end inside a nested object.
                }
            }
            if (frame.size < 16 * 1024) throw IOException("Incomplete agent message.")
        }
    }
}

internal suspend fun <T> LiveSession.withAgent(
    target: String?,
    block: suspend (AgentRpc) -> T,
): T = withContext(Dispatchers.IO) {
    val pinned = target?.takeIf(String::isNotBlank) ?: throw IOException("Choose a Mac.")
    val channel = channel("acpmux", JSONObject(), "chat", pinned)
    try {
        val rpc = AgentRpc(channel)
        rpc.initialize()
        block(rpc)
    } finally {
        withContext(NonCancellable) {
            withTimeoutOrNull(2_000) {
                try { channel.close() } catch (_: Exception) { /* Already disconnected. */ }
            }
        }
    }
}

internal suspend fun LiveSession.agentRequest(
    method: String,
    params: JSONObject = JSONObject(),
    macId: String? = null,
): JSONObject = withAgent(macId ?: this.macId.value) { it.request(method, params) }

internal suspend fun LiveSession.agentStop(sessionId: String, macId: String) {
    withAgent(macId) { it.notify("session/cancel", JSONObject().put("sessionId", sessionId)) }
}

/** The caller retains the prompt id when delivery is uncertain. The server deduplicates it. */
internal suspend fun LiveSession.agentPrompt(
    sessionId: String,
    macId: String,
    text: String,
    promptId: String,
    steer: Boolean = false,
    uploaded: List<String> = emptyList(),
) {
    require(sessionId.isNotBlank() && promptId.isNotBlank())
    val blocks = JSONArray()
    if (text.isNotBlank()) blocks.put(JSONObject().put("type", "text").put("text", text))
    for (path in uploaded) {
        require(path.startsWith("/") && '\u0000' !in path)
        val name = path.substringAfterLast('/')
        blocks.put(
            JSONObject().put("type", "resource_link")
                .put("uri", URI("file", "", path, null).toASCIIString())
                .put("name", name)
                .put("mimeType", URLConnection.guessContentTypeFromName(name) ?: "application/octet-stream"),
        )
    }
    require(blocks.length() > 0)
    val meta = JSONObject().put("promptId", promptId).put("steer", steer).put("resend", false)
    agentRequest(
        "session/prompt",
        JSONObject().put("sessionId", sessionId).put("prompt", blocks)
            .put("_meta", JSONObject().put("acpmux", meta)),
        macId,
    )
}

internal suspend fun LiveSession.agentTranscript(
    sessionId: String,
    macId: String,
    controls: AgentControls,
    receive: (AgentHistory, JSONObject?) -> Unit,
) {
    require(sessionId.isNotBlank())
    controls.start(sessionId)
    withAgent(macId) { rpc ->
        val held = mutableListOf<JSONObject>()
        val params = agentPageRequest(sessionId, elevation = AgentElevation.capability in rpc.capabilities)
        val result = rpc.request("_acpmux/attach", params) { early ->
            if (held.size >= 256) throw IOException("Too many events during attach.")
            held.add(early)
        }
        val page = AgentPage.read(result, sessionId)
        val history = AgentHistory(sessionId, page,
            canMarkSeen = rpc.capabilities.isEmpty() || "read-through-v1" in rpc.capabilities)
        val detail = result.optJSONObject("session")
        if (detail != null) history.attached(detail)
        page.events.forEach(controls::accept)
        controls.attached(result)
        fun accept(notification: JSONObject): Boolean {
            val params = notification.optJSONObject("params") ?: return false
            return when (notification.optString("method")) {
                "_acpmux/event" -> history.append(params).also { if (it) controls.accept(params) }
                "_acpmux/lagged" -> {
                    if (params.optLong("dropped") > 0 || params.text("reason") != "list_changed") {
                        throw IOException("Chat needs to reconnect.")
                    }
                    false
                }
                else -> false
            }
        }
        held.forEach { accept(it) }
        // Ownership passes to the UI after replay. Live updates and prepends then run serially.
        withContext(Dispatchers.Main.immediate) { receive(history, detail) }
        while (true) {
            val message = rpc.read()
            withContext(Dispatchers.Main.immediate) {
                if (accept(message)) receive(history, null)
            }
        }
    }
}

internal suspend fun LiveSession.agentSettings(sessionId: String, macId: String, config: AgentConfig) {
    fun base() = JSONObject().put("sessionId", sessionId)
    if (config.model.isNotBlank()) agentRequest("session/set_model", base().put("modelId", config.model), macId)
    if (config.mode.isNotBlank()) agentRequest("session/set_mode", base().put("modeId", config.mode), macId)
    val picks = config.options.toMutableMap()
    if (config.effort.isNotBlank()) picks[config.effortOptionId] = config.effort
    for ((key, value) in picks) {
        agentRequest("session/set_config_option", base().put("configId", key).put("value", value), macId)
    }
}
