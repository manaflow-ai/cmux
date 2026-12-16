package dev.cmux.android

import android.os.SystemClock
import androidx.compose.runtime.*
import kotlinx.coroutines.CancellationException
import org.json.JSONArray
import org.json.JSONObject

internal enum class CallStage { READY, CONNECTING, LIVE, ENDED }

internal data class CallCaption(val who: String, val text: String)

internal class ChiefCallSession(
    private val scene: String,
    private val chief: ChiefSession,
    private val live: LiveSession,
    private val feed: FeedContext?,
    private val identity: IdentityService,
    private val title: String,
    val model: String,
    private val voice: String,
) {
    val demo = chief.demo
    var stage by mutableStateOf(if (demo) CallStage.LIVE else CallStage.READY)
    var failure by mutableStateOf<ChiefCallFailure?>(null)
    var muted by mutableStateOf(demo && scene == "chief-call-muted")
    var speaker by mutableStateOf(false)
    var listening by mutableStateOf(demo && scene == "chief-call-listening")
    var speaking by mutableStateOf(demo && scene == "chief-call-speaking")
    var thinking by mutableStateOf(demo && scene == "chief-call-thinking")
    var started by mutableLongStateOf(if (demo) SystemClock.elapsedRealtime() else 0L)
    var stopped by mutableLongStateOf(0L)
    var pending by mutableStateOf<Pair<String, String>?>(null)
    val captions = mutableStateListOf<CallCaption>()
    private var target: ChiefCallTarget? = null
    private var generation = 0
    private var transport: ChiefCallTransport? = null
    private var fallback = false
    var partial by mutableStateOf("")
    var partialUser by mutableStateOf("")
    private val used = mutableSetOf<String>()
    private var highWater: Long? = null
    private var waiting = false
    private var generating = false
    private val current get() = ChiefCallTarget(live.teamId.value, live.macId.value, chief.conversationId)
    val status get() = when {
        failure != null -> "Call failed"
        stage == CallStage.READY -> "Ready to call"
        stage == CallStage.CONNECTING -> "Connecting…"
        stage == CallStage.ENDED -> "Call ended"
        listening -> "Listening…"
        speaking -> "Speaking"
        thinking -> "Thinking…"
        muted -> "Muted"
        else -> "Go ahead"
    }

    init {
        if (demo) {
            when (scene) {
                "chief-call-key" -> end(ChiefCallFailure.KEY)
                "chief-call-denied" -> end(ChiefCallFailure.MICROPHONE)
                "chief-call-model" -> end(ChiefCallFailure.MODEL)
                "chief-call-limit" -> end(ChiefCallFailure.LIMIT)
                "chief-call-changed" -> end(ChiefCallFailure.CHANGED)
                "chief-call-ready" -> { stage = CallStage.READY; started = 0L }
                "chief-call-error", "chief-call-failure" -> end(ChiefCallFailure.CONNECTION)
                "chief-call-ended" -> end()
                "chief-call-connecting" -> { stage = CallStage.CONNECTING; started = 0L }
                else -> if (scene != "chief-call-empty") {
                    captions.add(CallCaption("You", "Anything waiting on me?"))
                    captions.add(CallCaption("", "Checked what needs you"))
                    captions.add(CallCaption("Chief", "Claude in cmux is waiting for your answer about the default transport."))
                }
            }
        }
    }

    fun end(reason: ChiefCallFailure? = null) {
        generation++
        stage = CallStage.ENDED
        failure = reason
        stopped = SystemClock.elapsedRealtime()
        speaking = false
        thinking = false
        listening = false
        pending = null
        transport?.close()
        transport = null
    }

    suspend fun connect() {
        if (stage != CallStage.READY) return
        if (demo) {
            started = SystemClock.elapsedRealtime()
            stage = CallStage.LIVE
            return
        }
        if (!BuildConfig.DEBUG) return end(ChiefCallFailure.UNAVAILABLE)
        stage = CallStage.CONNECTING
        val run = ++generation
        val requested = current
        try {
            // A non-Chief conversation must never become context just because its
            // chat opened the same action menu. Validate the owner and participants.
            if (chief.canSend && chief.macId == requested.mac && requested.accepts(current)) {
                val summaries = chief.client.request("conversation-list").optJSONArray("conversations")
                if (!chiefCallEligible(requested.conversation, summaries)) return end(ChiefCallFailure.CHANGED)
                if (run != generation || !requested.accepts(current)) return end(ChiefCallFailure.CHANGED)
                target = requested
                highWater = chief.rows.mapNotNull { it.seq }.maxOrNull() ?: 0L
            }
            val owner = identity.session()
            val key = identity.chiefCallKey() ?: return end(ChiefCallFailure.KEY)
            if (run != generation) return
            if (owner.getString("sessionId") != identity.session().getString("sessionId")) {
                return end(ChiefCallFailure.CHANGED)
            }
            if (run != generation) return
            transport = ChiefCallTransport(
                identity.app,
                { message -> if (run == generation) event(message) },
                { if (run == generation) end(ChiefCallFailure.CONNECTION) },
            )
            val session = chiefVoiceConfiguration(voice, fallback, title).getJSONObject("session")
            transport?.connect(key, model, owner.getString("id"), session)
        } catch (e: CancellationException) {
            throw e
        } catch (error: ChiefCallTransportError) {
            if (run == generation) end(chiefCallFailure(error.code))
        } catch (_: Exception) {
            if (run == generation) end(ChiefCallFailure.CONNECTION)
        }
    }

    fun mute() {
        muted = !muted
        if (muted) listening = false
        transport?.mute(muted)
    }

    fun switchSpeaker() {
        if (demo || transport?.speaker(!speaker) == true) speaker = !speaker
        else captions.add(CallCaption("", "Audio output couldn’t be changed."))
    }

    fun interrupt() {
        if (generating) send(JSONObject().put("type", "response.cancel"))
        transport?.interrupt()
        speaking = false
        thinking = false
    }

    private fun send(message: JSONObject): Boolean {
        if (demo) return true
        if (transport?.send(message) == true) return true
        end(ChiefCallFailure.CONNECTION)
        return false
    }

    private fun respond() {
        if (generating) waiting = true else send(JSONObject().put("type", "response.create"))
    }

    fun type(text: String): Boolean {
        if (stage != CallStage.LIVE || text.isBlank()) return false
        if (speaking) interrupt()
        if (!send(chiefVoiceMessage(text))) return false
        captions.add(CallCaption("You", text))
        if (!demo) respond()
        return true
    }

    fun chiefReplies() {
        val watermark = highWater ?: return
        if (stage != CallStage.LIVE || target?.accepts(current) != true || !chief.agreed) return
        for (row in chief.rows) {
            val seq = row.seq ?: continue
            if (seq <= watermark) continue
            highWater = maxOf(highWater ?: 0L, seq)
            if (!row.mine && row.body.isNotBlank()) {
                if (!send(chiefVoiceMessage("Chief replied: " + row.body.take(2000), true))) return
                respond()
            }
        }
    }

    private fun event(message: JSONObject) {
        when (message.optString("type")) {
            // The WebRTC SDP exchange sends this configuration before the data channel opens.
            "session.created" -> Unit
            "session.updated" -> {
                if (stage == CallStage.CONNECTING) {
                    stage = CallStage.LIVE
                    started = SystemClock.elapsedRealtime()
                }
            }
            "input_audio_buffer.speech_started" -> { listening = true; speaking = false }
            "input_audio_buffer.speech_stopped" -> { listening = false; thinking = true }
            "conversation.item.input_audio_transcription.delta" ->
                partialUser += message.optString("delta")
            "conversation.item.input_audio_transcription.completed" -> {
                val text = message.text("transcript") ?: partialUser
                if (text.isNotBlank()) captions.add(CallCaption("You", text))
                partialUser = ""
            }
            "conversation.item.input_audio_transcription.failed" -> {
                partialUser = ""
                if (!fallback) {
                    fallback = true
                    send(chiefVoiceConfiguration(voice, true, title))
                }
            }
            "output_audio_buffer.started" -> speaking = true
            "output_audio_buffer.stopped", "output_audio_buffer.cleared" -> speaking = false
            "response.created" -> { thinking = true; generating = true }
            "response.output_audio_transcript.delta", "response.output_text.delta" -> {
                thinking = false
                partial += message.optString("delta")
            }
            "response.output_audio_transcript.done", "response.output_text.done" -> {
                val text = message.text("transcript") ?: message.text("text") ?: partial
                if (text.isNotBlank()) captions.add(CallCaption("Chief", text))
                partial = ""
            }
            "response.done" -> {
                thinking = false
                partial = ""
                val response = message.optJSONObject("response")
                if (response?.text("status") == "failed") {
                    val error = response.optJSONObject("status_details")?.optJSONObject("error")
                    return end(chiefCallFailure(error?.optString("code").orEmpty()))
                }
                // Only final, successful responses dispatch tools. A cancelled
                // turn may already have emitted all tool arguments.
                chiefVoiceCompletedTools(response).forEach(::tool)
                generating = false
                if (waiting && stage == CallStage.LIVE && pending == null) { waiting = false; respond() }
            }
            "error" -> {
                val error = message.optJSONObject("error")
                val code = error?.optString("code").orEmpty()
                when {
                    code == "response_cancel_not_active" -> Unit
                    code == "conversation_already_has_active_response" -> waiting = true
                    !fallback && stage == CallStage.CONNECTING &&
                        error?.optString("param")?.contains("transcription") == true -> {
                        fallback = true
                        send(chiefVoiceConfiguration(voice, true, title))
                    }
                    else -> end(chiefCallFailure(code))
                }
            }
        }
    }

    private fun result(id: String, body: JSONObject) {
        if (send(chiefVoiceToolResult(id, body))) respond()
    }

    fun confirm(allow: Boolean) {
        val (id, text) = pending ?: return
        pending = null
        val accepted = allow && target?.accepts(current) == true && chief.canSend && chief.agreed &&
            chief.send(ChiefDraft(text, null, null))
        if (accepted) captions.add(CallCaption("", "Sending to Chief: $text"))
        waiting = false
        result(id, JSONObject().put("status", if (accepted) "sending" else "not_sent"))
    }

    private fun tool(message: JSONObject) {
        val id = message.text("call_id") ?: return
        if (!used.add(id) || stage != CallStage.LIVE) return
        val name = message.text("name")
        if (name == "end_call") return end()
        if (target?.accepts(current) != true || !chief.canSend || !chief.agreed) {
            return result(id, JSONObject().put("error", "chief_closed"))
        }
        val args = runCatching { JSONObject(message.optString("arguments")) }.getOrNull()
            ?: return result(id, JSONObject().put("error", "invalid_arguments"))
        when (name) {
            "send_to_chief" -> {
                val text = (args.opt("message") as? String)?.trim().orEmpty()
                if (text.isEmpty() || pending != null || !chief.agreed) {
                    result(id, JSONObject().put("status", "not_sent"))
                } else pending = id to text
            }
            "read_chief_messages" -> {
                captions.add(CallCaption("", "Read the Chief chat"))
                result(id, JSONObject().put("messages", chiefVoiceHistory(chief.rows, args.optInt("count", 8))))
            }
            "list_workspaces" -> {
                val rows = live.workspaces.value.filter { it.text("macId") == target?.mac }.mapNotNull { it.text("title") }
                captions.add(CallCaption("", "Checked workspaces"))
                result(id, JSONObject().put("workspaces", JSONArray(rows.take(40))).put("total", rows.size))
            }
            "list_needs_attention" -> {
                val posts = feed?.model?.posts ?: return result(id, JSONObject().put("error", "feed_unavailable"))
                val rows = posts.filter { it.sourceMac == target?.mac && it.needsYou }.map {
                    listOfNotNull(it.workspace, it.name, it.label).joinToString(" · ")
                }
                captions.add(CallCaption("", "Checked what needs you"))
                result(id, JSONObject().put("items", JSONArray(rows.take(20))).put("total", rows.size))
            }
            else -> result(id, JSONObject().put("error", "unknown_tool"))
        }
    }
}
