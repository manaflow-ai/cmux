package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject

private fun JSONArray?.rows() = if (this == null) emptyList() else (0 until length()).mapNotNull { optJSONObject(it) }

internal fun macFeedPosts(
    scope: String, snapshots: Map<String, MacFeedSnapshot>, names: Map<String, String>,
): List<FeedPost> = snapshots.flatMap { (mac, snapshot) ->
    val name = names[mac] ?: return@flatMap emptyList()
    if (scope != "feed.${snapshot.team}") emptyList() else snapshot.requests.map { it.post(mac, name) }
}

/** Mac requests never enter the ledger merge, archive, or agent history
 * window. They keep their original place in time even after a reconnect. */
internal fun mergeMacFeedPosts(history: List<FeedPost>, requests: List<FeedPost>): List<FeedPost> =
    if (requests.isEmpty()) history else (history + requests).sortedByDescending { it.createdAt }

internal data class FeedPlace(val id: String, val name: String, val tab: String? = null)

/** The daemon calls this field `notification`. Older bridge snapshots used
 * `id`, so accept both while keeping one stable string key for Feed joins. */
internal fun feedNotificationId(entry: JSONObject): String? {
    entry.text("id")?.let { return it }
    return when (val value = entry.opt("notification")) {
        is Number -> value.toLong().takeIf { it >= 0L }?.toString()
        is String -> value.trim().takeIf { it.isNotEmpty() }
        else -> null
    }
}

internal class FeedPlaces(macId: String, workspaces: List<JSONObject>) {
    val sessions = mutableMapOf<String, FeedPlace>()
    val terminals = mutableMapOf<Int, FeedPlace>()
    val terminalTabIds = mutableMapOf<Int, String>()

    init {
        for (raw in workspaces) {
            if (raw.text("macId") != macId) continue
            val workspace = daemonWorkspace(raw) ?: continue
            for (tab in workspace.tabs) {
                val place = FeedPlace("$macId:${workspace.id}", workspace.name, tab.title)
                if (tab.kind == "terminal") {
                    val surface = tab.surface?.toIntOrNull() ?: continue
                    terminals[surface] = place
                    tab.publicId?.let { terminalTabIds[surface] = it }
                }
                tab.agentSession?.let { sessions.putIfAbsent(it, place) }
            }
        }
    }
}

/** A shell OSC notification can echo the agent hook on the same terminal within ten seconds.
 * Keep the hook's richer message and let only that event authorize a reply. */
internal fun feedLedger(ledger: JSONArray): List<JSONObject> {
    val records = ledger.rows().sortedByDescending { it.optLong("created_at_ms") }
    val times = records.asReversed().filter { it.text("source") == "agent" }.groupBy(
        { it.optInt("surface", -1) }, { it.optLong("created_at_ms") },
    )
    return records.filterNot { entry ->
        if (entry.text("source") != "terminal") return@filterNot false
        val agents = times[entry.optInt("surface", -1)] ?: return@filterNot false
        val time = entry.optLong("created_at_ms")
        val index = agents.binarySearch(time)
        if (index >= 0) return@filterNot true
        val insertion = -index - 1
        (insertion > 0 && time - agents[insertion - 1] <= 10_000) ||
            (insertion < agents.size && agents[insertion] - time <= 10_000)
    }
}

private fun terminalDescription(entry: JSONObject, agent: String, waiting: Boolean, failed: Boolean): String {
    val raw = entry.text("title").orEmpty().trim()
    val title = when {
        raw.startsWith("$agent ", ignoreCase = true) -> raw.drop(agent.length + 1)
        raw.equals(agent, ignoreCase = true) -> ""
        else -> raw
    }.replaceFirstChar { it.uppercase() }
    val detail = listOfNotNull(entry.text("subtitle"), entry.text("body")).map { it.trim() }
        .filter { it.isNotBlank() && it != title }.joinToString("\n\n")
    return when {
        detail.isNotEmpty() -> if (title.isEmpty()) detail else "**$title:** $detail"
        title.isEmpty() && waiting -> "Needs your input."
        title.isEmpty() && failed -> "Reported an error."
        title.isEmpty() || !waiting && !failed && title.lowercase().trim('.', '!') in
            setOf("finished", "done", "completed", "turn complete", "turn completed") ->
            "Finished its turn in the terminal. Open it to see the result."
        title.last() in ".!?" -> title
        else -> "$title."
    }
}

internal fun terminalPosts(
    macId: String,
    places: FeedPlaces,
    ledger: JSONArray,
    events: Map<String, JSONObject>,
): List<FeedPost> {
    val newest = mutableSetOf<Int>()
    return feedLedger(ledger).mapNotNull { entry ->
        val surface = (entry.opt("surface") as? Number)?.toInt() ?: return@mapNotNull null
        val place = places.terminals[surface] ?: return@mapNotNull null
        val id = feedNotificationId(entry) ?: return@mapNotNull null
        val postId = "term-$macId-$id"
        val event = events[id]?.takeIf { it.text("macId") == macId && it.optInt("surface", -1) == surface }
        val title = entry.text("title").orEmpty()
        val agent = title.substringBefore(' ').takeIf { it.lowercase() in setOf(
            "codex", "claude", "cursor", "gemini", "opencode", "amp", "droid", "copilot", "pi",
        ) } ?: "Terminal"
        val description = listOfNotNull(title, entry.text("subtitle"), entry.text("body")).joinToString(" ").lowercase()
        val failed = entry.text("level") == "error"
        val waiting = !failed && (entry.text("level") == "warning" || entry.optJSONObject("question") != null ||
            entry.optJSONObject("approval") != null || listOf("approval", "permission", "needs input", "needs your input",
                "waiting for input", "waiting for your input", "asked a question", "plan review").any { it in description })
        val text = event?.text("message") ?: event?.text("preview") ?: entry.text("message") ?: entry.text("detail")
            ?: terminalDescription(entry, agent, waiting, failed)
        val kind = when {
            failed -> AgentRowKind.FAILED
            waiting -> AgentRowKind.NOTICE
            else -> AgentRowKind.RESPONSE
        }
        val latest = newest.add(surface)
        val ask = if (waiting && latest) feedTerminalAsk(entry, postId) else null
        FeedPost(
            postId, "Mac", place.name, surface.toString(), agent,
            ask ?: AgentRow(postId, kind, text, resolved = if (waiting && !latest) "Answered in the terminal" else null),
            entry.optLong("created_at_ms"), event?.text("prompt") ?: entry.text("prompt"),
            terminal = true, needsInput = waiting && ask == null, route = "terminal:$surface",
            workspaceId = place.id, sourceMac = macId, acknowledged = entry.optBoolean("acknowledged"),
            agentSession = event?.takeIf { latest && it.text("source") == "agent" }?.text("session"),
            tabTitle = place.tab,
            replyable = entry.optBoolean("reply", false),
        )
    }
}

internal fun feedSessionPosts(
    macId: String,
    places: FeedPlaces,
    session: JSONObject,
    events: JSONArray?,
): List<FeedPost> {
    val tab = session.text("sessionId") ?: return emptyList()
    val place = places.sessions[tab] ?: FeedPlace("$macId:chat:$tab", session.text("cwd")?.substringAfterLast('/') ?: "Agent chat")
    val agent = session.text("harness")?.replaceFirstChar { it.uppercase() } ?: "Agent"
    fun post(row: AgentRow, time: Long) = FeedPost(
        row.id, "Mac", place.name, tab, agent, row, time, session.text("lastPrompt"),
        route = "agent:$tab", workspaceId = place.id, sourceMac = macId,
        turn = session.optJSONObject("lastTurn")?.text("turnId"), lastSeq = session.optLong("lastSeq"), tabTitle = place.tab,
    )
    val items = mutableListOf<FeedPost>()
    val turn = session.optJSONObject("lastTurn")
    val turnId = turn?.text("turnId")
    if (turn != null && turnId != null && turn.text("status") != null) {
        val failed = turn.text("status") == "failed"
        val kind = if (failed) AgentRowKind.FAILED else AgentRowKind.RESPONSE
        val text = when {
            failed -> turn.text("error") ?: "The turn failed."
            turn.text("status") == "cancelled" -> "Stopped."
            else -> session.text("preview") ?: "Finished."
        }
        items += post(AgentRow("turn-$macId-$tab-$turnId", kind, text), turn.optLong("endedAt", session.optLong("updatedAt")))
    }
    val records = events.rows().filter { it.text("sessionId") == tab }
    val decided = records.filter { it.text("kind") == "permission_decision" }
        .mapNotNull { it.optJSONObject("msg")?.text("permissionId") }.toSet()
    for (record in records) {
        if (record.text("kind") != "permission_request") continue
        val msg = record.optJSONObject("msg") ?: continue
        val perm = msg.text("permissionId") ?: continue
        if (perm in decided) continue
        val request = msg.optJSONObject("request") ?: continue
        if (request.text("sessionId") != null && request.text("sessionId") != tab) continue
        val row = agentPermissionRow(perm, request).takeIf { it.permissionId != null } ?: continue
        items += post(row, record.optLong("createdAt", session.optLong("updatedAt"))).copy(
            id = "ask-$macId-$tab-$perm",
        )
    }
    return items
}

/** The archive never grants authority to answer an old request or to type into a terminal. */
internal fun feedArchive(posts: List<FeedPost>, team: String): JSONArray {
    val array = JSONArray()
    var remaining = 512 * 1024
    for (item in posts) {
        if (item.row.kind != AgentRowKind.RESPONSE && item.row.kind != AgentRowKind.FAILED || item.needsInput) continue
        val value = JSONObject().put("team", team).put("id", item.id).put("mac", item.sourceMac)
            .put("workspace", item.workspace).put("workspaceId", item.workspaceId).put("tab", item.tabId)
            .put("tabTitle", item.tabTitle)
            .put("agent", item.name).put("body", item.row.text).put("prompt", item.quote)
            .put("time", item.createdAt).put("terminal", item.terminal).put("failed", item.row.kind == AgentRowKind.FAILED)
        val size = value.toString().toByteArray().size
        if (size > remaining) continue
        remaining -= size
        array.put(value)
        if (array.length() == 200) break
    }
    return array
}

internal fun restoreFeed(archive: JSONArray, team: String): List<FeedPost> = archive.rows().mapNotNull { item ->
    if (item.text("team") != team) return@mapNotNull null
    val id = item.text("id") ?: return@mapNotNull null
    val mac = item.text("mac") ?: return@mapNotNull null
    val tab = item.text("tab") ?: return@mapNotNull null
    val terminal = item.optBoolean("terminal")
    val row = AgentRow(id, if (item.optBoolean("failed")) AgentRowKind.FAILED else AgentRowKind.RESPONSE,
        item.text("body") ?: return@mapNotNull null)
    FeedPost(
        id, "Mac", item.text("workspace").orEmpty(), tab, item.text("agent").orEmpty(), row, item.optLong("time"),
        item.text("prompt"), terminal = terminal, route = if (terminal) "terminal:$tab" else "agent:$tab",
        workspaceId = item.text("workspaceId") ?: return@mapNotNull null, sourceMac = mac, tabTitle = item.text("tabTitle"),
    )
}

/** A failed read is not evidence that an ask was answered. A successful read with the
 * ask gone resolves it. Prefer a local result over a stale snapshot still on its way. */
internal fun mergeFeed(
    previous: List<FeedPost>,
    terminals: List<FeedPost>?,
    chats: List<FeedPost>?,
): List<FeedPost> {
    val prior = previous.associateBy { it.id }
    val fresh = (terminals.orEmpty() + chats.orEmpty()).map { next ->
        val before = prior[next.id]
        if (before != null && before.row.resolved != null && next.needsYou &&
            before.row.copy(resolved = null) == next.row) before else next
    }
    val retained = previous.mapNotNull { item ->
        when {
            item.terminal -> item.takeIf { terminals == null }
            !item.needsYou || chats == null -> item
            else -> item.copy(row = item.row.copy(resolved = "Answered"))
        }
    }
    val merged = (fresh + retained).distinctBy { it.id }.sortedByDescending { it.createdAt }
    // Keep pending interactions even when older than the ordinary history window.
    return merged.filterIndexed { index, item -> index < 500 || item.needsYou }
}

internal fun feedReadTargets(posts: List<FeedPost>, mac: String, read: Set<String>): Map<Int, String> =
    posts.asSequence().filter { it.terminal && it.sourceMac == mac }.sortedByDescending { it.createdAt }
        .distinctBy { it.tabId }.filter { !it.acknowledged && it.id in read }
        .mapNotNull { post -> post.tabId.toIntOrNull()?.let { it to post.id } }.toMap()
