package dev.cmux.android

import java.io.IOException
import java.net.URI
import java.net.URLConnection
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

internal fun agentRefusalMessage(reason: String?, fallback: String? = null): String = when (reason) {
    "source_busy" -> "Wait for the agent to finish (no turn running, nothing queued or waiting) before continuing elsewhere."
    "checkpoint_required" -> "Save a repository checkpoint first."
    "permission.person_required" -> "Confirm this on your Mac to continue."
    else -> fallback?.takeIf { it.isNotBlank() } ?: "The Mac refused the request."
}

internal class AgentRefusal(
    val reason: String? = null,
    detail: String? = null,
) : IOException(agentRefusalMessage(reason, detail))
internal class AgentAdoptRefused : IOException()

/** A logical caller. Only transcript and list followers allocate a notification queue. */
internal class AgentRpc(private val hub: AgentHub) : AutoCloseable {
    private var view: AgentNotificationView? = null
    val personInstance get() = hub.personInstance
    val capabilities get() = hub.capabilities
    suspend fun initialize() = hub.initialize()
    suspend fun notify(method: String, params: JSONObject) = hub.notify(method, params)
    suspend fun request(method: String, params: JSONObject): JSONObject {
        if (method == "_acpmux/watch" && view == null) view = hub.view()
        return hub.request(method, params)
    }

    suspend fun read(): JSONObject = hub.read(view ?: hub.view().also { view = it })

    suspend fun openSession(sessionId: String) {
        check(view == null)
        view = hub.view().also { it.filterSession(sessionId) }
        hub.openSession(sessionId)
    }

    suspend fun closeSession(sessionId: String) = hub.closeSession(sessionId)
    override fun close() { view?.close() }
}

internal suspend fun <T> LiveSession.withAgent(
    target: String?,
    block: suspend (AgentRpc) -> T,
): T = withContext(Dispatchers.IO) {
    val pinned = target?.takeIf(String::isNotBlank) ?: throw IOException("Choose a Mac.")
    val hub = agentHub(pinned)
    val rpc = AgentRpc(hub)
    try {
        rpc.initialize()
        block(rpc)
    } finally {
        withContext(NonCancellable) { rpc.close() }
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
    journal: AgentEventJournal? = null,
    receive: (AgentHistory, JSONObject?) -> Unit,
) {
    require(sessionId.isNotBlank())
    controls.start(sessionId)
    withAgent(macId) { rpc ->
        rpc.openSession(sessionId)
        try {
            val elevation = AgentElevation.capability in rpc.capabilities
            val result = rpc.request("_acpmux/attach", agentPageRequest(sessionId, elevation = elevation))
            val page = AgentPage.read(result, sessionId)
            val history = AgentHistory(sessionId, page,
                canMarkSeen = rpc.capabilities.isEmpty() || "read-through-v1" in rpc.capabilities)
            val detail = result.optJSONObject("session")
            if (detail != null) history.attached(detail)
            if (journal != null) page.events.forEach(journal::record)
            page.events.forEach(controls::accept)
            controls.attached(result)
            withContext(Dispatchers.Main.immediate) { receive(history, detail) }
            while (true) {
                val message = rpc.read()
                val params = message.optJSONObject("params") ?: continue
                when (message.optString("method")) {
                    "_acpmux/event" -> {
                        journal?.record(params)
                        withContext(Dispatchers.Main.immediate) {
                            if (history.append(params)) {
                                controls.accept(params)
                                receive(history, null)
                            }
                        }
                    }
                    "_acpmux/lagged" -> {
                        if (params.optLong("dropped") == 0L && params.text("reason") == "list_changed") continue
                        refillAgentHistory(sessionId, history.cursor, elevation,
                            request = rpc::request,
                            accept = { events ->
                                if (journal != null) events.forEach(journal::record)
                                withContext(Dispatchers.Main.immediate) {
                                    for (event in events) if (history.append(event)) controls.accept(event)
                                    receive(history, null)
                                }
                            },
                        )
                    }
                }
            }
        } finally {
            withContext(NonCancellable) { runCatching { rpc.closeSession(sessionId) } }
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

/** Catch up the moved stream before consuming any newer notification. Forward pages
 * omit beforeSeq, which would ask for the tail and skip the beginning of a gap. */
internal suspend fun refillAgentHistory(
    sessionId: String,
    after: Long,
    elevation: Boolean,
    request: suspend (String, JSONObject) -> JSONObject,
    accept: suspend (List<JSONObject>) -> Unit,
) {
    var cursor = after.coerceAtLeast(0)
    var attach = true
    while (true) {
        currentCoroutineContext().ensureActive()
        val params = agentPageRequest(sessionId, elevation = elevation)
        params.put("afterSeq", cursor)
        params.remove("joinChunks")
        if (!attach) params.remove("eventStream")
        val reply = request(if (attach) "_acpmux/attach" else "_acpmux/events", params)
        attach = false
        val events = reply.optJSONArray("events") ?: throw IOException("Missing chat history.")
        val page = buildList {
            for (i in 0 until events.length()) {
                val event = events.optJSONObject(i) ?: throw IOException("Invalid chat history.")
                val next = event.optLong("seq", -1)
                if (event.optString("sessionId", sessionId) != sessionId || next <= cursor) {
                    throw IOException("History did not advance.")
                }
                cursor = next
                add(event)
            }
        }
        if (page.isNotEmpty()) accept(page)
        if (!reply.optBoolean("hasMore")) return
        if (page.isEmpty()) throw IOException("History did not advance.")
    }
}
