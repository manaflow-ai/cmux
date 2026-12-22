package dev.cmux.android

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Chat
import androidx.compose.material.icons.outlined.Terminal
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalView
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.TabFace
import uniffi.cmux_mobile_link_ffi.TerminalChatFacts
import uniffi.cmux_mobile_link_ffi.TerminalChatSwap
import uniffi.cmux_mobile_link_ffi.terminalChatFaces
import uniffi.cmux_mobile_link_ffi.terminalChatHarness
import uniffi.cmux_mobile_link_ffi.terminalChatSwap

internal data class TerminalChatReport(val surface: Int, val agent: String, val session: String)

/** Read the same immutable, agent-decorated tree used by the workspace list. A cached
 * session of a closed terminal cannot supply the reverse route from a chat.
 */
internal fun terminalChatReports(rows: List<JSONObject>, mac: String): List<TerminalChatReport> {
    fun JSONObject.children(key: String): List<JSONObject> {
        val list = optJSONArray(key) ?: return emptyList()
        return (0 until list.length()).mapNotNull { list.optJSONObject(it) }
    }
    return buildList {
        for (workspace in rows) {
            if (workspace.text("macId") != mac || workspace.text("kind") == "home") continue
            for (screen in workspace.children("screens")) for (pane in screen.children("panes")) {
                for (tab in pane.children("tabs")) {
                    if (tab.text("kind") != "pty" || tab.optBoolean("dead")) continue
                    val surface = tab.optInt("surface", -1).takeIf { it >= 0 } ?: continue
                    val agent = tab.text("agent_name") ?: continue
                    val session = tab.text("agent_session_id") ?: continue
                    add(TerminalChatReport(surface, agent, session))
                }
            }
        }
    }
}

internal fun terminalChatRevealTarget(
    reports: List<TerminalChatReport>,
    agent: String,
    session: String,
): Int? {
    val family = terminalChatHarness(agent) ?: return null
    val running = reports.firstOrNull {
        it.session == session && terminalChatHarness(it.agent) == family &&
            terminalChatFaces(TerminalChatFacts(true, true, false, it.agent, session, false, false)).offered
    } ?: return null
    val facts = TerminalChatFacts(true, false, true, family, session, true, false)
    val route = terminalChatSwap(facts, TabFace.CHAT, TabFace.TERMINAL)
    return running.surface.takeIf { route is TerminalChatSwap.RevealTerminal }
}

@Composable
internal fun TerminalChatReveal(session: AgentSession?, open: (String) -> Unit) {
    if (session?.online != true || !LocalPrefs.current.getBoolean("terminalChat", true)) return
    val agent = session.settings?.harness ?: return
    val id = session.harnessSession ?: return
    val live = LocalLive.current
    val active by live.macId.collectAsState()
    val mac = active ?: return
    if (LocalWorkspaceMac.current?.let { it != mac } == true) return
    val rows by live.workspaces.collectAsState()
    val target = remember(rows, mac, id, agent) {
        terminalChatRevealTarget(terminalChatReports(rows, mac), agent, id)
    } ?: return
    TextButton(
        onClick = {
            if (live.macId.value == mac &&
                terminalChatRevealTarget(terminalChatReports(live.workspaces.value, mac), agent, id) == target) {
                open("terminal:$target")
            }
        },
        modifier = Modifier.fillMaxWidth(),
    ) { Text("Show Terminal", Modifier.fillMaxWidth()) }
}

/** Page menus live above the pager. Registrations live only while their page is mounted
 * and never leave the signed-in workspace that owns this pager.
 */
internal class TerminalChatMenus {
    val entries = mutableStateMapOf<String, TerminalChatPair>()
}

internal val LocalTerminalChatMenus = staticCompositionLocalOf<TerminalChatMenus?> { null }

@Composable
internal fun TerminalChatMenu(surface: String, dismiss: () -> Unit) {
    val menus = LocalTerminalChatMenus.current ?: return
    val pair = menus.entries[surface] ?: return
    if (!pair.available) return
    val view = LocalView.current
    TabOption(
        if (pair.shown) "Show Terminal" else "Show Chat",
        if (pair.shown) Icons.Outlined.Terminal else Icons.Outlined.Chat,
    ) {
        if (menus.entries[surface] === pair && pair.available) {
            pair.swap()
            view.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK)
        }
        dismiss()
    }
}
