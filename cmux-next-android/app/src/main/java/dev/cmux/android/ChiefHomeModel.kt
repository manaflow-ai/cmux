package dev.cmux.android

import java.text.Normalizer
import java.time.Instant
import java.util.Locale
import org.json.JSONObject

/** The Mac owns these rows, including pin order and unread counts. */
internal data class HomeConversation(
    val id: String,
    val title: String,
    val preview: String = "",
    val detail: String = "",
    val pinned: Boolean = false,
    val unread: Boolean = false,
    val muted: Boolean = false,
    val working: Boolean = false,
    val activity: Instant? = null,
    val chief: Boolean = false,
    val main: Boolean = false,
    val markedUnread: Boolean = false,
    val unreadCount: Int = 0,
    val agentId: String? = null,
)

private val turnFailure = Regex("""\(turn failed(?: on [^:]+)?:.*""", setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL))
private val linkLabel = Regex("""\[([^]]+)]\([^)]+\)""")
private val imageLink = Regex("""!\[[^]]*]\([^)]+\)""")
private val whitespace = Regex("""\s+""")

private fun String.homePreview(chief: Boolean): String {
    val text = if (chief) turnFailure.replace(safeChiefBody(this), "Chief couldn’t finish this reply.") else this
    val plain = imageLink.replace(text, "").replace(linkLabel, "$1")
        .replace("**", "").replace("`", "").replace(whitespace, " ").trim()
    if (plain.isNotEmpty()) return plain
    return when (val count = imageLink.findAll(text).count()) {
        0 -> ""
        1 -> "Image"
        else -> "$count images"
    }
}

internal fun homeRows(
    data: JSONObject,
    main: String?,
    macName: String?,
    mutedLocally: (String) -> Boolean = { false },
): List<HomeConversation> {
    return data.getJSONArray("rows").chiefObjects().mapNotNull { row ->
        if (row.optString("owner", "local") != "local") return@mapNotNull null
        val id = (row.opt("id") as? String)?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
        val chief = row.optString("kind") == "chief"
        val count = row.optInt("unread").coerceAtLeast(0)
        val mark = row.optBoolean("marked_unread")
        val detail = if (chief) listOfNotNull("Main".takeIf { id == main }, macName)
            .joinToString(" · ") else ""
        HomeConversation(
            id, row.optString("name").ifBlank { "Untitled" },
            row.optString("preview").homePreview(chief || row.opt("chief") is String),
            detail, pinned = row.optBoolean("pinned"), unread = count > 0 || mark,
            muted = row.optBoolean("muted") || mutedLocally(id),
            working = row.optString("chief_state") == "working",
            activity = (row.opt("activity_at") as? String)?.let { runCatching { Instant.parse(it) }.getOrNull() },
            chief = chief, main = id == main, markedUnread = mark, unreadCount = count,
            agentId = row.text("chief"),
        )
    }.distinctBy { it.id }
}

private val combiningMarks = Regex("""\p{M}+""")
private fun String.foldForSearch() =
    Normalizer.normalize(lowercase(Locale.ROOT), Normalizer.Form.NFD).replace(combiningMarks, "")

internal data class HomeSections(val pinned: List<HomeConversation>, val rows: List<HomeConversation>)

internal fun homeSections(
    all: List<HomeConversation>, query: String, unreadOnly: Boolean,
): HomeSections {
    val needle = query.trim().foldForSearch()
    val (pins, regular) = all.filter {
        (!unreadOnly || it.unread) && (needle.isEmpty() ||
            needle in it.title.foldForSearch() || needle in it.preview.foldForSearch())
    }.partition { it.pinned }
    return if (needle.isEmpty() && !unreadOnly) HomeSections(pins, regular)
    else HomeSections(emptyList(), pins + regular)
}

/** The Mac's main conversation lives at the root. Its session knows its own ID
 * before the directory finishes loading. Other Chiefs retain the owner's order. */
internal fun HomeConversation.isPrimary(activeId: String?): Boolean = if (activeId == null) main else id == activeId

internal fun chiefDestination(
    rows: List<HomeConversation>, target: String?, activeId: String?,
): HomeConversation? = rows.firstOrNull { it.id == target && !it.isPrimary(activeId) }

internal data class ChiefMenuRows(
    val others: List<HomeConversation>, val conversations: List<HomeConversation>,
)

internal fun chiefMenuRows(rows: List<HomeConversation>, activeId: String?): ChiefMenuRows {
    val (others, ordinary) = rows.filterNot { it.isPrimary(activeId) }.partition { it.chief }
    val (pins, unpinned) = ordinary.partition { it.pinned }
    return ChiefMenuRows(others, pins + unpinned)
}

internal fun homePeerId(agentId: String?, summary: JSONObject?): String =
    agentId?.takeUnless { it == "user_local" } ?: summary?.optJSONArray("participants").chiefObjects()
        .firstOrNull { it.text("kind") == "agent" && it.text("id") != "user_local" }?.text("id") ?: "agent_unknown"

internal fun homeInitials(title: String): String =
    title.trim().split(whitespace).take(2).joinToString("") {
        if (it.isEmpty()) "" else it.substring(0, it.offsetByCodePoints(0, 1))
    }.uppercase().ifEmpty { "?" }

internal data class HomeRecipient(
    val id: String, val name: String, val detail: String,
    val agent: Boolean = false, val preview: String = "", val main: Boolean = false,
    val harness: String? = null,
)

internal fun homeRecipients(
    all: List<HomeConversation>,
    workspaces: List<WsItem>,
    activeId: String? = null,
    activityLabel: (Instant) -> String = { it.toString() },
): List<HomeRecipient> {
    // CloudGate is off. The iPhone directory can address Mac Chiefs and agent tabs only.
    val roster = all.filter { it.chief }.sortedByDescending { it.isPrimary(activeId) }
    val collisions = roster.groupingBy { it.title to it.detail }.eachCount()
    val seen = mutableMapOf<Pair<String, String>, Int>()
    val chiefs = roster.map { row ->
        var detail = if (row.detail.isEmpty()) "Chief" else "Chief · ${row.detail}"
        if (collisions.getValue(row.title to row.detail) > 1) {
            val whenActive = row.activity?.let { "Active ${activityLabel(it)}" } ?: "No messages yet"
            detail += " · $whenActive"
            val key = row.title to detail
            val number = seen.getOrDefault(key, 0) + 1
            seen[key] = number
            if (number > 1) detail += " · $number"
        }
        HomeRecipient(row.id, row.title, detail, preview = row.preview, main = row.isPrimary(activeId))
    }
    val agents = workspaces.flatMap { ws ->
        ws.tabs.filter { it.kind == "agent" }.map { tab ->
            // The user can rename a tab independently of its session's harness.
            val harness = tab.harness?.replaceFirstChar { it.titlecase(Locale.ROOT) } ?: "Agent"
            HomeRecipient("agent:${tab.id}", tab.title, "$harness · ${ws.name}", agent = true, harness = tab.harness)
        }
    }
    return (chiefs + agents).distinctBy { it.id }
}

private fun String.recipientQuery() = trim { it.isWhitespace() || it == ',' || it == ';' }.foldForSearch()

internal fun homeSuggestions(
    contacts: List<HomeRecipient>, input: String, excluding: Set<String>, picker: Boolean,
): List<HomeRecipient> {
    val available = contacts.filterNot { it.id in excluding }
    val needle = input.recipientQuery()
    if (needle.isEmpty()) return if (picker) available else available.filterNot { it.agent }
    val (prefix, inside) = available.filter { needle in it.name.foldForSearch() }.partition { contact ->
        contact.name.foldForSearch().split(whitespace).any { it.startsWith(needle) }
    }
    return (prefix + inside).take(8)
}

internal fun homeResolve(contacts: List<HomeRecipient>, input: String): HomeRecipient? {
    val needle = input.recipientQuery().ifEmpty { return null }
    contacts.firstOrNull { it.name.foldForSearch() == needle }?.let { return it }
    return contacts.filter { it.name.foldForSearch().startsWith(needle) }.singleOrNull()
}

internal data class HomeToken(val label: String, val id: String?) {
    val key: String get() = if (id != null) "c:$id" else "h:${label.lowercase(Locale.ROOT)}"
}

/** The To field follows ConversationRecipientDraft. A highlighted token is
 * separate from both the query and the list of already chosen recipients. */
internal data class HomeRecipientDraft(
    val tokens: List<HomeToken> = emptyList(),
    val text: String = "",
    val selected: HomeToken? = null,
) {
    fun add(token: HomeToken) =
        HomeRecipientDraft(if (tokens.any { it.key == token.key }) tokens else tokens + token)

    fun edit(query: String) = copy(text = query, selected = if (query.isEmpty()) selected else null)

    /** Null leaves ordinary character deletion to the text editor. */
    fun backspace(): HomeRecipientDraft? = when {
        selected != null -> copy(tokens = tokens - selected, selected = null)
        text.isEmpty() && tokens.isNotEmpty() -> copy(selected = tokens.last())
        else -> null
    }
}

internal fun homeRecipientIssue(tokens: List<HomeToken>, contacts: List<HomeRecipient>): String? = when {
    tokens.isEmpty() -> "Add someone in To: first."
    tokens.any { it.id == null } -> "Choose a Chief or agent chat from the list."
    tokens.any { token -> contacts.none { it.id == token.id } } -> "That conversation is no longer available."
    tokens.size > 1 -> "A Chief or agent chat on your Mac can’t join a group. Choose one recipient."
    else -> null
}

/** Typing a second address suspends delivery. Once the first send is accepted,
 * an inbox refresh can no longer change the thread holding its outbox. */
internal fun homeComposeRecipient(
    tokens: List<HomeToken>, contacts: List<HomeRecipient>, editing: Boolean, sentTo: HomeRecipient?,
): HomeRecipient? {
    if (sentTo != null) return sentTo
    if (editing) return null
    val selected = tokens.singleOrNull()?.id ?: return null
    return contacts.singleOrNull { it.id == selected }
}
