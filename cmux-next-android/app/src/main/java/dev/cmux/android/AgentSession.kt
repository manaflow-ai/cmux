package dev.cmux.android

import androidx.compose.runtime.*
import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.withContext
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject

/** One selected tab and Mac. Never redirect an in-flight send after a device switch. */
internal class AgentSession(
    private val live: LiveSession,
    private val identity: IdentityService,
    private val mac: String,
    private val workspace: String?,
    private val scope: CoroutineScope,
    initialId: String?,
    private var surface: Int? = null,
    private val pane: Long? = null,
) {
    val controls = AgentControls(live, mac, scope)
    private var history by mutableStateOf<AgentHistory?>(null)
    var trust by mutableStateOf<AgentFolderTrust?>(null)
        private set
    private var acceptedFolder: AgentFolderTrust? = null
    private val paging = Mutex()
    var through by mutableLongStateOf(-1L)
        private set
    var hasEarlier by mutableStateOf(false)
        private set
    var fetching by mutableStateOf(false)
        private set
    var cwd by mutableStateOf<String?>(null)
        private set
    var title by mutableStateOf("")
        private set
    var harnessSession by mutableStateOf<String?>(null)
        private set
    var elevation by mutableStateOf<AgentElevation?>(null)
        private set
    var responding by mutableStateOf(false)
        private set
    var commands by mutableStateOf(emptyMap<String, String>())
        private set
    var contextUsage by mutableStateOf<String?>(null)
        private set
    var settings by mutableStateOf<AgentConfig?>(null)
        private set
    var sessionId by mutableStateOf(initialId)
        private set
    var online by mutableStateOf(initialId == null)
        private set
    var loading by mutableStateOf(initialId != null)
        private set
    var busy by mutableStateOf(false)
        private set
    var error by mutableStateOf<String?>(null)
    var rows by mutableStateOf<List<AgentRow>>(emptyList())
        private set
    var retry by mutableIntStateOf(0)
        private set
    private var starting by mutableStateOf(false)
    private var firstMessage by mutableStateOf<AppTabFirstMessage?>(null)
    private var failed by mutableStateOf<Map<String, Attempt>>(emptyMap())
    private var pending by mutableStateOf<Map<String, Attempt>>(emptyMap())
    private var answering = mutableSetOf<String>()

    private data class Attempt(val id: String, val text: String, val paths: List<String>, val steer: Boolean)

    val transcript: List<AgentRow>
        get() = rows + listOfNotNull(firstMessage?.let {
            AgentRow(it.turnId, AgentRowKind.PROMPT, it.text, attachments = it.attachments.map { path -> path.substringAfterLast('/') })
        }) + pending.values.map {
            AgentRow("sending-${it.id}", AgentRowKind.PROMPT, it.text, attachments = it.paths.map { path -> path.substringAfterLast('/') })
        } + failed.values.map { AgentRow("failed-${it.id}", AgentRowKind.FAILED, it.text.ifBlank { "Attachment" }) }

    suspend fun follow() {
        val target = sessionId ?: return
        loading = rows.isEmpty()
        if (loading) restoreRecent(target)
        followLiveChannel(
            allowed = { mac == live.macId.value },
            onUnavailable = {
                online = false
                elevation = null
                loading = false
            },
        ) { ready ->
            live.agentTranscript(target, mac, controls) { attached, detail ->
                ready()
                if (detail != null) {
                    cwd = detail.text("cwd")
                    harnessSession = detail.text("agentSessionId")
                    title = detail.text("title") ?: detail.text("lastPrompt")?.take(200).orEmpty()
                    settings = AgentConfig(
                        harness = detail.text("harness").orEmpty(),
                        model = detail.optJSONObject("models")?.text("currentModelId").orEmpty(),
                        mode = detail.optJSONObject("modes")?.text("currentModeId").orEmpty(),
                    )
                }
                history = attached
                through = attached.through
                commands = attached.commands
                elevation = attached.elevation
                contextUsage = attached.contextUsage
                if (detail == null || title.isBlank()) attached.title?.let { title = it }
                rows = attached.rows()
                busy = attached.busy
                hasEarlier = attached.hasEarlier
                val confirmed = rows.mapNotNull { it.promptId }.toSet() + controls.pendingIds
                pending = pending - confirmed
                failed = failed - confirmed
                online = true
                loading = false
            }
        }
    }

    private suspend fun restoreRecent(target: String) {
        try {
            val cached = withContext(Dispatchers.IO) {
                val account = identity.cachedSession() ?: return@withContext null
                AgentHistoryCache(identity).load(account, AgentHistoryKey(mac, target, workspace))
            }
            if (cached != null && rows.isEmpty() && sessionId == target) {
                val frame = AgentKeptCodec.firstFrame(cached, online = false, loading = true)
                rows = frame.rows
                loading = frame.loading
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // A missing or unreadable cache must never prevent the authoritative attach.
        }
    }

    suspend fun keepRecent() {
        val target = sessionId ?: return
        val account = try {
            identity.cachedSession() ?: return
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return
        }
        val cache = AgentHistoryCache(identity)
        snapshotFlow { if (online && !busy && history != null) rows else null }.conflate().collect { saved ->
            if (saved == null) return@collect
            try {
                val snapshot = AgentKeptSnapshot(AgentHistoryKey(mac, target, workspace), saved, hasEarlier, System.currentTimeMillis())
                withContext(Dispatchers.IO) { cache.save(account, snapshot) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Optional offline copy. The live stream and its actions remain independent.
            }
        }
    }

    suspend fun earlier(prefetch: Boolean = false): Boolean = paging.withLock {
        val attached = history ?: return@withLock false
        if (!online || !attached.hasEarlier) return@withLock false
        fetching = !prefetch
        try {
            if (prefetch) {
                attached.prefetch(live, mac)
                return@withLock true
            }
            attached.earlier(live, mac, controls)
            if (attached !== history) return@withLock false
            rows = attached.rows()
            hasEarlier = attached.hasEarlier
            true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            if (!prefetch) error = "Couldn’t load older messages. Try again."
            false
        } finally {
            fetching = false
        }
    }

    suspend fun markSeen(seq: Long) {
        val id = requireNotNull(sessionId)
        check(online && mac == live.macId.value && seq in 1..through)
        live.agentRequest("_acpmux/seen", JSONObject().put("sessionId", id).put("seq", seq), mac)
    }

    fun reconnect() {
        retry++
    }

    private fun perform(failure: String, command: suspend () -> Unit) {
        scope.launch {
            try {
                command()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                error = failure
            }
        }
    }

    fun fork(pane: Long?, choice: AgentConfig, open: (String) -> Unit) {
        val source = sessionId ?: return
        if (!online || mac != live.macId.value || pane == null) {
            error = "Open this chat in a connected workspace to fork it."
            return
        }
        perform("Couldn’t open the fork. Check Agent chats on your Mac.") {
            val fork = live.agentRequest("session/fork", JSONObject().put("sessionId", source), mac)
            val id = requireNotNull(fork.text("sessionId"))
            val binding = JSONObject().put("session", id)
                .put("harness", settings?.harness?.takeIf { it.isNotBlank() } ?: choice.harness)
            live.request("new-conversation-tab", JSONObject().put("pane", pane).put("agent_session", binding), mac)
            live.refresh()
            open(id)
        }
    }

    fun configure(config: AgentConfig, accept: () -> Unit) {
        val id = sessionId
        if (id == null) {
            accept()
        } else {
            perform("The Mac couldn’t apply these agent settings.") {
                live.agentSettings(id, mac, config)
                settings = config
                accept()
            }
        }
    }

    private suspend fun start(config: AgentConfig): String? {
        val workspaceId = workspace?.takeIf(String::isNotBlank) ?: throw IOException()
        val pending = pendingWorkspaceStart(mac, workspaceId)
        val picks = mergedAppTabConfig(config, pending?.second)
        val result = live.withDaemon(mac) { daemon ->
            val capabilities = daemonCapabilities(daemon.request("identify"))
            if (!mayStartAppTab(capabilities)) return@withDaemon AppTabStartResult.Unsupported
            val target = surface ?: run {
                val params = JSONObject().put("pane", requireNotNull(pane)).put("agent_session", JSONObject())
                val created = daemon.request("new-conversation-tab", params).getInt("surface")
                surface = created
                created
            }
            val confirmed = acceptedFolder
            val params = appTabStartParams(target, picks.harness, picks.model,
                confirmed?.path ?: pending?.first, homeConfirmed = confirmed?.home == true)
            daemon.agentStart(params)
        }
        if (result !is AppTabStartResult.Bound) {
            trust = agentFolderTrust(result)
            if (trust != null) return null
            error = when (result) {
                AppTabStartResult.Unsupported -> "Update cmux on your Mac to start a chat in this tab."
                AppTabStartResult.Offline -> "Connect to the Mac to start a chat."
                is AppTabStartResult.Untrusted -> "Review this folder’s trust settings on your Mac."
                is AppTabStartResult.HomeUnconfirmed -> "Confirm the home folder on your Mac."
                else -> "The Mac couldn’t start a chat in this tab."
            }
            return null
        }
        acceptedFolder = null
        clearPendingWorkspaceStart(mac, workspaceId)
        sessionId = result.sessionId
        if (picks.mode.isNotBlank() || picks.effort.isNotBlank() || picks.options.isNotEmpty()) {
            live.agentSettings(result.sessionId, mac, picks.copy(model = ""))
        }
        return result.sessionId
    }

    fun trustFolder(ask: AgentFolderTrust, accept: Boolean, retry: () -> Unit) {
        if (ask !== trust || mac != live.macId.value) return
        trust = null
        if (!accept) return
        perform("The Mac couldn’t confirm this folder. Check its trust settings.") {
            val params = JSONObject().put("cwd", ask.path)
            if (!ask.home) {
                val resolved = live.agentRequest("acp.trust.get", params, mac)
                check(resolved.text("cwd") == ask.path && mac == live.macId.value)
                live.agentRequest("acp.trust.set", params.put("level", "trusted"), mac)
            }
            acceptedFolder = ask
            retry()
        }
    }

    fun send(
        draft: String,
        paths: List<String>,
        steer: Boolean,
        config: AgentConfig,
        decline: AgentRow? = null,
        accepted: () -> Unit,
    ) {
        if (starting || !online || mac != live.macId.value) {
            error = "Wait for the Mac to reconnect."
            return
        }
        val attempt = Attempt(UUID.randomUUID().toString(), draft, paths,
            steer && !agentQueuesCommand(draft, config.harness, commands.keys))
        if (decline != null && !answering.add(decline.id)) return
        starting = sessionId == null || decline != null
        if (sessionId == null) firstMessage = AppTabFirstMessage(attempt.id, draft, paths)
        val failure = if (decline == null) "Couldn’t start this chat. Check the agent and folder on your Mac."
            else "Couldn’t decline the request. Check the chat on your Mac."
        perform(failure) {
            try {
                val session = sessionId ?: start(config) ?: return@perform
                if (decline != null) live.agentRespond(identity, session, mac, decline, false)
                accepted()
                submit(session, attempt)
            } finally {
                firstMessage = null
                if (decline != null) answering.remove(decline.id)
                starting = false
            }
        }
    }

    fun resend(row: AgentRow): Boolean {
        if (!online || mac != live.macId.value) return false
        if (row.kind == AgentRowKind.FAILED && row.turnId != null && row.id == rows.lastOrNull()?.id) {
            val id = sessionId ?: return false
            perform("Couldn’t retry the failed turn.") {
                live.agentRequest("_acpmux/retry", JSONObject().put("sessionId", id), mac)
            }
            return true
        }
        val attempt = failed[row.id.removePrefix("failed-")] ?: return false
        val session = sessionId ?: return false
        failed = failed - attempt.id
        submit(session, attempt)
        return true
    }

    private fun submit(session: String, attempt: Attempt) {
        pending = pending + (attempt.id to attempt)
        perform("Couldn’t confirm delivery. Check your connection before retrying.") {
            try {
                live.agentPrompt(session, mac, attempt.text, attempt.id, attempt.steer, attempt.paths)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                if (attempt.id in pending) {
                    failed = failed + (attempt.id to attempt)
                    throw failure
                }
            } finally {
                pending = pending - attempt.id
            }
        }
    }

    fun respond(row: AgentRow, allow: Boolean, answers: Map<String, AgentAnswer>? = null) {
        val id = sessionId ?: return
        if (!online || mac != live.macId.value || row.resolved != null || !answering.add(row.id)) return
        perform("Couldn’t send your decision. Check the request on the Mac.") {
            try {
                live.agentRespond(identity, id, mac, row, allow, answers)
            } finally {
                answering.remove(row.id)
            }
        }
    }

    fun answerElevation(ask: AgentElevation, password: AgentPassword?) {
        val id = sessionId
        fun valid() = online && mac == live.macId.value && elevation === ask
        if (id == null || !valid() || responding) {
            password?.clear()
            return
        }
        responding = true
        perform("Couldn’t send your decision. Check this command on the Mac.") {
            try {
                live.withAgent(mac) { rpc ->
                    check(rpc.personInstance == ask.instance && AgentElevation.capability in rpc.capabilities)
                    check(valid())
                    val params = JSONObject().put("sessionId", id).put("secretId", ask.id)
                    if (password != null) {
                        val meta = identity.signedElevationMeta(mac, id, ask.id, ask.instance, ask.nonce)
                        check(valid())
                        params.put("_meta", meta).put("value", password.take())
                    }
                    try {
                        rpc.request("_acpmux/secret_submit", params)
                    } finally {
                        params.remove("value")
                    }
                }
                if (elevation === ask) elevation = null
            } finally {
                password?.clear()
                responding = false
            }
        }
    }

    fun stop() {
        val id = sessionId ?: return
        perform("Couldn’t stop the agent.") { live.agentStop(id, mac) }
    }
}


internal fun agentQueuesCommand(text: String, harness: String, commands: Set<String>): Boolean {
    val family = harness.lowercase()
    if (family != "claude" && !family.startsWith("claude-") && family != "cmux") return false
    val value = text.trimStart()
    if (!value.startsWith('/')) return false
    val command = value.drop(1).takeWhile { !it.isWhitespace() }
    return command.isNotEmpty() && commands.any { it.equals(command, ignoreCase = true) }
}
