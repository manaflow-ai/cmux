package dev.cmux.android

import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.conflate
import org.json.JSONArray
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.TabFace
import uniffi.cmux_mobile_link_ffi.TerminalChatCandidate
import uniffi.cmux_mobile_link_ffi.TerminalChatFacts
import uniffi.cmux_mobile_link_ffi.TerminalChatSwap
import uniffi.cmux_mobile_link_ffi.terminalChatFaces
import uniffi.cmux_mobile_link_ffi.terminalChatPairing
import uniffi.cmux_mobile_link_ffi.terminalChatSwap

/** A local view-only transcript uses the terminal agent's session. A same-named session
 * belonging to a peer must not be opened or given local terminal input.
 */
internal fun terminalChatCandidate(row: JSONObject): TerminalChatCandidate? {
    if (row.text("peer") != null) return null
    return TerminalChatCandidate(
        row.text("sessionId") ?: return null,
        row.text("harness") ?: return null,
        row.text("agentSessionId"),
        row.text("watching") != null || row.opt("watching") == true,
        row.text("status") ?: "idle",
    )
}

internal fun terminalAdoptParams(harness: String, session: String, cwd: String?): JSONObject {
    val adopt = JSONObject().put("harness", harness).put("agentSessionId", session).put("watch", true)
    return JSONObject().put("mcpServers", JSONArray())
        .put("_meta", JSONObject().put("acpmux", JSONObject().put("adopt", adopt)))
        .apply { if (cwd?.startsWith("/") == true) put("cwd", cwd) }
}

private fun terminalFacts(agent: String?, session: String?, refused: Boolean = false) =
    TerminalChatFacts(true, true, false, agent, session, false, refused)

internal class TerminalChatPair(
    val place: TerminalPlace?,
    val demo: AgentDemoSession?,
    val scroll: LazyListState,
    forceDemo: Boolean,
) {
    private var facts by mutableStateOf(
        if (demo != null) terminalFacts("claude", "demo") else terminalFacts(null, null),
    )
    private var faces by mutableStateOf(terminalChatFaces(facts))
    private var face by mutableStateOf(if (demo != null && forceDemo) TabFace.CHAT else faces.defaultFace)
    private var kept by mutableStateOf<KeptTerminalChat?>(null)
    private var archive: TerminalChatArchive? = null
    private var chosen = false
    var verified by mutableStateOf(false)
        private set
    private var refused = false
    val available get() = faces.offered && (demo != null || chat != null)
    val shown get() = available && face == TabFace.CHAT && faces.chatEnabled
    var remote by mutableStateOf<AgentSession?>(null)
    var chat by mutableStateOf<String?>(null)
        private set
    val rows get() = demo?.rows ?: remote?.rows?.takeIf { remote?.online == true || it.isNotEmpty() }
        ?: kept?.takeIf { it.chat == chat }?.rows.orEmpty()
    val harness get() = faces.harness
    val session get() = faces.session

    fun swap() {
        val to = if (shown) TabFace.TERMINAL else TabFace.CHAT
        val change = terminalChatSwap(facts, face, to)
        if (change is TerminalChatSwap.Show) {
            face = change.face
            chosen = true
        }
    }

    private fun update(next: TerminalChatFacts) {
        facts = next
        faces = terminalChatFaces(next)
        if (!faces.offered) {
            chat = null
            remote = null
            face = faces.defaultFace
        }
    }

    suspend fun restore(identity: IdentityService, team: String, revealTerminal: Boolean) {
        val key = place?.chatKey(team) ?: return
        val owner = JSONObject().put("sessionId", identity.session().getString("sessionId"))
        val storage = TerminalChatArchive(identity, key, owner)
        archive = storage
        restore(storage.read() ?: return, revealTerminal)
    }

    fun restore(saved: KeptTerminalChat, revealTerminal: Boolean) {
        update(terminalFacts(saved.harness, saved.agent))
        if (!faces.offered) return
        val pairing = terminalChatPairing(emptyList(), false, saved.harness, saved.agent, null, saved.chat)
        kept = saved
        chat = pairing.chat
        if (saved.shown && !chosen && !revealTerminal) face = TabFace.CHAT
    }

    fun snapshot(): KeptTerminalChat? {
        val id = chat ?: return null
        val name = harness ?: return null
        val sessionId = session ?: return null
        val turns = rows.asReversed().asSequence()
            .filter { it.kind == AgentRowKind.PROMPT || it.kind == AgentRowKind.RESPONSE }
            .take(32).toList().asReversed()
        return KeptTerminalChat(name, sessionId, id, shown, turns)
    }

    suspend fun save() {
        val storage = archive ?: return
        val snapshot = snapshot() ?: return
        if (snapshot != kept) {
            storage.write(snapshot)
            if (chat == snapshot.chat && session == snapshot.agent && harness == snapshot.harness) kept = snapshot
        }
    }

    suspend fun refresh(live: LiveSession, report: TerminalChatReport?) {
        val target = place ?: return
        verified = false
        val next = terminalFacts(report?.agent, report?.session)
        val nextFaces = terminalChatFaces(next)
        if (nextFaces.session != session || nextFaces.harness != harness) {
            chat = null
            remote = null
            kept = null
        }
        update(next)
        val family = harness
        val id = session
        if (!faces.offered || family == null || id == null) {
            archive?.write(null)
            return
        }
        val candidates = live.withAgent(target.mac) { rpc ->
            // A bounded first page is not proof that a kept chat has been dropped.
            val page = rpc.request("_acpmux/sessions", JSONObject().put("limit", 500))
            val values = page.getJSONArray("sessions")
            val chats = (0 until values.length()).mapNotNull { i -> values.optJSONObject(i)?.let(::terminalChatCandidate) }
            chats to (page.text("nextCursor") == null)
        }
        val pairing = terminalChatPairing(candidates.first, candidates.second, family, id, null, chat)
        if (pairing.forget) {
            kept = null
            chat = null
            remote = null
            archive?.write(null)
        }
        if (pairing.chat != null) {
            if (chat != pairing.chat) remote = null
            chat = pairing.chat
            verified = true
            return
        }
        if (!refused) {
            try {
                val params = terminalAdoptParams(family, id, target.cwd)
                chat = live.agentRequest("session/new", params, target.mac).text("sessionId")
            } catch (_: AgentAdoptRefused) {
                refused = true
            }
        }
        if (chat == null) update(terminalFacts(next.agent, next.session, refused = true))
        else verified = true
    }
}

/** The terminal stays attached when Chat is visible. Keep the transcript and scroll
 * position across face swaps without asking the harness to restart or resubmit a turn.
 */
@Composable
internal fun rememberTerminalChatPair(
    tabId: String,
    forceDemo: Boolean = false,
    revealTerminal: Boolean = false,
): TerminalChatPair {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val team by live.teamId.collectAsState()
    val workspace = LocalAgentWorkspace.current
    val mac = LocalWorkspaceMac.current
    val rows by live.workspaces.collectAsState()
    val status by live.status.collectAsState()
    val enabled = (demo && forceDemo) || LocalPrefs.current.getBoolean("terminalChat", true)
    val place = if (demo || !enabled) null else TerminalPlace.from(rows, mac, tabId)
    val report = remember(rows, place) {
        if (place == null) null else terminalChatReports(rows, place.mac).firstOrNull { it.surface == place.surface }
    }
    return key(live, place, team, tabId, enabled, forceDemo, revealTerminal) {
        val scope = rememberCoroutineScope()
        val scroll = rememberLazyListState()
        val pair = remember {
            TerminalChatPair(place, if (demo && enabled) AgentDemoSession("agent-permission", scope) else null,
                scroll, forceDemo)
        }
        val menus = LocalTerminalChatMenus.current
        DisposableEffect(menus, tabId, pair) {
            if (menus != null) menus.entries[tabId] = pair
            onDispose {
                if (menus != null && menus.entries[tabId] === pair) menus.entries.remove(tabId)
            }
        }
        var restored by remember { mutableStateOf(false) }
        LaunchedEffect(pair) {
            try {
                if (place != null && team != null) pair.restore(identity, team.orEmpty(), revealTerminal)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // The live link is still usable after the OS invalidates an encrypted archive.
            }
            restored = true
        }
        val connected = place != null && status[place.mac] == LiveStatus.CONNECTED
        LaunchedEffect(pair, restored, connected, report) {
            if (!restored || !connected || place == null) return@LaunchedEffect
            try {
                pair.refresh(live, report)
            } catch (e: CancellationException) {
                currentCoroutineContext().ensureActive()
            } catch (_: Exception) {
                // The terminal remains accessible. Do not attach to an unverified chat.
            }
        }
        val chat = pair.chat
        val remote = remember(chat) {
            if (chat == null || place == null) null else AgentSession(live, identity, place.mac, workspace, scope, chat)
        }
        LaunchedEffect(remote, connected, pair.verified, remote?.retry) {
            pair.remote = remote
            if (connected && pair.verified) remote?.follow()
        }
        // A face change persists immediately even if a busy transcript is being throttled.
        LaunchedEffect(pair, chat, pair.shown) {
            if (place == null || chat == null) return@LaunchedEffect
            snapshotFlow { pair.rows }.conflate().collect {
                try {
                    pair.save()
                    // Limit keystore writes during token streaming. Conflation keeps the most recent turn.
                    delay(500)
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    // The current transcript remains accessible if disk or keystore is unavailable.
                }
            }
        }
        pair
    }
}
