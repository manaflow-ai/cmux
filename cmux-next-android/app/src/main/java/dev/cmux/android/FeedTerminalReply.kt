package dev.cmux.android

import org.json.JSONObject

private val shells = setOf(
    "zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "xonsh", "elvish", "pwsh", "login",
)

internal fun feedProgram(path: String?): String? = path?.takeIf {
    it.isNotBlank() && it.substringAfterLast('/').trimStart('-').lowercase() !in shells
}

internal fun feedPaste(value: String): String = value.filter { it == '\n' || it == '\t' || !it.isISOControl() }

/** A reply is one guarded paste-and-submit on the posting Mac. Never retry a possible write.
 * A read-only notification or an older Mac can still open the terminal manually. */
internal suspend fun LiveSession.replyToFeedTerminal(post: FeedPost, input: String) {
    val refused = "The agent moved on. Open the terminal to reply."
    val mac = post.sourceMac
    val session = post.agentSession ?: throw FeedRefusal(refused)
    val surface = post.tabId.toIntOrNull() ?: throw FeedRefusal(refused)
    val text = feedPaste(input)
    if (!post.terminal || !post.takesReply || text.isBlank() || post.name == "Terminal" || macId.value != mac) {
        throw FeedRefusal(refused)
    }
    withDaemon(mac) { daemon ->
        val current = daemon.request("list-notifications", JSONObject().put("limit", 100)).getJSONArray("notifications")
        val newest = feedLedger(current).firstOrNull { it.optInt("surface", -1) == surface }
        if (newest == null || post.id != "term-$mac-${newest.text("id")}") throw FeedRefusal(refused)
        val capabilities = daemon.request("identify").getJSONArray("capabilities")
        if ((0 until capabilities.length()).none { capabilities.optString(it) == "send-expect-agent-v1" }) {
            throw FeedRefusal("Update cmux on the Mac to reply here, or open the terminal.")
        }
        val agents = daemon.request("list-agents").getJSONArray("agents")
        val agent = (0 until agents.length()).mapNotNull { agents.optJSONObject(it) }
            .firstOrNull { it.optInt("surface", -1) == surface } ?: throw FeedRefusal(refused)
        if (agent.text("state") !in setOf("idle", "done") || !post.name.equals(agent.text("agent"), true) ||
            agent.text("agent_session_id") != session) throw FeedRefusal(refused)
        val proc = daemon.request("process-info", JSONObject().put("surface", surface))
        val foreground = feedProgram(proc.text("foreground_executable")) ?: throw FeedRefusal(refused)
        if (macId.value != mac) throw FeedRefusal(refused)
        daemon.request("send", JSONObject().put("surface", surface).put("text", text).put("paste", true)
            .put("submit", true).put("expect_foreground", foreground)
            .put("expect_agent", JSONObject().put("session", session)))
    }
}
